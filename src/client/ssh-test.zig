const std = @import("std");
const c = std.c;
const protocol = @import("protocol");
const ssh = @import("ssh.zig");
const testing = std.testing;
const transport_mod = @import("transport.zig");

const Allocator = std.mem.Allocator;

fn sleepMs(ms: u64) void {
    const request: c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = c.nanosleep(&request, null);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    dir_path: []u8,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var buffer: [c.PATH_MAX]u8 = undefined;
        const len = try tmp.dir.realPath(testing.io, &buffer);
        const directory = try testing.allocator.dupe(u8, buffer[0..len]);
        return .{ .tmp = tmp, .dir_path = directory };
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
        testing.allocator.free(self.dir_path);
        self.* = undefined;
    }

    fn write(self: *Fixture, name: []const u8, contents: []const u8, mode: c.mode_t) !void {
        var file = try self.tmp.dir.createFile(testing.io, name, .{
            .permissions = .fromMode(mode),
            .truncate = true,
        });
        defer file.close(testing.io);
        try file.writeStreamingAll(testing.io, contents);
    }

    fn installSsh(self: *Fixture) !void {
        const body =
            \\#!/bin/sh
            \\dir=__DIR__
            \\log="$dir/log"
            \\: > "$log"
            \\i=0
            \\for arg in "$@"; do
            \\  printf 'arg%d=<%s>\n' "$i" "$arg" >> "$log"
            \\  i=$((i+1))
            \\done
            \\printf 'SSH_AUTH_SOCK=<%s>\n' "${SSH_AUTH_SOCK-}" >> "$log"
            \\printf 'SSH_ASKPASS=<%s>\n' "${SSH_ASKPASS-}" >> "$log"
            \\printf 'SSH_ASKPASS_REQUIRE=<%s>\n' "${SSH_ASKPASS_REQUIRE-}" >> "$log"
            \\if [ -f "$dir/stdout" ]; then cat "$dir/stdout"; fi
            \\if [ -f "$dir/stderr" ]; then cat "$dir/stderr" >&2; fi
            \\if [ -f "$dir/askpass" ]; then
            \\  answer=$("$dir/askpass" "Password:")
            \\  printf 'askpass=<%s>\n' "$answer" >> "$log"
            \\fi
            \\if [ -f "$dir/wait" ]; then sleep 30; fi
            \\exit $(cat "$dir/status" 2>/dev/null || echo 0)
            \\
        ;
        const quoted = try shellQuote(testing.allocator, self.dir_path);
        defer testing.allocator.free(quoted);
        const rendered = try std.mem.replaceOwned(u8, testing.allocator, body, "__DIR__", quoted);
        defer testing.allocator.free(rendered);
        try self.write("ssh", rendered, 0o755);
    }

    fn path(self: *Fixture, buffer: []u8, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(buffer, "{s}/{s}", .{ self.dir_path, name });
    }

    fn waitForLog(self: *Fixture, allocator: Allocator, timeout_ms: u64) ![]u8 {
        var waited: u64 = 0;
        while (waited <= timeout_ms) : (waited += 5) {
            if (self.tmp.dir.readFileAlloc(testing.io, "log", allocator, .limited(64 * 1024))) |data| {
                return data;
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            sleepMs(5);
        }
        return error.Timeout;
    }

    fn waitForLogContains(
        self: *Fixture,
        allocator: Allocator,
        needle: []const u8,
        timeout_ms: u64,
    ) ![]u8 {
        var waited: u64 = 0;
        while (waited <= timeout_ms) : (waited += 5) {
            if (self.tmp.dir.readFileAlloc(testing.io, "log", allocator, .limited(64 * 1024))) |data| {
                if (std.mem.indexOf(u8, data, needle) != null) return data;
                allocator.free(data);
            } else |err| switch (err) {
                error.FileNotFound => {},
                else => return err,
            }
            sleepMs(5);
        }
        return error.Timeout;
    }
};

fn shellQuote(allocator: Allocator, value: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    try out.append(allocator, '\'');
    for (value) |byte| {
        if (byte == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn openForTest(fixture: *Fixture, options: ssh.Options) !transport_mod.Transport {
    var buffer: [c.PATH_MAX]u8 = undefined;
    const executable = try fixture.path(&buffer, "ssh");
    var copy = options;
    copy.executable = executable;
    return ssh.open(testing.allocator, copy);
}

fn readUntilEof(
    transport: transport_mod.Transport,
    allocator: Allocator,
    timeout_ms: u64,
) ![]u8 {
    var bytes = std.ArrayList(u8).empty;
    var scratch: [4096]u8 = undefined;
    var waited: u64 = 0;
    while (true) {
        const count = transport.read(&scratch) catch |err| switch (err) {
            error.WouldBlock => {
                if (waited >= timeout_ms) return error.Timeout;
                sleepMs(5);
                waited += 5;
                continue;
            },
            error.EndOfStream => return bytes.toOwnedSlice(allocator),
            error.Failed => return error.ReadFailed,
        };
        try bytes.appendSlice(allocator, scratch[0..count]);
    }
}

fn argValue(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "arg")) return null;
    const open = std.mem.indexOfScalar(u8, line, '<') orelse return null;
    const close = std.mem.lastIndexOfScalar(u8, line, '>') orelse return null;
    if (close <= open) return null;
    return line[open + 1 .. close];
}

fn hasArg(log: []const u8, value: []const u8) bool {
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |line| {
        const argued = argValue(line) orelse continue;
        if (std.mem.eql(u8, argued, value)) return true;
    }
    return false;
}

fn expectArg(log: []const u8, value: []const u8) !void {
    try testing.expect(hasArg(log, value));
}

const Collector = struct {
    allocator: Allocator,
    lines: std.ArrayList(Line) = .empty,

    const Line = struct {
        kind: ssh.DiagnosticKind,
        text: []u8,
    };

    fn init(allocator: Allocator) Collector {
        return .{ .allocator = allocator };
    }

    fn deinit(self: *Collector) void {
        for (self.lines.items) |line| self.allocator.free(line.text);
        self.lines.deinit(self.allocator);
        self.* = undefined;
    }

    fn sink(self: *Collector) ssh.DiagnosticSink {
        return .{ .context = self, .onDiagnostic = record };
    }

    fn record(context: *anyopaque, diagnostic: ssh.Diagnostic) void {
        const self: *Collector = @ptrCast(@alignCast(context));
        const text = self.allocator.dupe(u8, diagnostic.text) catch return;
        self.lines.append(self.allocator, .{ .kind = diagnostic.kind, .text = text }) catch {
            self.allocator.free(text);
        };
    }

    fn hasKind(self: *const Collector, kind: ssh.DiagnosticKind) bool {
        for (self.lines.items) |line| if (line.kind == kind) return true;
        return false;
    }

    fn anyTextContains(self: *const Collector, needle: []const u8) bool {
        for (self.lines.items) |line| {
            if (std.mem.indexOf(u8, line.text, needle) != null) return true;
        }
        return false;
    }
};

test "keys, agent, port and jump host are separate ssh arguments" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "deploy@build.example",
        .port = 2222,
        .identity_files = &.{ "/keys/id_ed25519", "/keys/id_rsa" },
        .jump_host = "bastion@jump.example:2200",
        .agent_socket = "/tmp/davinci-agent.sock",
        .diagnostics = collector.sink(),
    });
    defer transport.close();

    const log = try fixture.waitForLogContains(testing.allocator, "SSH_AUTH_SOCK=<", 10_000);
    defer testing.allocator.free(log);

    try expectArg(log, "-T");
    try expectArg(log, "-p");
    try expectArg(log, "2222");
    try expectArg(log, "-i");
    try expectArg(log, "/keys/id_ed25519");
    try expectArg(log, "/keys/id_rsa");
    try expectArg(log, "-J");
    try expectArg(log, "bastion@jump.example:2200");
    try expectArg(log, "deploy@build.example");
    try expectArg(log, "davincid");
    try expectArg(log, "bridge");
    try testing.expect(std.mem.indexOf(u8, log, "SSH_AUTH_SOCK=</tmp/davinci-agent.sock>") != null);
}

test "a password comes from askpass and never from the protocol stream" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();
    try fixture.write("askpass", "#!/bin/sh\nprintf 'hunter2'", 0o755);

    var path_buffer: [c.PATH_MAX]u8 = undefined;
    const askpass = try fixture.path(&path_buffer, "askpass");

    const transport = try openForTest(&fixture, .{
        .destination = "deploy@build.example",
        .askpass = askpass,
        .remote_command = &.{},
    });
    defer transport.close();

    const log = try fixture.waitForLogContains(testing.allocator, "askpass=<hunter2>", 10_000);
    defer testing.allocator.free(log);

    try testing.expect(std.mem.indexOf(u8, log, "SSH_ASKPASS=<") != null);
    try testing.expect(std.mem.indexOf(u8, log, askpass) != null);
    try testing.expect(std.mem.indexOf(u8, log, "SSH_ASKPASS_REQUIRE=<force>") != null);
    try testing.expect(std.mem.indexOf(u8, log, "askpass=<hunter2>") != null);
    try testing.expect(!hasArg(log, "hunter2"));
}

test "a changed host key is a diagnostic and never protocol bytes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();

    const message =
        "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n" ++
        "@    WARNING: REMOTE HOST IDENTIFICATION HAS CHANGED!     @\n" ++
        "@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@@\n" ++
        "Host key verification failed.\n";
    try fixture.write("stderr", message, 0o644);
    try fixture.write("status", "255", 0o644);

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "changed.example",
        .remote_command = &.{},
        .diagnostics = collector.sink(),
    });
    defer transport.close();

    const output = try readUntilEof(transport, testing.allocator, 2000);
    defer testing.allocator.free(output);

    try testing.expectEqual(@as(usize, 0), output.len);
    try testing.expect(collector.hasKind(.host_key_changed));
}

test "protocol-shaped bytes on stderr are diagnostics, not frames" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();

    var frame_buffer: [128]u8 = undefined;
    const framed = try protocol.encode(&frame_buffer, .{
        .message_type = .output,
        .stream_id = 1,
        .sequence = 1,
        .payload = "SECRETFRAME",
    });
    try fixture.write("stderr", framed, 0o644);
    try fixture.write("status", "255", 0o644);

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "hostile.example",
        .remote_command = &.{},
        .diagnostics = collector.sink(),
    });
    defer transport.close();

    const output = try readUntilEof(transport, testing.allocator, 2000);
    defer testing.allocator.free(output);

    try testing.expectEqual(@as(usize, 0), output.len);
    try testing.expect(collector.anyTextContains("SECRETFRAME"));
}

test "two machines open independent ssh processes" {
    var first = try Fixture.init();
    defer first.deinit();
    try first.installSsh();
    try first.write("stdout", "first\n", 0o644);

    var second = try Fixture.init();
    defer second.deinit();
    try second.installSsh();
    try second.write("stdout", "second\n", 0o644);

    const one = try openForTest(&first, .{ .destination = "one@example", .remote_command = &.{} });
    defer one.close();
    const two = try openForTest(&second, .{ .destination = "two@example", .remote_command = &.{} });
    defer two.close();

    const one_output = try readUntilEof(one, testing.allocator, 2000);
    defer testing.allocator.free(one_output);
    const two_output = try readUntilEof(two, testing.allocator, 2000);
    defer testing.allocator.free(two_output);

    try testing.expectEqualStrings("first\n", one_output);
    try testing.expectEqualStrings("second\n", two_output);
}

test "allocation failures during open release every resource" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();

    var buffer: [c.PATH_MAX]u8 = undefined;
    const executable = try fixture.path(&buffer, "ssh");

    const exercise = struct {
        fn run(allocator: Allocator, exe: []const u8) !void {
            const opened = ssh.open(allocator, .{
                .executable = exe,
                .destination = "alloc.example",
                .port = 2222,
                .identity_files = &.{ "/keys/id_ed25519", "/keys/id_rsa" },
                .jump_host = "user@jump.example:2200",
                .askpass = "/tmp/davinci-askpass",
                .agent_socket = "/tmp/davinci-agent.sock",
                .remote_command = &.{ "davinci", "bridge" },
            }) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return err,
            };
            opened.close();
        }
    }.run;

    try testing.checkAllAllocationFailures(testing.allocator, exercise, .{executable});
}

test "early exit without trailing newline still drains stderr" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();
    try fixture.write("stderr", "ssh: Could not resolve hostname early.example", 0o644);
    try fixture.write("status", "255", 0o644);

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "early.example",
        .remote_command = &.{},
        .diagnostics = collector.sink(),
    });
    defer transport.close();

    const output = try readUntilEof(transport, testing.allocator, 2000);
    defer testing.allocator.free(output);

    try testing.expectEqual(@as(usize, 0), output.len);
    try testing.expect(collector.anyTextContains("early.example"));
}

test "write failing with broken pipe still drains stderr" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.installSsh();
    try fixture.write("stderr", "Permission denied (publickey).\n", 0o644);
    try fixture.write("status", "255", 0o644);

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "auth.example",
        .remote_command = &.{},
        .diagnostics = collector.sink(),
    });
    defer transport.close();

    var saw_eof = false;
    var waited: u64 = 0;
    while (waited < 2000) : (waited += 5) {
        _ = transport.write("x") catch |err| switch (err) {
            error.WouldBlock => {
                sleepMs(5);
                continue;
            },
            error.EndOfStream => {
                saw_eof = true;
                break;
            },
            error.Failed => return err,
        };
        sleepMs(5);
    }
    try testing.expect(saw_eof);
    try testing.expect(collector.hasKind(.authentication_failed));
}

test "close drains stderr written after stdout closes" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    var log_buffer: [c.PATH_MAX]u8 = undefined;
    const log_path = try fixture.path(&log_buffer, "log");
    const quoted_log = try shellQuote(testing.allocator, log_path);
    defer testing.allocator.free(quoted_log);

    const body = try std.fmt.allocPrint(
        testing.allocator,
        "#!/bin/sh\n" ++
            "trap 'kill \"$pid\" 2>/dev/null; wait \"$pid\" 2>/dev/null; printf \"ssh: connect to host late.example port 22: Connection refused\\n\" >&2; exit 255' TERM\n" ++
            "exec 1>&-\n" ++
            "sleep 5 </dev/null >/dev/null 2>/dev/null &\n" ++
            "pid=$!\n" ++
            "printf 'ready\\n' >> {s}\n" ++
            "wait \"$pid\"\n",
        .{quoted_log},
    );
    defer testing.allocator.free(body);
    try fixture.write("ssh", body, 0o755);

    var collector = Collector.init(testing.allocator);
    defer collector.deinit();

    const transport = try openForTest(&fixture, .{
        .destination = "late.example",
        .remote_command = &.{},
        .diagnostics = collector.sink(),
        // The default wait can kill a busy Mac's fake ssh before it has
        // written its last line. Closing still returns as soon as it exits.
        .terminate_wait_ms = 10_000,
    });
    var closed = false;
    defer if (!closed) transport.close();

    const log = try fixture.waitForLogContains(testing.allocator, "ready", 10_000);
    defer testing.allocator.free(log);

    const output = try readUntilEof(transport, testing.allocator, 2000);
    defer testing.allocator.free(output);
    try testing.expectEqual(@as(usize, 0), output.len);

    transport.close();
    closed = true;
    try testing.expect(collector.anyTextContains("Connection refused"));
}

//! SSH transport for a remote machine.
//!
//! `open` spawns `/usr/bin/ssh` with an explicit argument vector. Each
//! transport is one machine connection and owns its own child process. SSH's
//! stdout carries the daemon protocol and nothing else. stderr is drained into
//! a separate bounded line buffer for diagnostics and never reaches the
//! protocol decoder, so a hostile remote cannot inject frames through it.
//!
//! The system `ssh` supplies keys, the agent, host checks, jump hosts and
//! `~/.ssh/config`. This module only chooses the destination, identity files,
//! jump host and askpass helper, and it passes every value as one argv entry.
//! It never builds a shell command.

const std = @import("std");
const c = std.c;
const connection_mod = @import("connection.zig");
const transport_mod = @import("transport.zig");

const Allocator = std.mem.Allocator;
const transport = transport_mod.Transport;

pub const default_executable = "/usr/bin/ssh";
pub const max_host_bytes = 255;
pub const max_jump_bytes = 1024;
pub const max_diagnostic_line = 4096;
const diagnostic_drain_budget = 64 * 1024;

/// What the UI should do with one line of SSH's stderr.
pub const DiagnosticKind = enum {
    stderr,
    host_key_changed,
    host_key_unknown,
    authentication_failed,
};

pub const Diagnostic = struct {
    kind: DiagnosticKind,
    /// Borrowed for the duration of the callback. Copy it to keep it.
    text: []const u8,
};

pub const DiagnosticSink = struct {
    context: *anyopaque,
    /// Called on the client I/O thread. It must not block or re-enter the
    /// connection.
    onDiagnostic: *const fn (context: *anyopaque, diagnostic: Diagnostic) void,
};

pub const Options = struct {
    /// Test seam. Production uses `/usr/bin/ssh`.
    executable: []const u8 = default_executable,
    /// `user@host`, `host`, or a bracketed IPv6 destination.
    destination: []const u8,
    port: ?u16 = null,
    identity_files: []const []const u8 = &.{},
    jump_host: ?[]const u8 = null,
    /// Absolute path to an askpass helper. When set, OpenSSH is forced to use
    /// it for password and host-key confirmation prompts.
    askpass: ?[]const u8 = null,
    /// Overrides `SSH_AUTH_SOCK` in the child. The app supplies the user's
    /// agent socket because launchd's inherited one is not enough (P0.8).
    agent_socket: ?[]const u8 = null,
    /// Command the remote shell runs. P17.2 replaces the path after install.
    remote_command: []const []const u8 = &.{ "davincid", "bridge" },
    diagnostics: ?DiagnosticSink = null,
    /// Test seam. How long `close` waits for ssh to exit before killing it.
    /// Anything ssh would still have written to stderr by then is lost.
    terminate_wait_ms: u64 = 200,
};

pub const ValidateError = error{
    InvalidExecutable,
    InvalidDestination,
    InvalidPort,
    InvalidIdentityFile,
    InvalidJumpHost,
    InvalidAskpass,
    InvalidAgentSocket,
    InvalidRemoteCommand,
};

pub const OpenError = ValidateError || error{
    Pipe,
    SetFlags,
    SpawnActions,
    SpawnAttributes,
    Spawn,
} || Allocator.Error;

pub fn validate(options: Options) ValidateError!void {
    if (options.executable.len == 0 or std.mem.indexOfScalar(u8, options.executable, 0) != null)
        return error.InvalidExecutable;
    try validateDestination(options.destination, error.InvalidDestination);
    if (options.port) |port| if (port == 0) return error.InvalidPort;
    for (options.identity_files) |path| {
        if (path.len == 0) return error.InvalidIdentityFile;
    }
    if (options.jump_host) |jump| try validateJumpHost(jump);
    if (options.askpass) |path| {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidAskpass;
    }
    if (options.agent_socket) |path| {
        if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null)
            return error.InvalidAgentSocket;
    }
    for (options.remote_command) |part| {
        if (std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidRemoteCommand;
    }
}

/// Opens one SSH process and returns its stdout/stdin as a transport.
///
/// Reconnecting means calling this again: an overrun or broken connection is
/// never repaired in place. Callers create one `Connector` per machine.
pub fn open(allocator: Allocator, options: Options) OpenError!transport {
    try validate(options);

    const self = try allocator.create(Session);
    errdefer allocator.destroy(self);
    self.* = .{
        .allocator = allocator,
        .options = options,
        .arena = std.heap.ArenaAllocator.init(allocator),
        .pid = 0,
        .stdin_fd = -1,
        .stdout_fd = -1,
        .stderr_fd = -1,
        .executable = undefined,
        .argv = undefined,
        .envp = undefined,
    };
    errdefer self.arena.deinit();

    const arena = self.arena.allocator();
    self.executable = try arena.dupeSentinel(u8, options.executable, 0);
    self.argv = @ptrCast((try buildArgv(arena, options)).ptr);
    self.envp = @ptrCast((try buildEnv(arena, options)).ptr);

    var stdin_pipe = try Pipe.create();
    defer stdin_pipe.deinit();
    var stdout_pipe = try Pipe.create();
    defer stdout_pipe.deinit();
    var stderr_pipe = try Pipe.create();
    defer stderr_pipe.deinit();

    try setNonblocking(stdin_pipe.fds[1]);
    try setNonblocking(stdout_pipe.fds[0]);
    try setNonblocking(stderr_pipe.fds[0]);

    try spawn(self, stdin_pipe.fds, stdout_pipe.fds, stderr_pipe.fds);
    errdefer terminateChild(self);

    self.stdin_fd = stdin_pipe.take(1);
    self.stdout_fd = stdout_pipe.take(0);
    self.stderr_fd = stderr_pipe.take(0);

    return .{ .context = self, .vtable = &vtable };
}

/// A factory for the client core's reconnect loop.
///
/// The `Options` slices are borrowed. Keep the `Connector` (and whatever it
/// borrows) alive for as long as connections are recreated.
pub const Connector = struct {
    options: Options,

    pub fn init(options: Options) Connector {
        return .{ .options = options };
    }

    pub fn connection(self: *Connector) connection_mod.Connector {
        return .{ .context = self, .connect = connectThunk };
    }

    fn connectThunk(context: *anyopaque, allocator: Allocator) transport_mod.ConnectError!transport {
        const self: *Connector = @ptrCast(@alignCast(context));
        return open(allocator, self.options) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            else => error.Connect,
        };
    }
};

const Session = struct {
    allocator: Allocator,
    options: Options,
    arena: std.heap.ArenaAllocator,
    pid: c.pid_t,
    stdin_fd: c.fd_t,
    stdout_fd: c.fd_t,
    stderr_fd: c.fd_t,
    executable: [:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    line: [max_diagnostic_line]u8 = undefined,
    line_len: usize = 0,
    reaped: bool = false,
    closed: bool = false,
};

const vtable: transport_mod.VTable = .{
    .read = read,
    .write = write,
    .close = closeContext,
    .read_fd = readFd,
    .write_fd = writeFd,
};

fn read(context: *anyopaque, buffer: []u8) transport_mod.Error!usize {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.closed) return transport_mod.Error.EndOfStream;

    // Drain diagnostics on every turn, not only when stdout is readable. A
    // host-key warning arrives on stderr while ssh may be waiting to exit.
    drainDiagnostics(self);
    if (buffer.len == 0) return 0;

    while (true) {
        const count = c.read(self.stdout_fd, buffer.ptr, buffer.len);
        if (count > 0) return @intCast(count);
        if (count == 0) {
            drainDiagnostics(self);
            flushLine(self);
            reapNoWait(self);
            return transport_mod.Error.EndOfStream;
        }
        switch (c.errno(count)) {
            .AGAIN => return transport_mod.Error.WouldBlock,
            .INTR => continue,
            .CONNRESET, .NOTCONN => {
                drainDiagnostics(self);
                flushLine(self);
                return transport_mod.Error.EndOfStream;
            },
            else => {
                drainDiagnostics(self);
                flushLine(self);
                return transport_mod.Error.Failed;
            },
        }
    }
}

fn write(context: *anyopaque, bytes: []const u8) transport_mod.Error!usize {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.closed) return transport_mod.Error.EndOfStream;
    if (bytes.len == 0) return 0;

    drainDiagnostics(self);
    while (true) {
        const count = c.write(self.stdin_fd, bytes.ptr, bytes.len);
        if (count > 0) return @intCast(count);
        if (count == 0) return transport_mod.Error.WouldBlock;
        switch (c.errno(count)) {
            .AGAIN => return transport_mod.Error.WouldBlock,
            .INTR => continue,
            .PIPE, .CONNRESET, .NOTCONN => {
                drainDiagnostics(self);
                flushLine(self);
                return transport_mod.Error.EndOfStream;
            },
            else => {
                drainDiagnostics(self);
                flushLine(self);
                return transport_mod.Error.Failed;
            },
        }
    }
}

fn closeContext(context: *anyopaque) void {
    const self: *Session = @ptrCast(@alignCast(context));
    if (self.closed) return;
    self.closed = true;

    if (self.stdin_fd >= 0) {
        _ = c.close(self.stdin_fd);
        self.stdin_fd = -1;
    }
    if (self.stdout_fd >= 0) {
        _ = c.close(self.stdout_fd);
        self.stdout_fd = -1;
    }
    drainDiagnostics(self);
    terminateChild(self);
    // Catch stderr emitted after stdout closes while the child is exiting.
    drainDiagnostics(self);
    flushLine(self);
    closeStderr(self);
    self.arena.deinit();
    const allocator = self.allocator;
    allocator.destroy(self);
}

fn readFd(context: *anyopaque) ?c.fd_t {
    const self: *Session = @ptrCast(@alignCast(context));
    return if (self.closed) null else self.stdout_fd;
}

fn writeFd(context: *anyopaque) ?c.fd_t {
    const self: *Session = @ptrCast(@alignCast(context));
    return if (self.closed) null else self.stdin_fd;
}

fn drainDiagnostics(self: *Session) void {
    if (self.stderr_fd < 0) return;
    var scratch: [4096]u8 = undefined;
    var total: usize = 0;
    while (total < diagnostic_drain_budget) {
        const count = c.read(self.stderr_fd, &scratch, scratch.len);
        if (count > 0) {
            feedDiagnostics(self, scratch[0..@intCast(count)]);
            total += @intCast(count);
            continue;
        }
        if (count == 0) {
            closeStderr(self);
            flushLine(self);
            return;
        }
        switch (c.errno(count)) {
            .AGAIN => return,
            .INTR => continue,
            else => {
                closeStderr(self);
                flushLine(self);
                return;
            },
        }
    }
}

fn closeStderr(self: *Session) void {
    if (self.stderr_fd < 0) return;
    _ = c.close(self.stderr_fd);
    self.stderr_fd = -1;
}

fn feedDiagnostics(self: *Session, bytes: []const u8) void {
    for (bytes) |byte| {
        if (byte == '\n') {
            flushLine(self);
            continue;
        }
        if (self.line_len == self.line.len) flushLine(self);
        self.line[self.line_len] = byte;
        self.line_len += 1;
    }
}

fn flushLine(self: *Session) void {
    if (self.line_len == 0) return;
    const text = self.line[0..self.line_len];
    self.line_len = 0;
    if (self.options.diagnostics) |sink| {
        sink.onDiagnostic(sink.context, .{ .kind = classify(text), .text = text });
    }
}

fn classify(text: []const u8) DiagnosticKind {
    if (containsIgnoreCase(text, "REMOTE HOST IDENTIFICATION HAS CHANGED") or
        containsIgnoreCase(text, "POSSIBLE DNS SPOOFING DETECTED"))
        return .host_key_changed;
    if (containsIgnoreCase(text, "AUTHENTICITY OF HOST") or
        containsIgnoreCase(text, "ARE YOU SURE YOU WANT TO CONTINUE"))
        return .host_key_unknown;
    if (containsIgnoreCase(text, "PERMISSION DENIED") or
        containsIgnoreCase(text, "TOO MANY AUTHENTICATION FAILURES"))
        return .authentication_failed;
    return .stderr;
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (haystack.len < needle.len) return false;
    var index: usize = 0;
    while (index + needle.len <= haystack.len) : (index += 1) {
        var offset: usize = 0;
        while (offset < needle.len) : (offset += 1) {
            if (std.ascii.toLower(haystack[index + offset]) != std.ascii.toLower(needle[offset]))
                break;
        }
        if (offset == needle.len) return true;
    }
    return false;
}

fn reapNoWait(self: *Session) void {
    if (self.reaped or self.pid <= 0) return;
    var status: c_int = 0;
    if (c.waitpid(self.pid, &status, wno_hang) != 0) self.reaped = true;
}

fn terminateChild(self: *Session) void {
    if (self.reaped or self.pid <= 0) return;
    _ = c.kill(self.pid, .TERM);
    var status: c_int = 0;
    var waited: u64 = 0;
    while (waited < self.options.terminate_wait_ms) : (waited += 5) {
        if (c.waitpid(self.pid, &status, wno_hang) != 0) {
            self.reaped = true;
            return;
        }
        sleepMs(5);
    }
    _ = c.kill(self.pid, .KILL);
    _ = c.waitpid(self.pid, &status, 0);
    self.reaped = true;
}

const wno_hang: c_int = 1;

fn sleepMs(ms: u64) void {
    const request: c.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = c.nanosleep(&request, null);
}

const Pipe = struct {
    fds: [2]c.fd_t,
    open: bool = true,

    fn create() OpenError!Pipe {
        var fds: [2]c.fd_t = undefined;
        if (c.pipe(&fds) != 0) return error.Pipe;
        // Keep every pipe descriptor above the standard three, so a file
        // action that closes the source cannot also close the child's stdio.
        for (&fds) |*fd| {
            if (fd.* > 2) continue;
            const moved = c.fcntl(fd.*, c.F.DUPFD_CLOEXEC, @as(c_int, 3));
            if (moved < 0) {
                _ = c.close(fds[0]);
                _ = c.close(fds[1]);
                return error.Pipe;
            }
            _ = c.close(fd.*);
            fd.* = moved;
        }
        return .{ .fds = fds };
    }

    fn deinit(self: *Pipe) void {
        if (!self.open) return;
        self.open = false;
        _ = c.close(self.fds[0]);
        _ = c.close(self.fds[1]);
    }

    /// Keeps one parent end and closes the child end.
    fn take(self: *Pipe, keep: usize) c.fd_t {
        const fd = self.fds[keep];
        _ = c.close(self.fds[1 - keep]);
        self.open = false;
        return fd;
    }
};

fn setNonblocking(fd: c.fd_t) OpenError!void {
    if (c.fcntl(fd, c.F.SETFL, @as(c_int, @bitCast(c.O{ .NONBLOCK = true }))) < 0)
        return error.SetFlags;
    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) < 0)
        return error.SetFlags;
}

extern "c" fn posix_spawnattr_setsigmask(
    attr: *c.posix_spawnattr_t,
    mask: *const c.sigset_t,
) c_int;
extern "c" fn posix_spawnattr_setsigdefault(
    attr: *c.posix_spawnattr_t,
    set: *const c.sigset_t,
) c_int;

fn spawn(
    self: *Session,
    stdin_pipe: [2]c.fd_t,
    stdout_pipe: [2]c.fd_t,
    stderr_pipe: [2]c.fd_t,
) OpenError!void {
    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return error.SpawnActions;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);

    if (c.posix_spawn_file_actions_adddup2(&actions, stdin_pipe[0], 0) != 0)
        return error.SpawnActions;
    if (c.posix_spawn_file_actions_adddup2(&actions, stdout_pipe[1], 1) != 0)
        return error.SpawnActions;
    if (c.posix_spawn_file_actions_adddup2(&actions, stderr_pipe[1], 2) != 0)
        return error.SpawnActions;
    for ([_]c.fd_t{ stdin_pipe[0], stdin_pipe[1], stdout_pipe[0], stdout_pipe[1], stderr_pipe[0], stderr_pipe[1] }) |fd| {
        if (c.posix_spawn_file_actions_addclose(&actions, fd) != 0) return error.SpawnActions;
    }

    var attributes: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attributes) != 0) return error.SpawnAttributes;
    defer _ = c.posix_spawnattr_destroy(&attributes);

    // CLOEXEC_DEFAULT: only the three standard descriptors survive.
    // SETSIGDEF + SETSIGMASK: the app's handlers and blocked mask must not
    // leak into ssh or its askpass helper.
    const flags: c.POSIX_SPAWN = .{
        .CLOEXEC_DEFAULT = true,
        .SETSIGDEF = true,
        .SETSIGMASK = true,
    };
    if (c.posix_spawnattr_setflags(&attributes, flags) != 0) return error.SpawnAttributes;

    var empty: c.sigset_t = undefined;
    _ = c.sigemptyset(&empty);
    if (posix_spawnattr_setsigmask(&attributes, &empty) != 0) return error.SpawnAttributes;
    var all: c.sigset_t = undefined;
    _ = c.sigfillset(&all);
    if (posix_spawnattr_setsigdefault(&attributes, &all) != 0) return error.SpawnAttributes;

    var pid: c.pid_t = undefined;
    const result = c.posix_spawn(&pid, self.executable.ptr, &actions, &attributes, self.argv, self.envp);
    if (result != 0) return error.Spawn;
    self.pid = pid;
}

fn buildArgv(arena: Allocator, options: Options) Allocator.Error![]const ?[*:0]const u8 {
    var args = std.ArrayList(?[*:0]const u8).empty;
    try addArg(&args, arena, options.executable);
    try addArg(&args, arena, "-T");
    try addArg(&args, arena, "-o");
    try addArg(&args, arena, "BatchMode=no");
    try addArg(&args, arena, "-o");
    try addArg(&args, arena, "StrictHostKeyChecking=ask");
    if (options.port) |port| {
        var text: [5]u8 = undefined;
        const length = std.fmt.printInt(&text, port, 10, .lower, .{});
        try addArg(&args, arena, "-p");
        try addArg(&args, arena, text[0..length]);
    }
    for (options.identity_files) |path| {
        try addArg(&args, arena, "-i");
        try addArg(&args, arena, path);
    }
    if (options.jump_host) |jump| {
        try addArg(&args, arena, "-J");
        try addArg(&args, arena, jump);
    }
    try addArg(&args, arena, "--");
    try addArg(&args, arena, options.destination);
    for (options.remote_command) |part| try addArg(&args, arena, part);
    try args.append(arena, null);
    return args.items;
}

fn addArg(
    list: *std.ArrayList(?[*:0]const u8),
    arena: Allocator,
    text: []const u8,
) Allocator.Error!void {
    const value = try arena.dupeSentinel(u8, text, 0);
    try list.append(arena, value.ptr);
}

fn buildEnv(arena: Allocator, options: Options) Allocator.Error![]const ?[*:0]const u8 {
    var env = std.ArrayList(?[*:0]const u8).empty;
    var index: usize = 0;
    while (c.environ[index]) |entry| : (index += 1) {
        const text = std.mem.span(entry);
        const key = text[0..(std.mem.indexOfScalar(u8, text, '=') orelse text.len)];
        if (options.agent_socket != null and std.mem.eql(u8, key, "SSH_AUTH_SOCK")) continue;
        if (options.askpass != null and
            (std.mem.eql(u8, key, "SSH_ASKPASS") or std.mem.eql(u8, key, "SSH_ASKPASS_REQUIRE")))
            continue;
        try env.append(arena, (try arena.dupeSentinel(u8, text, 0)).ptr);
    }
    if (options.agent_socket) |path| try addEnv(&env, arena, "SSH_AUTH_SOCK", path);
    if (options.askpass) |path| {
        try addEnv(&env, arena, "SSH_ASKPASS", path);
        // force also covers the unknown-host-key confirmation, which would
        // otherwise try to read the protocol stdin as if it were a terminal.
        try addEnv(&env, arena, "SSH_ASKPASS_REQUIRE", "force");
    }
    try env.append(arena, null);
    return env.items;
}

fn addEnv(
    list: *std.ArrayList(?[*:0]const u8),
    arena: Allocator,
    key: []const u8,
    value: []const u8,
) Allocator.Error!void {
    const text = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ key, value }, 0);
    try list.append(arena, text.ptr);
}

fn validateDestination(value: []const u8, comptime invalid: ValidateError) ValidateError!void {
    if (value.len == 0 or value.len > max_host_bytes) return invalid;
    if (value[0] == '-') return invalid;
    for (value) |byte| {
        if (!isAllowedHostByte(byte)) return invalid;
    }
}

fn isAllowedHostByte(byte: u8) bool {
    if (std.ascii.isAlphanumeric(byte)) return true;
    return switch (byte) {
        '.', '-', '_', '@', ':', '[', ']', '%', '+' => true,
        else => false,
    };
}

fn validateJumpHost(value: []const u8) ValidateError!void {
    if (value.len == 0 or value.len > max_jump_bytes) return error.InvalidJumpHost;
    var parts = std.mem.splitScalar(u8, value, ',');
    var any = false;
    while (parts.next()) |part| {
        any = true;
        validateDestination(part, error.InvalidJumpHost) catch return error.InvalidJumpHost;
    }
    if (!any) return error.InvalidJumpHost;
}

const testing = std.testing;

test {
    _ = @import("ssh-test.zig");
}

test "hostile destination bytes are rejected before a process starts" {
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "-oProxyCommand=id" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "host\nname" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "host name" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "host;rm -rf /" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "host/path" }));
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = "h\x00st" }));
    var long: [max_host_bytes + 1]u8 = @splat('a');
    try testing.expectError(error.InvalidDestination, validate(.{ .destination = &long }));
}

test "jump hosts are validated as a comma-separated destination list" {
    try testing.expectError(error.InvalidJumpHost, validate(.{ .destination = "ok.example", .jump_host = "" }));
    try testing.expectError(error.InvalidJumpHost, validate(.{ .destination = "ok.example", .jump_host = "-oProxyCommand=id" }));
    try testing.expectError(error.InvalidJumpHost, validate(.{ .destination = "ok.example", .jump_host = "good.example,,bad.example" }));
    try validate(.{ .destination = "ok.example", .jump_host = "user@a.example,user@b.example:2222" });
}

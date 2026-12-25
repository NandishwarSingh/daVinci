//! Client for the app endpoint on `app.sock` (docs/protocol.md, "App endpoint").
//!
//! The app endpoint speaks the daemon's frame header and control JSON with its
//! own handshake and method names. The CLI connects to it directly; it never
//! autostarts the app, so a missing socket is `error.AppNotRunning`.

const std = @import("std");
const c = std.c;
const protocol = @import("protocol");
const connection = @import("connection.zig");

pub const default_timeout_ms: u64 = 10 * std.time.ms_per_s;

pub const Error = error{
    AppNotRunning,
    AppNotReady,
    Denied,
    NotFound,
    InvalidParams,
    UnknownMethod,
    Timeout,
    EndOfStream,
    Connect,
    Handshake,
    Protocol,
    Read,
    Write,
    CallFailed,
} || std.mem.Allocator.Error;

pub const ClientKind = enum {
    cli,
    mcp,
    @"test",
};

pub const AppConnection = struct {
    allocator: std.mem.Allocator,
    stream: connection.Stream,
    decoder: protocol.Decoder,
    input: std.ArrayList(u8) = .empty,
    input_pos: usize = 0,
    next_request_id: u64 = 0,
    timeout_ms: u64 = default_timeout_ms,
    app_build: []u8 = &.{},
    last_code: ?[]u8 = null,
    last_message: ?[]u8 = null,

    pub fn deinit(self: *AppConnection) void {
        if (self.app_build.len != 0) self.allocator.free(self.app_build);
        if (self.last_code) |code| self.allocator.free(code);
        if (self.last_message) |message| self.allocator.free(message);
        self.decoder.deinit(self.allocator);
        self.input.deinit(self.allocator);
        self.stream.close();
        self.* = undefined;
    }

    /// The error code from the last failed call, if the endpoint sent one.
    pub fn lastErrorCode(self: *const AppConnection) []const u8 {
        return self.last_code orelse "";
    }

    /// The error message from the last failed call.
    pub fn lastErrorMessage(self: *const AppConnection) []const u8 {
        return self.last_message orelse "";
    }

    /// Sends one app method and returns its result object as JSON. The caller
    /// owns the returned bytes.
    pub fn call(self: *AppConnection, method: []const u8, params_json: []const u8) Error![]u8 {
        self.clearLastError();
        if (method.len == 0 or method.len > protocol.limits.control_json_max) return error.InvalidParams;

        const parsed_params = protocol.control.parseObject(self.allocator, params_json) catch
            return error.InvalidParams;
        defer parsed_params.deinit();

        const request_id = self.next_request_id;
        self.next_request_id +%= 1;

        const Request = struct {
            request_id: u64,
            method: []const u8,
            params: std.json.Value,
        };
        const payload = std.json.Stringify.valueAlloc(self.allocator, Request{
            .request_id = request_id,
            .method = method,
            .params = parsed_params.value,
        }, .{}) catch return error.OutOfMemory;
        defer self.allocator.free(payload);
        if (payload.len > protocol.limits.control_json_max) return error.Protocol;

        try self.writeFrame(.request, payload);

        while (true) {
            const frame = try self.readFrame();
            defer frame.deinit(self.allocator);
            switch (frame.header.message_type) {
                .response => return self.decodeResponse(request_id, frame.payload),
                .event, .resync => continue,
                else => return error.Protocol,
            }
        }
    }

    /// Subscribes to the given event kinds and returns an iterator over EVENT
    /// payloads.
    pub fn subscribe(self: *AppConnection, kinds: []const []const u8) Error!EventIterator {
        const Params = struct { kinds: []const []const u8 };
        const params = std.json.Stringify.valueAlloc(self.allocator, Params{ .kinds = kinds }, .{}) catch
            return error.OutOfMemory;
        defer self.allocator.free(params);

        const result = try self.call("events.subscribe", params);
        defer self.allocator.free(result);
        const parsed = protocol.control.parseObject(self.allocator, result) catch return error.Protocol;
        defer parsed.deinit();
        if (parsed.value.object.get("subscription") == null) return error.Protocol;
        return .{ .connection = self };
    }

    fn decodeResponse(self: *AppConnection, request_id: u64, payload: []const u8) Error![]u8 {
        const parsed = protocol.control.parseObject(self.allocator, payload) catch return error.Protocol;
        defer parsed.deinit();
        const object = parsed.value.object;

        const id_value = object.get("request_id") orelse return error.Protocol;
        const id = readU64(id_value) orelse return error.Protocol;
        if (id != request_id) return error.Protocol;

        if (object.get("result")) |result| {
            if (object.get("error") != null or result != .object) return error.Protocol;
            return std.json.Stringify.valueAlloc(self.allocator, result, .{}) catch return error.OutOfMemory;
        }
        const error_value = object.get("error") orelse return error.Protocol;
        if (error_value != .object) return error.Protocol;
        const code_value = error_value.object.get("code") orelse return error.Protocol;
        const message_value = error_value.object.get("message") orelse return error.Protocol;
        if (code_value != .string or code_value.string.len == 0 or message_value != .string) return error.Protocol;
        const reason_value = error_value.object.get("reason");
        const shown_message = if (reason_value) |reason|
            if (reason == .string and reason.string.len != 0) reason.string else message_value.string
        else
            message_value.string;

        self.setLastError(code_value.string, shown_message) catch return error.OutOfMemory;
        return errorForCode(code_value.string);
    }

    fn setLastError(self: *AppConnection, code: []const u8, message: []const u8) !void {
        self.clearLastError();
        const owned_code = try self.allocator.dupe(u8, code);
        errdefer self.allocator.free(owned_code);
        const owned_message = try self.allocator.dupe(u8, message);
        self.last_code = owned_code;
        self.last_message = owned_message;
    }

    fn clearLastError(self: *AppConnection) void {
        if (self.last_code) |code| self.allocator.free(code);
        if (self.last_message) |message| self.allocator.free(message);
        self.last_code = null;
        self.last_message = null;
    }

    fn writeFrame(self: *AppConnection, message_type: protocol.MessageType, payload: []const u8) Error!void {
        const total = protocol.encoder.encodedLen(payload.len) catch return error.Protocol;
        const buffer = try self.allocator.alloc(u8, total);
        defer self.allocator.free(buffer);
        const bytes = protocol.encode(buffer, .{ .message_type = message_type, .payload = payload }) catch
            return error.Protocol;
        self.stream.writeAll(bytes, self.timeout_ms) catch |failure| return mapTransport(failure);
    }

    fn readFrame(self: *AppConnection) Error!protocol.Frame {
        while (true) {
            var rest: []const u8 = self.input.items[self.input_pos..];
            const maybe_frame = self.decoder.next(self.allocator, &rest) catch return error.Protocol;
            self.input_pos = self.input.items.len - rest.len;
            if (maybe_frame) |frame| return frame;
            self.compact();
            var scratch: [4096]u8 = undefined;
            const count = self.stream.read(&scratch, self.timeout_ms) catch |failure| return mapTransport(failure);
            if (count == 0) return error.EndOfStream;
            try self.input.appendSlice(self.allocator, scratch[0..count]);
        }
    }

    fn compact(self: *AppConnection) void {
        if (self.input_pos == 0) return;
        const remaining = self.input.items.len - self.input_pos;
        if (remaining != 0) {
            std.mem.copyForwards(u8, self.input.items[0..remaining], self.input.items[self.input_pos..]);
        }
        self.input.shrinkRetainingCapacity(remaining);
        self.input_pos = 0;
    }
};

pub const EventIterator = struct {
    connection: *AppConnection,

    /// Returns the next EVENT payload as JSON, or null on RESYNC (the
    /// subscription ended). The caller owns the returned bytes.
    pub fn next(self: *EventIterator) Error!?[]u8 {
        while (true) {
            const frame = try self.connection.readFrame();
            defer frame.deinit(self.connection.allocator);
            switch (frame.header.message_type) {
                .event => {
                    const parsed = protocol.control.parseObject(self.connection.allocator, frame.payload) catch
                        return error.Protocol;
                    defer parsed.deinit();
                    return std.json.Stringify.valueAlloc(self.connection.allocator, parsed.value, .{}) catch
                        return error.OutOfMemory;
                },
                .resync => return null,
                else => continue,
            }
        }
    }
};

/// Connects to the app endpoint as a CLI client and performs the handshake.
/// Returns `error.AppNotRunning` when the app's socket is absent or refused.
pub fn connect(allocator: std.mem.Allocator) Error!AppConnection {
    return connectAs(allocator, .cli, null, null);
}

/// Connects and names the calling agent and pane in HELLO.
pub fn connectAs(
    allocator: std.mem.Allocator,
    kind: ClientKind,
    agent_name: ?[]const u8,
    pane: ?[]const u8,
) Error!AppConnection {
    const path = socketPath(allocator) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AppNotRunning,
    };
    defer allocator.free(path);

    const stream = openSocket(allocator, path) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.AppNotRunning,
    };
    return init(allocator, stream, kind, agent_name, pane);
}

/// Performs the app endpoint handshake over an already connected stream.
pub fn init(
    allocator: std.mem.Allocator,
    stream: connection.Stream,
    kind: ClientKind,
    agent_name: ?[]const u8,
    pane: ?[]const u8,
) Error!AppConnection {
    var self: AppConnection = .{
        .allocator = allocator,
        .stream = stream,
        .decoder = protocol.Decoder.init(protocol.limits.control_json_max),
    };
    errdefer {
        self.decoder.deinit(allocator);
        self.input.deinit(allocator);
        self.stream.close();
    }

    const Hello = struct {
        versions: []const u32,
        client_kind: []const u8,
        agent_name: ?[]const u8 = null,
        pane: ?[]const u8 = null,
    };
    const hello = std.json.Stringify.valueAlloc(allocator, Hello{
        .versions = &.{0},
        .client_kind = @tagName(kind),
        .agent_name = agent_name,
        .pane = pane,
    }, .{ .emit_null_optional_fields = false }) catch return error.OutOfMemory;
    defer allocator.free(hello);
    try self.writeFrame(.hello, hello);

    const frame = try self.readFrame();
    defer frame.deinit(allocator);
    if (frame.header.message_type != .welcome) return error.Handshake;
    const parsed = protocol.control.parseObject(allocator, frame.payload) catch return error.Handshake;
    defer parsed.deinit();
    const object = parsed.value.object;
    const version = readU64(object.get("version") orelse return error.Handshake) orelse return error.Handshake;
    if (version != 0) return error.Handshake;
    if (object.get("app_build")) |build| {
        if (build != .string) return error.Handshake;
        self.app_build = allocator.dupe(u8, build.string) catch return error.OutOfMemory;
    }
    return self;
}

/// The app endpoint's socket path: `DAVINCI_APP_SOCKET`, else `app.sock`
/// beside `DAVINCI_SOCKET`, else beside the account daemon socket.
pub fn socketPath(allocator: std.mem.Allocator) ![:0]u8 {
    const app_socket = envNonEmpty("DAVINCI_APP_SOCKET");
    const daemon_socket = envNonEmpty("DAVINCI_SOCKET");
    if (app_socket != null or daemon_socket != null)
        return socketPathFrom(allocator, app_socket, daemon_socket, null);

    const daemon = try @import("unix.zig").socketPath(allocator);
    defer allocator.free(daemon);
    return socketPathFrom(allocator, null, null, daemon);
}

fn socketPathFrom(
    allocator: std.mem.Allocator,
    app_socket: ?[]const u8,
    daemon_socket: ?[]const u8,
    default_daemon_socket: ?[]const u8,
) ![:0]u8 {
    if (app_socket) |path| {
        if (path.len != 0) return allocator.dupeSentinel(u8, path, 0);
    }
    const daemon = daemon_socket orelse default_daemon_socket orelse return error.NoHome;
    const dir = std.fs.path.dirname(daemon) orelse return error.NoHome;
    return std.fmt.allocPrintSentinel(allocator, "{s}/app.sock", .{dir}, 0);
}

fn envNonEmpty(name: [:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    const text = std.mem.span(value);
    if (text.len == 0) return null;
    return text;
}

const Sock = struct {
    allocator: std.mem.Allocator,
    fd: c.fd_t,

    fn stream(self: *Sock) connection.Stream {
        return .{
            .ctx = self,
            .readFn = read,
            .writeAllFn = writeAll,
            .closeFn = close,
        };
    }

    fn read(context: *anyopaque, buffer: []u8, timeout_ms: u64) connection.Error!usize {
        const self: *Sock = @ptrCast(@alignCast(context));
        if (buffer.len == 0) return 0;
        const deadline = nowMs() + timeout_ms;
        while (true) {
            const remaining = remainingMs(deadline);
            if (remaining == 0) return error.Timeout;
            var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.IN, .revents = 0 }};
            if (c.poll(&fds, fds.len, @intCast(remaining)) < 0) return error.Read;
            const count = c.read(self.fd, buffer.ptr, buffer.len);
            if (count > 0) return @intCast(count);
            if (count == 0) return error.EndOfStream;
            switch (c.errno(count)) {
                .AGAIN, .INTR => continue,
                else => return error.Read,
            }
        }
    }

    fn writeAll(context: *anyopaque, bytes: []const u8, timeout_ms: u64) connection.Error!void {
        const self: *Sock = @ptrCast(@alignCast(context));
        const deadline = nowMs() + timeout_ms;
        var offset: usize = 0;
        while (offset < bytes.len) {
            const remaining = remainingMs(deadline);
            if (remaining == 0) return error.Timeout;
            var fds = [_]c.pollfd{.{ .fd = self.fd, .events = c.POLL.OUT, .revents = 0 }};
            if (c.poll(&fds, fds.len, @intCast(remaining)) < 0) return error.Write;
            const count = c.write(self.fd, bytes[offset..].ptr, bytes.len - offset);
            if (count > 0) {
                offset += @intCast(count);
                continue;
            }
            if (count == 0) return error.Write;
            switch (c.errno(count)) {
                .AGAIN, .INTR => continue,
                else => return error.Write,
            }
        }
    }

    fn close(context: *anyopaque) void {
        const self: *Sock = @ptrCast(@alignCast(context));
        _ = c.close(self.fd);
        self.allocator.destroy(self);
    }
};

fn openSocket(allocator: std.mem.Allocator, path: [:0]const u8) !connection.Stream {
    const fd = c.socket(c.AF.UNIX, c.SOCK.STREAM, 0);
    if (fd < 0) return error.Connect;
    var owned = false;
    defer {
        if (!owned) _ = c.close(fd);
    }

    var address: c.sockaddr.un = .{ .path = @splat(0) };
    const written = std.fmt.bufPrintSentinel(&address.path, "{s}", .{path}, 0) catch return error.Connect;
    address.len = @intCast(@offsetOf(c.sockaddr.un, "path") + written.len);
    if (c.connect(fd, @ptrCast(&address), address.len) != 0) return error.Connect;

    if (c.fcntl(fd, c.F.SETFD, @as(c_int, c.FD_CLOEXEC)) != 0) return error.Connect;
    const nonblock: c_int = @bitCast(c.O{ .NONBLOCK = true });
    if (c.fcntl(fd, c.F.SETFL, nonblock) != 0) return error.Connect;

    const sock = try allocator.create(Sock);
    sock.* = .{ .allocator = allocator, .fd = fd };
    owned = true;
    return sock.stream();
}

fn mapTransport(failure: connection.Error) Error {
    return switch (failure) {
        error.Timeout => error.Timeout,
        error.EndOfStream => error.EndOfStream,
        error.Connect => error.Connect,
        error.Spawn => error.Connect,
        error.Handshake => error.Handshake,
        error.Protocol => error.Protocol,
        error.Read => error.Read,
        error.Write => error.Write,
        error.OutOfMemory => error.OutOfMemory,
    };
}

fn errorForCode(code: []const u8) Error {
    if (std.mem.eql(u8, code, "app_not_running")) return error.AppNotRunning;
    if (std.mem.eql(u8, code, "app_not_ready")) return error.AppNotReady;
    if (std.mem.eql(u8, code, "denied")) return error.Denied;
    if (std.mem.eql(u8, code, "not_found")) return error.NotFound;
    if (std.mem.eql(u8, code, "invalid_params") or std.mem.eql(u8, code, "invalid_request")) return error.InvalidParams;
    if (std.mem.eql(u8, code, "unknown_method")) return error.UnknownMethod;
    if (std.mem.eql(u8, code, "timeout")) return error.Timeout;
    return error.CallFailed;
}

pub fn readU64(value: std.json.Value) ?u64 {
    if (value != .number_string) return null;
    const token = value.number_string;
    if (token.len == 0) return null;
    for (token) |byte| if (!std.ascii.isDigit(byte)) return null;
    return std.fmt.parseInt(u64, token, 10) catch null;
}

fn nowMs() u64 {
    var time: c.timespec = undefined;
    if (c.clock_gettime(.MONOTONIC, &time) != 0) return 0;
    return @as(u64, @intCast(time.sec)) * 1000 + @as(u64, @intCast(time.nsec)) / std.time.ns_per_ms;
}

fn remainingMs(deadline: u64) u64 {
    const now = nowMs();
    return if (deadline > now) deadline - now else 0;
}

/// In-memory app endpoint for tests. It decodes real frames and replies with
/// scripted responses so the CLI's client code is exercised end to end.
pub const FakeApp = struct {
    pub const Reply = union(enum) {
        result: []const u8,
        failure: struct { code: []const u8, message: []const u8 },
    };

    pub const Step = struct {
        method: []const u8,
        reply: Reply,
    };

    allocator: std.mem.Allocator,
    steps: []const Step,
    index: usize = 0,
    calls: std.ArrayList([]const u8) = .empty,
    params: std.ArrayList([]u8) = .empty,
    inbound: std.ArrayList(u8) = .empty,
    position: usize = 0,
    outbound: std.ArrayList(u8) = .empty,
    out_position: usize = 0,
    decoder: protocol.Decoder,
    hello_payload: ?[]u8 = null,
    /// How long the client was ready to wait for the last reply.
    read_timeout_ms: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, steps: []const Step) FakeApp {
        return .{
            .allocator = allocator,
            .steps = steps,
            .decoder = protocol.Decoder.init(protocol.limits.control_json_max),
        };
    }

    pub fn deinit(self: *FakeApp) void {
        for (self.calls.items) |item| self.allocator.free(item);
        self.calls.deinit(self.allocator);
        for (self.params.items) |item| self.allocator.free(item);
        self.params.deinit(self.allocator);
        if (self.hello_payload) |payload| self.allocator.free(payload);
        self.decoder.deinit(self.allocator);
        self.inbound.deinit(self.allocator);
        self.outbound.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn stream(self: *FakeApp) connection.Stream {
        return .{
            .ctx = self,
            .readFn = read,
            .writeAllFn = writeAll,
            .closeFn = close,
        };
    }

    fn read(context: *anyopaque, buffer: []u8, timeout_ms: u64) connection.Error!usize {
        const self: *FakeApp = @ptrCast(@alignCast(context));
        self.read_timeout_ms = timeout_ms;
        const available = self.outbound.items.len - self.out_position;
        if (available == 0) return error.Timeout;
        const count = @min(available, buffer.len);
        @memcpy(buffer[0..count], self.outbound.items[self.out_position..][0..count]);
        self.out_position += count;
        return count;
    }

    fn writeAll(context: *anyopaque, bytes: []const u8, timeout_ms: u64) connection.Error!void {
        _ = timeout_ms;
        const self: *FakeApp = @ptrCast(@alignCast(context));
        try self.ingest(bytes);
    }

    fn close(context: *anyopaque) void {
        _ = context;
    }

    fn ingest(self: *FakeApp, bytes: []const u8) connection.Error!void {
        try self.inbound.appendSlice(self.allocator, bytes);
        while (true) {
            var rest: []const u8 = self.inbound.items[self.position..];
            const maybe_frame = self.decoder.next(self.allocator, &rest) catch return error.Protocol;
            self.position = self.inbound.items.len - rest.len;
            const frame = maybe_frame orelse break;
            try self.handle(frame);
            frame.deinit(self.allocator);
        }
        const remaining = self.inbound.items.len - self.position;
        if (remaining != 0) {
            std.mem.copyForwards(u8, self.inbound.items[0..remaining], self.inbound.items[self.position..]);
        }
        self.inbound.shrinkRetainingCapacity(remaining);
        self.position = 0;
    }

    fn handle(self: *FakeApp, frame: protocol.Frame) connection.Error!void {
        switch (frame.header.message_type) {
            .hello => {
                if (self.hello_payload) |old| self.allocator.free(old);
                self.hello_payload = try self.allocator.dupe(u8, frame.payload);
                try self.queueFrame(.welcome, "{\"version\":0,\"app_build\":\"test\",\"limits\":{\"frame_payload_bytes\":1048576,\"control_json_depth\":16,\"queued_events\":256}}");
            },
            .request => {
                const parsed = protocol.control.parseObject(self.allocator, frame.payload) catch return error.Protocol;
                defer parsed.deinit();
                const object = parsed.value.object;
                const id_value = object.get("request_id") orelse return error.Protocol;
                const id = readU64(id_value) orelse return error.Protocol;
                const method_value = object.get("method") orelse return error.Protocol;
                if (method_value != .string) return error.Protocol;
                const params_value = object.get("params") orelse return error.Protocol;
                const params_json = std.json.Stringify.valueAlloc(self.allocator, params_value, .{}) catch
                    return error.Protocol;
                try self.calls.append(self.allocator, try self.allocator.dupe(u8, method_value.string));
                try self.params.append(self.allocator, params_json);

                if (self.index >= self.steps.len) {
                    try self.queueError(id, "internal", "no scripted reply");
                    return;
                }
                const step = self.steps[self.index];
                self.index += 1;
                if (!std.mem.eql(u8, step.method, method_value.string)) {
                    try self.queueError(id, "internal", "unexpected method");
                    return;
                }
                switch (step.reply) {
                    .result => |json| try self.queueResult(id, json),
                    .failure => |failure| try self.queueError(id, failure.code, failure.message),
                }
            },
            else => {},
        }
    }

    fn queueResult(self: *FakeApp, request_id: u64, result_json: []const u8) !void {
        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"request_id\":{d},\"result\":{s}}}",
            .{ request_id, result_json },
        );
        defer self.allocator.free(payload);
        try self.queueFrame(.response, payload);
    }

    fn queueError(self: *FakeApp, request_id: u64, code: []const u8, message: []const u8) !void {
        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"request_id\":{d},\"error\":{{\"code\":\"{s}\",\"message\":\"{s}\"}}}}",
            .{ request_id, code, message },
        );
        defer self.allocator.free(payload);
        try self.queueFrame(.response, payload);
    }

    fn queueFrame(self: *FakeApp, message_type: protocol.MessageType, payload: []const u8) !void {
        const buffer = try self.allocator.alloc(u8, protocol.header_len + payload.len);
        defer self.allocator.free(buffer);
        const bytes = protocol.encode(buffer, .{ .message_type = message_type, .payload = payload }) catch
            return error.Protocol;
        try self.outbound.appendSlice(self.allocator, bytes);
    }
};

const testing = std.testing;

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

test "socket path selection uses explicit profile paths" {
    const explicit = try socketPathFrom(
        testing.allocator,
        "/tmp/daVinci-test/app-custom.sock",
        "/tmp/daVinci-test/run/davincid.sock",
        null,
    );
    defer testing.allocator.free(explicit);
    try testing.expectEqualStrings("/tmp/daVinci-test/app-custom.sock", explicit);

    const beside_daemon = try socketPathFrom(
        testing.allocator,
        null,
        "/tmp/daVinci-test/run/davincid.sock",
        null,
    );
    defer testing.allocator.free(beside_daemon);
    try testing.expectEqualStrings("/tmp/daVinci-test/run/app.sock", beside_daemon);

    const default_profile = try socketPathFrom(
        testing.allocator,
        null,
        null,
        "/tmp/daVinci-test-default/run/davincid.sock",
    );
    defer testing.allocator.free(default_profile);
    try testing.expectEqualStrings("/tmp/daVinci-test-default/run/app.sock", default_profile);
}

test "call performs the app handshake and returns result json" {
    const steps = [_]FakeApp.Step{
        .{ .method = "app.ping", .reply = .{ .result = "{\"ok\":true}" } },
    };
    var fake = FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();

    var conn = try init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();
    try testing.expectEqualStrings("test", conn.app_build);

    const result = try conn.call("app.ping", "{}");
    defer testing.allocator.free(result);
    try testing.expectEqualStrings("{\"ok\":true}", result);
    try testing.expectEqualStrings("app.ping", fake.calls.items[0]);
    try testing.expect(fake.hello_payload != null);
    try testing.expect(std.mem.indexOf(u8, fake.hello_payload.?, "\"versions\":[0]") != null);
    try testing.expect(std.mem.indexOf(u8, fake.hello_payload.?, "\"client_kind\":\"cli\"") != null);
}

test "call maps app errors and keeps the code and message" {
    const steps = [_]FakeApp.Step{
        .{ .method = "app.state", .reply = .{ .failure = .{ .code = "app_not_ready", .message = "starting" } } },
    };
    var fake = FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();

    var conn = try init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();

    try testing.expectError(error.AppNotReady, conn.call("app.state", "{}"));
    try testing.expectEqualStrings("app_not_ready", conn.lastErrorCode());
    try testing.expectEqualStrings("starting", conn.lastErrorMessage());
}

test "call reports AppNotRunning when the socket is absent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(path);
    const missing = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/missing.sock", .{path}, 0);
    defer testing.allocator.free(missing);
    try testing.expectError(error.Connect, openSocket(testing.allocator, missing));
}

test "bad params are rejected before writing a frame" {
    const steps = [_]FakeApp.Step{};
    var fake = FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();
    try testing.expectError(error.InvalidParams, conn.call("app.ping", "[]"));
    try testing.expectEqual(@as(usize, 0), fake.calls.items.len);
}

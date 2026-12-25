//! In-memory control peer for CLI tests. It decodes real REQUEST frames with
//! the protocol module, so tests prove the CLI sends valid control payloads,
//! and replies with scripted RESULT or ERROR frames.

const std = @import("std");
const protocol = @import("protocol");
const connection = @import("connection.zig");

pub const Reply = union(enum) {
    result: []const u8,
    failure: struct { code: []const u8, message: []const u8 },
};

pub const Step = struct {
    method: protocol.control.Method,
    reply: Reply,
};

pub const Script = struct {
    steps: []const Step,
    index: usize = 0,
    calls: std.ArrayList(protocol.control.Method) = .empty,
    /// The parameters of each call as JSON, in the same order as `calls`.
    params: std.ArrayList([]u8) = .empty,
    attach_exit: u8 = 0,

    pub fn deinit(self: *Script, allocator: std.mem.Allocator) void {
        self.calls.deinit(allocator);
        for (self.params.items) |json| allocator.free(json);
        self.params.deinit(allocator);
    }
};

pub const welcome_json =
    \\{"version":0,"daemon_id":"00000000000000000000000000000001","engine_build_id":"libghostty-vt-1.0.2","limits":{"frame_payload_bytes":1048576,"clients":64,"windows":64,"tabs":512,"panes":256,"control_json_depth":16,"queued_bytes_per_stream":4194304,"queued_bytes_per_client":16777216,"input_bytes_per_pane":16777216,"snapshot_bytes":536870912,"snapshot_chunk_bytes":65536,"image_bytes_per_pane":67108864}}
;

pub const Fake = struct {
    allocator: std.mem.Allocator,
    script: *Script,
    decoder: protocol.Decoder,
    inbound: std.ArrayList(u8) = .empty,
    position: usize = 0,
    outbound: std.ArrayList(u8) = .empty,
    out_position: usize = 0,
    welcome: []const u8 = welcome_json,

    pub fn init(allocator: std.mem.Allocator, script: *Script) Fake {
        return .{
            .allocator = allocator,
            .script = script,
            .decoder = protocol.Decoder.init(protocol.limits.control_json_max),
        };
    }

    pub fn deinit(self: *Fake) void {
        self.decoder.deinit(self.allocator);
        self.inbound.deinit(self.allocator);
        self.outbound.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn connector(self: *Fake) connection.Connector {
        return .{ .ctx = self, .connectFn = connect };
    }

    fn connect(context: *anyopaque, allocator: std.mem.Allocator, timeout_ms: u64) connection.Error!connection.Stream {
        _ = allocator;
        _ = timeout_ms;
        const self: *Fake = @ptrCast(@alignCast(context));
        return self.stream();
    }

    pub fn stream(self: *Fake) connection.Stream {
        return .{
            .ctx = self,
            .readFn = read,
            .writeAllFn = writeAll,
            .closeFn = close,
        };
    }

    fn read(context: *anyopaque, buffer: []u8, timeout_ms: u64) connection.Error!usize {
        _ = timeout_ms;
        const self: *Fake = @ptrCast(@alignCast(context));
        const available = self.outbound.items.len - self.out_position;
        if (available == 0) return error.Timeout;
        const count = @min(available, buffer.len);
        @memcpy(buffer[0..count], self.outbound.items[self.out_position..][0..count]);
        self.out_position += count;
        return count;
    }

    fn writeAll(context: *anyopaque, bytes: []const u8, timeout_ms: u64) connection.Error!void {
        _ = timeout_ms;
        const self: *Fake = @ptrCast(@alignCast(context));
        try self.ingest(bytes);
    }

    fn close(context: *anyopaque) void {
        _ = context;
    }

    fn ingest(self: *Fake, bytes: []const u8) connection.Error!void {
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

    fn handle(self: *Fake, frame: protocol.Frame) connection.Error!void {
        switch (frame.header.message_type) {
            .hello => try self.queueFrame(.welcome, self.welcome),
            .request => {
                const request = protocol.control.decodeRequest(self.allocator, 0, frame) catch
                    return error.Protocol;
                defer request.deinit();
                switch (request.outcome) {
                    .rejected => |code| try self.queueError(request.request_id, @tagName(code), "rejected"),
                    .call => |call| {
                        try self.script.calls.append(self.allocator, call.method);
                        const params: std.json.Value = .{ .object = call.params };
                        const recorded = try std.json.Stringify.valueAlloc(self.allocator, params, .{});
                        errdefer self.allocator.free(recorded);
                        try self.script.params.append(self.allocator, recorded);
                        if (self.script.index >= self.script.steps.len) {
                            try self.queueError(request.request_id, "internal", "no scripted reply");
                            return;
                        }
                        const step = self.script.steps[self.script.index];
                        self.script.index += 1;
                        if (step.method != call.method) {
                            try self.queueError(request.request_id, "internal", "unexpected method");
                            return;
                        }
                        switch (step.reply) {
                            .result => |json| try self.queueResult(request.request_id, json),
                            .failure => |failure| try self.queueError(request.request_id, failure.code, failure.message),
                        }
                    },
                }
            },
            else => {},
        }
    }

    fn queueResult(self: *Fake, request_id: u64, result_json: []const u8) !void {
        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"request_id\":{d},\"result\":{s}}}",
            .{ request_id, result_json },
        );
        defer self.allocator.free(payload);
        try self.queueFrame(.response, payload);
    }

    fn queueError(self: *Fake, request_id: u64, code: []const u8, message: []const u8) !void {
        const payload = try std.fmt.allocPrint(
            self.allocator,
            "{{\"request_id\":{d},\"error\":{{\"code\":\"{s}\",\"message\":\"{s}\"}}}}",
            .{ request_id, code, message },
        );
        defer self.allocator.free(payload);
        try self.queueFrame(.response, payload);
    }

    fn queueFrame(self: *Fake, message_type: protocol.MessageType, payload: []const u8) !void {
        const buffer = try self.allocator.alloc(u8, protocol.header_len + payload.len);
        defer self.allocator.free(buffer);
        const bytes = protocol.encode(buffer, .{ .message_type = message_type, .payload = payload }) catch
            return error.Protocol;
        try self.outbound.appendSlice(self.allocator, bytes);
    }
};

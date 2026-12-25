//! Run one shell command through the local daemon.
//!
//! This is the work behind `davinci run --here` and the command a remote
//! `davinci run --on` asks SSH to start. It opens a pane, types the command
//! with `exit $?` appended, waits for the pane to exit and reads the output
//! back. Nothing is retried.

const std = @import("std");
const protocol = @import("protocol");
const connection = @import("connection.zig");
const scripting = @import("scripting.zig");
const shell = @import("shell.zig");

pub const Outcome = struct {
    output: []u8,
    diagnostic: ?[]u8 = null,
    exit_code: u8,
    truncated: bool = false,
    timed_out: bool = false,

    pub fn deinit(self: Outcome, allocator: std.mem.Allocator) void {
        allocator.free(self.output);
        if (self.diagnostic) |text| allocator.free(text);
    }
};

/// Sends one command line to a fresh pane. The caller owns the returned
/// strings. Transport failures are returned; daemon and protocol failures
/// become a diagnostic outcome so the caller can still report the target.
pub fn execute(
    allocator: std.mem.Allocator,
    client: *connection.Client,
    command: []const []const u8,
    timeout_ms: u32,
) connection.Error!Outcome {
    const line = shell.join(allocator, command) catch return error.OutOfMemory;
    defer allocator.free(line);
    const text = std.fmt.allocPrint(allocator, "{s}; exit $?\n", .{line}) catch
        return error.OutOfMemory;
    defer allocator.free(text);
    if (text.len > protocol.limits.control_json_max) {
        return fail(allocator, 1, "the command is too long", .{});
    }

    const created = try call(client, .@"window.create", "{}");
    defer created.deinit();
    switch (created.outcome) {
        .result => {},
        .failure => |failure| return failureOutcome(allocator, "window.create", failure),
    }
    const window_id = try copyField(allocator, created, "window_id");
    defer allocator.free(window_id);
    const pane_id = try copyField(allocator, created, "pane_id");
    defer allocator.free(pane_id);
    const revision = readU64(resultObject(created) orelse
        return incomplete(allocator, "window.create"), "revision") orelse
        return incomplete(allocator, "window.create");

    const send_params = scripting.sendParams(allocator, pane_id, .{ .text = text }) catch
        return error.OutOfMemory;
    defer allocator.free(send_params);
    const sent = try call(client, .@"pane.send", send_params);
    defer sent.deinit();
    switch (sent.outcome) {
        .result => {},
        .failure => |failure| return failureOutcome(allocator, "pane.send", failure),
    }

    const wait_params = scripting.waitParams(allocator, pane_id, .{
        .kind = .exit,
        .timeout_ms = timeout_ms,
    }) catch return error.OutOfMemory;
    defer allocator.free(wait_params);
    const waited = try callWait(client, wait_params, timeout_ms);
    defer waited.deinit();
    switch (waited.outcome) {
        .result => {},
        .failure => |failure| return failureOutcome(allocator, "pane.wait", failure),
    }
    const wait_result = scripting.waitResult(resultObject(waited) orelse
        return incomplete(allocator, "pane.wait"), .exit) orelse
        return incomplete(allocator, "pane.wait");
    if (!wait_result.matched) {
        return .{
            .output = try empty(allocator),
            .diagnostic = try allocText(allocator, "timed out waiting for the command"),
            .exit_code = 4,
            .timed_out = true,
        };
    }
    const status = wait_result.exit orelse return incomplete(allocator, "pane.wait");
    const exit_code: u8 = switch (status.kind) {
        .exit => @intCast(std.math.clamp(status.code, 0, 255)),
        .signal => @intCast(@min(255, 128 + status.code)),
    };

    var output: std.ArrayList(u8) = .empty;
    errdefer output.deinit(allocator);
    var truncated = false;
    for ([_]scripting.Source{ .history, .screen }) |source| {
        const read_params = scripting.readParams(allocator, pane_id, .{
            .source = source,
        }) catch return error.OutOfMemory;
        defer allocator.free(read_params);
        const read_response = try call(client, .@"pane.read", read_params);
        defer read_response.deinit();
        switch (read_response.outcome) {
            .result => {},
            .failure => |failure| return failureOutcome(allocator, "pane.read", failure),
        }
        const decoded = scripting.readResult(resultObject(read_response) orelse
            return incomplete(allocator, "pane.read")) orelse
            return incomplete(allocator, "pane.read");
        output.appendSlice(allocator, decoded.text) catch return error.OutOfMemory;
        truncated = truncated or decoded.truncated;
    }
    trimTrailingBlank(&output);

    // The command is done; clear the one-shot window. A stale revision or a
    // close failure must not hide the result we already have.
    const close_params = std.fmt.allocPrint(
        allocator,
        "{{\"window_id\":\"{s}\",\"expected_revision\":{d}}}",
        .{ window_id, revision },
    ) catch return error.OutOfMemory;
    defer allocator.free(close_params);
    if (client.call(.@"window.close", close_params)) |response| {
        var closed = response;
        closed.deinit();
    } else |_| {}

    return .{
        .output = try output.toOwnedSlice(allocator),
        .exit_code = exit_code,
        .truncated = truncated,
    };
}

fn call(
    client: *connection.Client,
    method: protocol.control.Method,
    params: []const u8,
) connection.Error!protocol.control.Response {
    return client.call(method, params);
}

/// The daemon answers a wait no later than its deadline, so the client has to
/// read for longer than that. Every other call keeps the client's own limit.
fn callWait(
    client: *connection.Client,
    params: []const u8,
    wait_ms: u32,
) connection.Error!protocol.control.Response {
    const normal = client.timeout_ms;
    defer client.timeout_ms = normal;
    client.timeout_ms = normal +| wait_ms;
    return client.call(.@"pane.wait", params);
}

fn resultObject(response: protocol.control.Response) ?protocol.control.Object {
    return switch (response.outcome) {
        .result => |object| object,
        .failure => null,
    };
}

fn copyField(
    allocator: std.mem.Allocator,
    response: protocol.control.Response,
    key: []const u8,
) connection.Error![]u8 {
    const object = resultObject(response) orelse return error.Protocol;
    const text = readString(object, key) orelse return error.Protocol;
    return allocator.dupe(u8, text) catch return error.OutOfMemory;
}

fn failureOutcome(
    allocator: std.mem.Allocator,
    method: []const u8,
    failure: protocol.control.ErrorReply,
) connection.Error!Outcome {
    const text = std.fmt.allocPrint(
        allocator,
        "{s}: {s}: {s}",
        .{ method, @tagName(failure.code orelse .internal), failure.message },
    ) catch return error.OutOfMemory;
    return .{
        .output = try empty(allocator),
        .diagnostic = text,
        .exit_code = 1,
    };
}

fn incomplete(allocator: std.mem.Allocator, method: []const u8) connection.Error!Outcome {
    return fail(allocator, 1, "the daemon returned an incomplete {s} result", .{method});
}

fn fail(
    allocator: std.mem.Allocator,
    exit_code: u8,
    comptime format: []const u8,
    args: anytype,
) connection.Error!Outcome {
    const text = std.fmt.allocPrint(allocator, format, args) catch return error.OutOfMemory;
    return .{
        .output = try empty(allocator),
        .diagnostic = text,
        .exit_code = exit_code,
    };
}

fn allocText(allocator: std.mem.Allocator, text: []const u8) connection.Error![]u8 {
    return allocator.dupe(u8, text) catch return error.OutOfMemory;
}

fn empty(allocator: std.mem.Allocator) connection.Error![]u8 {
    return allocator.alloc(u8, 0) catch return error.OutOfMemory;
}

fn trimTrailingBlank(output: *std.ArrayList(u8)) void {
    var end = output.items.len;
    while (end > 0) {
        const byte = output.items[end - 1];
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') break;
        end -= 1;
    }
    output.shrinkRetainingCapacity(end);
}

fn readString(object: protocol.control.Object, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn readU64(object: protocol.control.Object, key: []const u8) ?u64 {
    const value = object.get(key) orelse return null;
    if (value != .number_string) return null;
    const token = value.number_string;
    if (token.len == 0) return null;
    for (token) |byte| {
        if (byte < '0' or byte > '9') return null;
    }
    return std.fmt.parseInt(u64, token, 10) catch null;
}

const testing = std.testing;

test "runs through the daemon, combines history and screen, and keeps the exit code" {
    const Fake = @import("test-server.zig");
    const create_ok =
        \\{"window_id":"11111111111111111111111111111111","tab_id":"22222222222222222222222222222222","pane_id":"33333333333333333333333333333333","revision":8}
    ;
    const wait_ok =
        \\{"matched":true,"exit":{"kind":"exit","code":3}}
    ;
    const history_ok =
        \\{"text":"old output\n","truncated":false}
    ;
    const screen_ok =
        \\{"text":"new output\n\n\n","truncated":true}
    ;
    const close_ok =
        \\{"revision":9}
    ;
    var script: Fake.Script = .{ .steps = &.{
        .{ .method = .@"window.create", .reply = .{ .result = create_ok } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.wait", .reply = .{ .result = wait_ok } },
        .{ .method = .@"pane.read", .reply = .{ .result = history_ok } },
        .{ .method = .@"pane.read", .reply = .{ .result = screen_ok } },
        .{ .method = .@"window.close", .reply = .{ .result = close_ok } },
    } };
    defer script.deinit(testing.allocator);
    var fake = Fake.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    var client = connection.Client.init(testing.allocator, fake.stream(), 1000);
    defer client.deinit();
    try client.handshake();

    const outcome = try execute(testing.allocator, &client, &.{ "echo", "hi" }, 500);
    defer outcome.deinit(testing.allocator);
    try testing.expectEqualStrings("old output\nnew output", outcome.output);
    try testing.expectEqual(@as(u8, 3), outcome.exit_code);
    try testing.expect(outcome.truncated);
    try testing.expect(!outcome.timed_out);
    try testing.expect(outcome.diagnostic == null);
    try testing.expectEqual(@as(usize, 6), script.calls.items.len);

    // Only the wait reads for longer than the client's own 1000 ms.
    for (script.calls.items) |method| {
        const expected: u64 = if (method == .@"pane.wait") 1500 else 1000;
        try testing.expectEqual(expected, script.read_timeouts.get(method).?);
    }
}

test "a wait timeout is exit 4 and does not read or close" {
    const Fake = @import("test-server.zig");
    const create_ok =
        \\{"window_id":"11111111111111111111111111111111","tab_id":"22222222222222222222222222222222","pane_id":"33333333333333333333333333333333","revision":8}
    ;
    var script: Fake.Script = .{ .steps = &.{
        .{ .method = .@"window.create", .reply = .{ .result = create_ok } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.wait", .reply = .{ .result = "{\"matched\":false}" } },
    } };
    defer script.deinit(testing.allocator);
    var fake = Fake.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    var client = connection.Client.init(testing.allocator, fake.stream(), 1000);
    defer client.deinit();
    try client.handshake();

    const outcome = try execute(testing.allocator, &client, &.{"slow"}, 10);
    defer outcome.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 4), outcome.exit_code);
    try testing.expect(outcome.timed_out);
    try testing.expectEqualStrings("", outcome.output);
    try testing.expect(std.mem.indexOf(u8, outcome.diagnostic.?, "timed out") != null);
    try testing.expectEqual(@as(usize, 3), script.calls.items.len);
}

test "the longest wait can't overflow the client's limit, and a failed one restores it" {
    const Fake = @import("test-server.zig");
    var script: Fake.Script = .{ .steps = &.{
        .{ .method = .@"pane.wait", .reply = .{ .failure = .{ .code = "not_found", .message = "gone" } } },
    } };
    defer script.deinit(testing.allocator);
    var fake = Fake.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    var client = connection.Client.init(testing.allocator, fake.stream(), std.math.maxInt(u64) - 1);
    defer client.deinit();
    try client.handshake();

    const params = try scripting.waitParams(testing.allocator, "33333333333333333333333333333333", .{
        .kind = .exit,
        .timeout_ms = std.math.maxInt(u32),
    });
    defer testing.allocator.free(params);
    const response = try callWait(&client, params, std.math.maxInt(u32));
    defer response.deinit();
    try testing.expect(response.outcome == .failure);
    try testing.expectEqual(std.math.maxInt(u64), script.read_timeouts.get(.@"pane.wait").?);
    try testing.expectEqual(std.math.maxInt(u64) - 1, client.timeout_ms);
}

test "a daemon failure becomes a diagnostic outcome" {
    const Fake = @import("test-server.zig");
    var script: Fake.Script = .{ .steps = &.{
        .{ .method = .@"window.create", .reply = .{ .failure = .{
            .code = "limit_exceeded",
            .message = "too many windows",
        } } },
    } };
    defer script.deinit(testing.allocator);
    var fake = Fake.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    var client = connection.Client.init(testing.allocator, fake.stream(), 1000);
    defer client.deinit();
    try client.handshake();

    const outcome = try execute(testing.allocator, &client, &.{"true"}, 500);
    defer outcome.deinit(testing.allocator);
    try testing.expectEqual(@as(u8, 1), outcome.exit_code);
    try testing.expect(std.mem.indexOf(u8, outcome.diagnostic.?, "limit_exceeded") != null);
    try testing.expect(std.mem.indexOf(u8, outcome.diagnostic.?, "too many windows") != null);
}

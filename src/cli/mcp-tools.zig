//! MCP tools for `davinci mcp` (P19.5): schemas and dispatch.

const std = @import("std");
const protocol = @import("protocol");
const connection = @import("connection.zig");
const app_endpoint = @import("app-endpoint.zig");
const agents = @import("agents.zig");
const worktree = @import("worktree.zig");
const scripting = @import("scripting.zig");
const key_mod = @import("key.zig");

pub const Env = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    connector: ?connection.Connector = null,
    app: ?*app_endpoint.AppConnection = null,
    /// The caller's pane from DAVINCI_PANE, used for "here" defaults.
    pane: ?[]const u8 = null,
};

pub const Catalog = struct {
    action_ids: []const []const u8 = &.{},
    config_keys: []const []const u8 = &.{},
    agent_names: []const []const u8 = &.{},
};

pub const ToolResult = struct {
    json: []u8,
    is_error: bool,
};

const Call = struct {
    env: Env,
    args: std.json.ObjectMap,
    last_code: []const u8 = "error",
    last_message: []const u8 = "",

    fn fail(self: *Call, code: []const u8, text: []const u8) error{CallFailed} {
        self.last_code = code;
        self.last_message = text;
        return error.CallFailed;
    }

    fn stringArg(self: *Call, name: []const u8) ?[]const u8 {
        const value = self.args.get(name) orelse return null;
        if (value != .string) return null;
        return value.string;
    }

    fn boolArg(self: *Call, name: []const u8) ?bool {
        const value = self.args.get(name) orelse return null;
        if (value != .bool) return null;
        return value.bool;
    }

    fn intArg(self: *Call, name: []const u8) ?u32 {
        const value = self.args.get(name) orelse return null;
        return switch (value) {
            .integer => |number| if (number >= 0 and number <= std.math.maxInt(u32)) @intCast(number) else null,
            .float => |number| if (number >= 0 and number <= std.math.maxInt(u32)) @intFromFloat(number) else null,
            .number_string => |text| std.fmt.parseInt(u32, text, 10) catch null,
            else => null,
        };
    }

    fn floatArg(self: *Call, name: []const u8) ?f64 {
        const value = self.args.get(name) orelse return null;
        return switch (value) {
            .integer => |number| @floatFromInt(number),
            .float => |number| number,
            .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
            else => null,
        };
    }

    fn hostArg(self: *Call) ?[]const u8 {
        return self.stringArg("host") orelse self.stringArg("machine");
    }

    /// Best-effort mirror refresh after a direct daemon change, then wait for
    /// the app's state to list the IDs we made. A missing app is not an error.
    fn syncApp(self: *Call, expected_panes: []const []const u8, expected_tab: ?[]const u8, expected_window: ?[]const u8) void {
        if (self.env.app == null) return;
        const synced = self.appCall("app.sync", "{}") catch return;
        self.env.allocator.free(synced);
        if (expected_panes.len == 0 and expected_tab == null and expected_window == null) return;
        var attempt: usize = 0;
        while (attempt < 150) : (attempt += 1) {
            if (self.stateHas(expected_panes, expected_tab, expected_window)) return;
            sleepMs(10);
        }
    }

    fn stateHas(self: *Call, expected_panes: []const []const u8, expected_tab: ?[]const u8, expected_window: ?[]const u8) bool {
        const state_json = self.appCall("app.state", "{}") catch return false;
        defer self.env.allocator.free(state_json);
        if (expected_window) |wanted| {
            if (!jsonContainsString(self.env.allocator, state_json, wanted)) return false;
        }
        if (expected_tab) |wanted| {
            if (!jsonContainsString(self.env.allocator, state_json, wanted)) return false;
        }
        for (expected_panes) |pane| {
            if (!jsonContainsString(self.env.allocator, state_json, pane)) return false;
        }
        return true;
    }

    fn appCallOptional(self: *Call, method: []const u8, params: []const u8) ?[]u8 {
        if (self.env.app == null) return null;
        return self.appCall(method, params) catch null;
    }

    fn valueArg(self: *Call, name: []const u8) ?std.json.Value {
        return self.args.get(name);
    }

    fn daemon(self: *Call) !connection.Client {
        agents.configure(self.env.io, self.env.connector);
        return agents.connectDaemon(self.env.allocator) catch |failure| {
            const code = agents.lastErrorCode();
            const text = agents.lastErrorMessage();
            return self.fail(
                if (code.len != 0) code else @errorName(failure),
                if (text.len != 0) text else "could not connect to the daemon",
            );
        };
    }

    fn daemonCall(self: *Call, client: *connection.Client, method: protocol.control.Method, params: []const u8) ![]u8 {
        return agents.callJson(self.env.allocator, client, method, params) catch |failure| {
            const code = agents.lastErrorCode();
            const text = agents.lastErrorMessage();
            return self.fail(
                if (code.len != 0) code else @errorName(failure),
                if (text.len != 0) text else "the daemon returned an error",
            );
        };
    }

    fn appCall(self: *Call, method: []const u8, params: []const u8) ![]u8 {
        const conn = self.env.app orelse return self.fail("app_not_running", "the app is not running");
        return conn.call(method, params) catch |failure| {
            const code = conn.lastErrorCode();
            const text = conn.lastErrorMessage();
            return self.fail(
                if (code.len != 0) code else @errorName(failure),
                if (text.len != 0) text else "the app returned an error",
            );
        };
    }

    fn resolvePane(self: *Call, client: *connection.Client, prefix: ?[]const u8) ![]u8 {
        const wanted = prefix orelse self.env.pane orelse
            return self.fail("invalid_params", "needs a pane");
        var found = agents.findPane(self.env.allocator, client, wanted) catch |failure| switch (failure) {
            error.NotFound => return self.fail("not_found", "no matching pane"),
            error.AmbiguousId => return self.fail("invalid_params", "the pane prefix matches more than one pane"),
            error.InvalidId => return self.fail("invalid_params", "a pane ID is 1 to 32 hexadecimal digits"),
            else => return self.fail("error", "could not resolve the pane"),
        };
        defer found.deinit(self.env.allocator);
        return self.env.allocator.dupe(u8, found.pane_id);
    }

    fn sendText(self: *Call, client: *connection.Client, pane_id: []const u8, text: []const u8) !void {
        const params = try scripting.sendParams(self.env.allocator, pane_id, .{ .text = text });
        defer self.env.allocator.free(params);
        const json = try self.daemonCall(client, .@"pane.send", params);
        self.env.allocator.free(json);
    }

    fn sendEnter(self: *Call, client: *connection.Client, pane_id: []const u8) !void {
        const event = key_mod.parse("Enter") catch return self.fail("invalid_params", "invalid key");
        const params = try scripting.sendParams(self.env.allocator, pane_id, .{ .key = event });
        defer self.env.allocator.free(params);
        const json = try self.daemonCall(client, .@"pane.send", params);
        self.env.allocator.free(json);
    }

    fn readPane(self: *Call, client: *connection.Client, pane_id: []const u8, source: scripting.Source, limit_bytes: ?u32) ![]u8 {
        const params = try scripting.readParams(self.env.allocator, pane_id, .{ .source = source, .limit_bytes = limit_bytes });
        defer self.env.allocator.free(params);
        const json = try self.daemonCall(client, .@"pane.read", params);
        defer self.env.allocator.free(json);
        const parsed = parseJson(self.env.allocator, json) catch return self.fail("error", "the daemon returned an invalid result");
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return self.fail("error", "the daemon returned an invalid result"),
        };
        const text = stringField(object, "text") orelse return self.fail("error", "the daemon returned an incomplete result");
        return self.env.allocator.dupe(u8, text);
    }
};

/// The person has a minute to answer and the app copies for at most ten, so
/// the app's own answer always arrives before this.
const transfer_timeout_ms = 12 * std.time.ms_per_min;

fn parseJson(allocator: std.mem.Allocator, text: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{ .parse_numbers = false });
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn objectField(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn failureResult(allocator: std.mem.Allocator, code: []const u8, text: []const u8) ToolResult {
    const Payload = struct {
        @"error": struct { code: []const u8, message: []const u8 },
    };
    const json = std.json.Stringify.valueAlloc(allocator, Payload{
        .@"error" = .{ .code = code, .message = text },
    }, .{}) catch allocator.dupe(u8, "{\"error\":{\"code\":\"internal\",\"message\":\"out of memory\"}}") catch unreachable;
    return .{ .json = json, .is_error = true };
}

/// Runs one tool. `arguments_json` is the MCP `arguments` object (or `{}`).
pub fn call(env: Env, tool: []const u8, arguments_json: []const u8) ToolResult {
    const parsed = parseJson(env.allocator, arguments_json) catch {
        return failureResult(env.allocator, "invalid_params", "arguments must be a JSON object");
    };
    defer parsed.deinit();
    const args = objectField(parsed.value) orelse {
        return failureResult(env.allocator, "invalid_params", "arguments must be a JSON object");
    };
    var state: Call = .{ .env = env, .args = args };
    const json = dispatch(&state, tool) catch |failure| {
        const code = state.last_code;
        var text = if (state.last_message.len != 0) state.last_message else @errorName(failure);
        if (std.mem.eql(u8, code, "denied")) {
            if (std.mem.eql(u8, text, "person_only")) {
                text = "person_only: only the person can change this setting in Settings or config.toml";
            } else if (std.mem.eql(u8, text, "needs_person")) {
                text = "needs_person: this call needs the person to confirm it";
            } else if (std.mem.eql(u8, text, "needs_grant")) {
                text = "needs_grant: the person must allow this once for this pane";
            }
        }
        return failureResult(env.allocator, code, text);
    };
    return .{ .json = json, .is_error = false };
}

fn dispatch(state: *Call, tool: []const u8) ![]u8 {
    if (std.mem.eql(u8, tool, "davinci_state")) return toolState(state);
    if (std.mem.eql(u8, tool, "davinci_actions")) return toolActions(state);
    if (std.mem.eql(u8, tool, "davinci_do")) return toolDo(state);
    if (std.mem.eql(u8, tool, "davinci_settings")) return toolSettings(state);
    if (std.mem.eql(u8, tool, "davinci_pane")) return toolPane(state);
    if (std.mem.eql(u8, tool, "davinci_send")) return toolSend(state);
    if (std.mem.eql(u8, tool, "davinci_read")) return toolRead(state);
    if (std.mem.eql(u8, tool, "davinci_wait")) return toolWait(state);
    if (std.mem.eql(u8, tool, "davinci_open")) return toolOpen(state);
    if (std.mem.eql(u8, tool, "davinci_agent_spawn")) return toolAgentSpawn(state);
    if (std.mem.eql(u8, tool, "davinci_agent_message")) return toolAgentMessage(state);
    if (std.mem.eql(u8, tool, "davinci_agents")) return toolAgents(state);
    if (std.mem.eql(u8, tool, "davinci_worktree")) return toolWorktree(state);
    if (std.mem.eql(u8, tool, "davinci_find")) return toolFind(state);
    if (std.mem.eql(u8, tool, "davinci_image")) return toolImage(state);
    if (std.mem.eql(u8, tool, "davinci_tab")) return toolTab(state);
    if (std.mem.eql(u8, tool, "davinci_window")) return toolWindow(state);
    if (std.mem.eql(u8, tool, "davinci_machine")) return toolMachine(state);
    return state.fail("unknown_tool", "no such tool");
}

fn jsonValueContainsString(
    allocator: std.mem.Allocator,
    value: std.json.Value,
    wanted: []const u8,
) bool {
    switch (value) {
        .string => |text| return std.mem.eql(u8, text, wanted),
        .array => |items| {
            for (items.items) |item| {
                if (jsonValueContainsString(allocator, item, wanted)) return true;
            }
            return false;
        },
        .object => |object| {
            var iterator = object.iterator();
            while (iterator.next()) |entry| {
                if (jsonValueContainsString(allocator, entry.value_ptr.*, wanted)) return true;
            }
            return false;
        },
        else => return false,
    }
}

fn jsonContainsString(allocator: std.mem.Allocator, json: []const u8, wanted: []const u8) bool {
    const parsed = parseJson(allocator, json) catch return false;
    defer parsed.deinit();
    return jsonValueContainsString(allocator, parsed.value, wanted);
}

fn numberAsU64(value: std.json.Value) ?u64 {
    return switch (value) {
        .integer => |number| if (number >= 0) @as(u64, @intCast(number)) else null,
        .float => |number| if (number >= 0) @as(u64, @intFromFloat(number)) else null,
        .number_string => |text| std.fmt.parseInt(u64, text, 10) catch null,
        else => null,
    };
}

fn currentRevision(state: *Call, client: *connection.Client) !u64 {
    const list_json = try state.daemonCall(client, .@"window.list", "{}");
    defer state.env.allocator.free(list_json);
    const parsed = parseJson(state.env.allocator, list_json) catch
        return state.fail("error", "incomplete window list");
    defer parsed.deinit();
    const object = objectField(parsed.value) orelse
        return state.fail("error", "incomplete window list");
    const revision_value = object.get("revision") orelse
        return state.fail("error", "incomplete window list");
    return numberAsU64(revision_value) orelse state.fail("error", "incomplete window list");
}

const WindowLocation = struct {
    window_id: []const u8,
    tab_id: []const u8,
    revision: u64,
};

fn locateWindow(
    state: *Call,
    client: *connection.Client,
    arena: std.mem.Allocator,
    wanted_window: ?[]const u8,
    wanted_tab: ?[]const u8,
    wanted_pane: ?[]const u8,
) !?WindowLocation {
    var offset: u32 = 0;
    var first_window: ?[]const u8 = null;
    while (true) {
        const params = if (offset == 0)
            try arena.dupe(u8, "{}")
        else
            try std.fmt.allocPrint(arena, "{{\"offset\":{d}}}", .{offset});
        const list_json = try state.daemonCall(client, .@"window.list", params);
        defer state.env.allocator.free(list_json);
        const parsed = parseJson(state.env.allocator, list_json) catch
            return state.fail("error", "incomplete window list");
        defer parsed.deinit();
        const root = objectField(parsed.value) orelse
            return state.fail("error", "incomplete window list");
        const revision = numberAsU64(root.get("revision") orelse return state.fail("error", "incomplete window list")) orelse
            return state.fail("error", "incomplete window list");
        const windows_value = root.get("windows") orelse return state.fail("error", "incomplete window list");
        if (windows_value != .array) return state.fail("error", "incomplete window list");
        for (windows_value.array.items) |window_value| {
            const window = objectField(window_value) orelse continue;
            const window_id = stringField(window, "window_id") orelse continue;
            if (first_window == null) first_window = try arena.dupe(u8, window_id);
            const tabs_value = window.get("tabs") orelse continue;
            if (tabs_value != .array) continue;
            if (wanted_window) |wanted| {
                if (!std.mem.eql(u8, window_id, wanted)) continue;
                if (wanted_tab == null and wanted_pane == null and tabs_value.array.items.len > 0) {
                    const first_tab = tabs_value.array.items[0];
                    if (objectField(first_tab)) |tab| {
                        if (stringField(tab, "tab_id")) |tab_id| {
                            return .{
                                .window_id = try arena.dupe(u8, window_id),
                                .tab_id = try arena.dupe(u8, tab_id),
                                .revision = revision,
                            };
                        }
                    }
                }
            }
            for (tabs_value.array.items) |tab_value| {
                const tab = objectField(tab_value) orelse continue;
                const tab_id = stringField(tab, "tab_id") orelse continue;
                var matches = wanted_window == null;
                if (wanted_window) |wanted| matches = std.mem.eql(u8, window_id, wanted);
                if (matches and wanted_tab != null) {
                    matches = std.mem.eql(u8, tab_id, wanted_tab.?);
                }
                if (matches and wanted_pane != null) {
                    matches = false;
                    if (tab.get("panes")) |panes_value| {
                        if (panes_value == .array) {
                            for (panes_value.array.items) |pane_value| {
                                if (objectField(pane_value)) |pane_obj| {
                                    if (stringField(pane_obj, "pane_id")) |pane_id| {
                                        if (std.mem.eql(u8, pane_id, wanted_pane.?)) matches = true;
                                    }
                                }
                            }
                        }
                    }
                }
                if (matches) {
                    return .{
                        .window_id = try arena.dupe(u8, window_id),
                        .tab_id = try arena.dupe(u8, tab_id),
                        .revision = revision,
                    };
                }
            }
            if (wanted_window) |wanted| {
                if (std.mem.eql(u8, window_id, wanted)) {
                    return .{
                        .window_id = try arena.dupe(u8, window_id),
                        .tab_id = try arena.dupe(u8, tab_idFromWindow(window) orelse ""),
                        .revision = revision,
                    };
                }
            }
        }
        const next = root.get("next_offset") orelse break;
        offset = switch (next) {
            .number_string => |text| std.fmt.parseInt(u32, text, 10) catch break,
            else => break,
        };
    }
    if (wanted_window == null and wanted_tab == null and wanted_pane == null) {
        if (first_window) |window_id| {
            const loc = (try locateWindow(state, client, arena, window_id, null, null)) orelse return null;
            return loc;
        }
    }
    return null;
}

fn tab_idFromWindow(window: std.json.ObjectMap) ?[]const u8 {
    const tabs = window.get("tabs") orelse return null;
    if (tabs != .array or tabs.array.items.len == 0) return null;
    const tab = objectField(tabs.array.items[0]) orelse return null;
    return stringField(tab, "tab_id");
}

fn splitOnePane(
    state: *Call,
    client: *connection.Client,
    arena: std.mem.Allocator,
    pane_id: []const u8,
    direction: []const u8,
    cwd: ?[]const u8,
    revision: *u64,
) ![]const u8 {
    const NewPane = struct { cwd: ?[]const u8 = null };
    const Params = struct { pane_id: []const u8, direction: []const u8, new_pane: ?NewPane = null };
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
        .pane_id = pane_id,
        .direction = direction,
        .new_pane = if (cwd != null) .{ .cwd = cwd } else null,
    }, .{ .emit_null_optional_fields = false });
    defer state.env.allocator.free(params);
    const json = try state.daemonCall(client, .@"pane.split", params);
    defer state.env.allocator.free(json);
    const parsed = parseJson(state.env.allocator, json) catch
        return state.fail("error", "the daemon returned an invalid split result");
    defer parsed.deinit();
    const object = objectField(parsed.value) orelse
        return state.fail("error", "the daemon returned an invalid split result");
    if (object.get("revision")) |value| {
        revision.* = numberAsU64(value) orelse revision.*;
    }
    const created = stringField(object, "pane_id") orelse
        return state.fail("error", "the daemon returned an invalid split result");
    return arena.dupe(u8, created);
}

fn splitPanesTiled(
    state: *Call,
    client: *connection.Client,
    arena: std.mem.Allocator,
    anchor: []const u8,
    count: u32,
    direction: ?[]const u8,
    cwd: ?[]const u8,
    out_ids: *std.ArrayList([]const u8),
    revision: *u64,
) !void {
    if (count == 0) return;
    if (direction) |dir| {
        var target: []const u8 = anchor;
        var created: u32 = 0;
        while (created < count) : (created += 1) {
            const next = try splitOnePane(state, client, arena, target, dir, cwd, revision);
            try out_ids.append(arena, next);
            target = next;
        }
        return;
    }
    if (count == 1) {
        const next = try splitOnePane(state, client, arena, anchor, "right", cwd, revision);
        try out_ids.append(arena, next);
        return;
    }
    const total = count + 1;
    const columns: u32 = @intFromFloat(@ceil(@sqrt(@as(f64, @floatFromInt(total)))));
    var columns_head: std.ArrayList([]const u8) = .empty;
    try columns_head.append(arena, anchor);
    while (columns_head.items.len < columns) {
        const next = try splitOnePane(
            state,
            client,
            arena,
            columns_head.items[columns_head.items.len - 1],
            "right",
            cwd,
            revision,
        );
        try out_ids.append(arena, next);
        try columns_head.append(arena, next);
    }
    var remaining = total - @as(u32, @intCast(columns_head.items.len));
    while (remaining > 0) {
        const in_row = @min(columns, remaining);
        var column: usize = 0;
        while (column < in_row) : (column += 1) {
            const next = try splitOnePane(
                state,
                client,
                arena,
                columns_head.items[column],
                "down",
                cwd,
                revision,
            );
            try out_ids.append(arena, next);
            columns_head.items[column] = next;
        }
        remaining -= in_row;
    }
}

fn sendCommandTo(state: *Call, client: *connection.Client, pane_id: []const u8, command: []const u8) !void {
    try state.sendText(client, pane_id, command);
    try state.sendEnter(client, pane_id);
}

fn toolState(state: *Call) ![]u8 {
    if (state.env.app != null) return state.appCall("app.state", "{}");

    var client = try state.daemon();
    defer client.deinit();
    var arena = std.heap.ArenaAllocator.init(state.env.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var windows_out: std.json.Array = .init(a);
    var offset: u32 = 0;
    while (true) {
        const params = if (offset == 0)
            try a.dupe(u8, "{}")
        else
            try std.fmt.allocPrint(a, "{{\"offset\":{d}}}", .{offset});
        const json = try state.daemonCall(&client, .@"window.list", params);
        defer state.env.allocator.free(json);
        const parsed = try parseJson(state.env.allocator, json);
        defer parsed.deinit();
        const object = objectField(parsed.value) orelse return state.fail("error", "incomplete window list");
        const windows = object.get("windows") orelse return state.fail("error", "incomplete window list");
        if (windows != .array) return state.fail("error", "incomplete window list");
        for (windows.array.items) |window| {
            const window_object = objectField(window) orelse continue;
            var tabs_out: std.json.Array = .init(a);
            const tabs = window_object.get("tabs") orelse continue;
            if (tabs != .array) continue;
            for (tabs.array.items) |tab| {
                const tab_object = objectField(tab) orelse continue;
                var panes_out: std.json.Array = .init(a);
                const panes = tab_object.get("panes") orelse continue;
                if (panes != .array) continue;
                for (panes.array.items) |pane| {
                    const pane_object = objectField(pane) orelse continue;
                    const pane_id = stringField(pane_object, "pane_id") orelse continue;
                    const kind = stringField(pane_object, "kind") orelse "terminal";
                    var pane_map: std.json.ObjectMap = .empty;
                    try pane_map.put(a, "pane_id", .{ .string = try a.dupe(u8, pane_id) });
                    try pane_map.put(a, "kind", .{ .string = try a.dupe(u8, kind) });
                    if (std.mem.eql(u8, kind, "terminal")) {
                        const info_params = try std.fmt.allocPrint(a, "{{\"pane_id\":\"{s}\"}}", .{pane_id});
                        const info_json = state.daemonCall(&client, .@"pane.info", info_params) catch "";
                        if (info_json.len != 0) {
                            defer state.env.allocator.free(info_json);
                            const info_parsed = parseJson(state.env.allocator, info_json) catch null;
                            if (info_parsed) |info| {
                                defer info.deinit();
                                if (objectField(info.value)) |info_object| {
                                    inline for (.{ "title", "cwd", "executable" }) |field| {
                                        if (stringField(info_object, field)) |value| {
                                            try pane_map.put(a, field, .{ .string = try a.dupe(u8, value) });
                                        }
                                    }
                                    if (stringField(info_object, "name")) |value| {
                                        try pane_map.put(a, "program", .{ .string = try a.dupe(u8, value) });
                                    }
                                }
                            }
                        }
                    }
                    try panes_out.append(.{ .object = pane_map });
                }
                var tab_map: std.json.ObjectMap = .empty;
                if (stringField(tab_object, "tab_id")) |tab_id| {
                    try tab_map.put(a, "tab_id", .{ .string = try a.dupe(u8, tab_id) });
                }
                try tab_map.put(a, "panes", .{ .array = panes_out });
                try tabs_out.append(.{ .object = tab_map });
            }
            var window_map: std.json.ObjectMap = .empty;
            if (stringField(window_object, "window_id")) |window_id| {
                try window_map.put(a, "window_id", .{ .string = try a.dupe(u8, window_id) });
            }
            if (stringField(window_object, "title")) |title| {
                try window_map.put(a, "title", .{ .string = try a.dupe(u8, title) });
            }
            try window_map.put(a, "tabs", .{ .array = tabs_out });
            try windows_out.append(.{ .object = window_map });
        }
        const next = object.get("next_offset") orelse break;
        offset = switch (next) {
            .number_string => |text| std.fmt.parseInt(u32, text, 10) catch break,
            else => break,
        };
    }

    var root: std.json.ObjectMap = .empty;
    try root.put(a, "windows", .{ .array = windows_out });
    if (state.env.pane) |pane| try root.put(a, "caller_pane", .{ .string = try a.dupe(u8, pane) });
    return std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = root }, .{});
}

fn toolActions(state: *Call) ![]u8 {
    const Params = struct { group: ?[]const u8 = null, query: ?[]const u8 = null };
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
        .group = state.stringArg("group"),
        .query = state.stringArg("query"),
    }, .{ .emit_null_optional_fields = false });
    defer state.env.allocator.free(params);
    return state.appCall("actions.list", params);
}

fn toolDo(state: *Call) ![]u8 {
    const action = state.stringArg("action") orelse return state.fail("invalid_params", "davinci_do needs an action");
    var pane_owned: ?[]u8 = null;
    defer if (pane_owned) |pane| state.env.allocator.free(pane);
    var pane = state.stringArg("pane");
    if (pane) |prefix| {
        if (prefix.len != 32) {
            if (state.daemon()) |client_value| {
                var client = client_value;
                defer client.deinit();
                pane_owned = try state.resolvePane(&client, prefix);
                pane = pane_owned;
            } else |_| {}
        }
    }
    const Params = struct {
        action: []const u8,
        pane: ?[]const u8 = null,
        params: ?std.json.Value = null,
    };
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
        .action = action,
        .pane = pane,
        .params = state.valueArg("params"),
    }, .{ .emit_null_optional_fields = false });
    defer state.env.allocator.free(params);
    return state.appCall("actions.invoke", params);
}

fn toolSettings(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_settings needs op");
    if (std.mem.eql(u8, op, "schema")) return state.appCall("config.schema", "{}");
    if (std.mem.eql(u8, op, "get")) {
        const Params = struct { keys: ?[]const []const u8 = null };
        var keys_buf: [1][]const u8 = undefined;
        var keys: ?[]const []const u8 = null;
        if (state.stringArg("key")) |key| {
            keys_buf[0] = key;
            keys = keys_buf[0..1];
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{ .keys = keys }, .{ .emit_null_optional_fields = false });
        defer state.env.allocator.free(params);
        return state.appCall("config.get", params);
    }
    if (std.mem.eql(u8, op, "set")) {
        const key = state.stringArg("key") orelse return state.fail("invalid_params", "config set needs a key");
        const value = state.valueArg("value") orelse return state.fail("invalid_params", "config set needs a value");
        const Params = struct { key: []const u8, value: std.json.Value };
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{ .key = key, .value = value }, .{});
        defer state.env.allocator.free(params);
        return state.appCall("config.set", params);
    }
    if (std.mem.eql(u8, op, "undo")) return state.appCall("config.undo", "{}");
    return state.fail("invalid_params", "op must be schema, get, set or undo");
}

fn toolPane(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_pane needs op");
    return toolPaneOp(state, op);
}

fn toolPaneOp(state: *Call, op: []const u8) ![]u8 {
    if (std.mem.eql(u8, op, "undo")) {
        var client = try state.daemon();
        defer client.deinit();
        const json = try state.daemonCall(&client, .@"pane.undo", "{}");
        state.syncApp(&.{}, null, null);
        return json;
    }
    if (std.mem.eql(u8, op, "new")) {
        if (state.hostArg()) |host| {
            const Params = struct {
                host: []const u8,
                kind: []const u8 = "window",
                count: ?u32 = null,
                direction: ?[]const u8 = null,
                cwd: ?[]const u8 = null,
                command: ?[]const u8 = null,
                title: ?[]const u8 = null,
            };
            const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
                .host = host,
                .count = state.intArg("count"),
                .direction = state.stringArg("direction"),
                .cwd = state.stringArg("cwd"),
                .command = state.stringArg("command"),
                .title = state.stringArg("title"),
            }, .{ .emit_null_optional_fields = false });
            defer state.env.allocator.free(params);
            return state.appCall("machine.open", params);
        }
        var client = try state.daemon();
        defer client.deinit();
        var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const count = state.intArg("count") orelse 1;
        if (count == 0 or count > 64) return state.fail("invalid_params", "count must be from 1 through 64");
        const direction = state.stringArg("direction");
        if (direction) |value| {
            if (agents.Direction.fromText(value) == null) {
                return state.fail("invalid_params", "direction must be left, right, up or down");
            }
        }
        const cwd = state.stringArg("cwd");
        var window_id: []const u8 = undefined;
        var tab_id: []const u8 = undefined;
        var first_pane: []const u8 = undefined;
        var revision: u64 = 0;
        var made_with_app = false;
        if (state.env.app != null) {
            const win_json = state.appCall("window.new", "{}") catch null;
            if (win_json) |win_json_owned| {
                defer state.env.allocator.free(win_json_owned);
                const win_parsed = parseJson(state.env.allocator, win_json_owned) catch null;
                if (win_parsed) |parsed_win| {
                    defer parsed_win.deinit();
                    if (objectField(parsed_win.value)) |win_obj| {
                        if (stringField(win_obj, "window_id")) |wid| {
                            if (stringField(win_obj, "tab_id")) |tid| {
                                if (stringField(win_obj, "pane_id")) |pid| {
                                    window_id = try a.dupe(u8, wid);
                                    tab_id = try a.dupe(u8, tid);
                                    first_pane = try a.dupe(u8, pid);
                                    made_with_app = true;
                                }
                            }
                        }
                    }
                }
            }
        }
        if (!made_with_app) {
            const NewPane = struct { cwd: ?[]const u8 = null };
            const Params = struct { title: ?[]const u8 = null, tab_title: ?[]const u8 = null, pane: ?NewPane = null };
            const params = try std.json.Stringify.valueAlloc(a, Params{
                .title = state.stringArg("title"),
                .tab_title = state.stringArg("tab_title"),
                .pane = if (cwd != null) .{ .cwd = cwd } else null,
            }, .{ .emit_null_optional_fields = false });
            const json = try state.daemonCall(&client, .@"window.create", params);
            defer state.env.allocator.free(json);
            const parsed = parseJson(state.env.allocator, json) catch
                return state.fail("error", "the daemon returned an invalid window result");
            defer parsed.deinit();
            const object = objectField(parsed.value) orelse
                return state.fail("error", "the daemon returned an invalid window result");
            window_id = try a.dupe(u8, stringField(object, "window_id") orelse
                return state.fail("error", "the daemon returned an invalid window result"));
            tab_id = try a.dupe(u8, stringField(object, "tab_id") orelse
                return state.fail("error", "the daemon returned an invalid window result"));
            first_pane = try a.dupe(u8, stringField(object, "pane_id") orelse
                return state.fail("error", "the daemon returned an invalid window result"));
            revision = if (object.get("revision")) |value| numberAsU64(value) orelse 0 else 0;
        }
        var created: std.ArrayList([]const u8) = .empty;
        try created.append(a, first_pane);
        if (count > 1) {
            try splitPanesTiled(state, &client, a, first_pane, count - 1, direction, cwd, &created, &revision);
        }
        if (state.stringArg("command")) |command| {
            for (created.items) |pane| try sendCommandTo(state, &client, pane, command);
        }
        state.syncApp(created.items, tab_id, window_id);
        const Out = struct {
            window_id: []const u8,
            tab_id: []const u8,
            pane_id: []const u8,
            pane_ids: []const []const u8,
            revision: u64,
        };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{
            .window_id = window_id,
            .tab_id = tab_id,
            .pane_id = first_pane,
            .pane_ids = created.items,
            .revision = revision,
        }, .{});
    }
    if (std.mem.eql(u8, op, "split")) {
        if (state.hostArg()) |host| {
            const Params = struct {
                host: []const u8,
                kind: []const u8 = "pane",
                count: ?u32 = null,
                direction: ?[]const u8 = null,
                cwd: ?[]const u8 = null,
                command: ?[]const u8 = null,
                pane: ?[]const u8 = null,
            };
            const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
                .host = host,
                .count = state.intArg("count"),
                .direction = state.stringArg("direction"),
                .cwd = state.stringArg("cwd"),
                .command = state.stringArg("command"),
                .pane = state.stringArg("pane"),
            }, .{ .emit_null_optional_fields = false });
            defer state.env.allocator.free(params);
            return state.appCall("machine.open", params);
        }
        var client = try state.daemon();
        defer client.deinit();
        var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
        defer state.env.allocator.free(pane_id);
        const count = state.intArg("count") orelse 1;
        if (count == 0 or count > 64) return state.fail("invalid_params", "count must be from 1 through 64");
        const direction = state.stringArg("direction");
        if (direction) |value| {
            if (agents.Direction.fromText(value) == null) {
                return state.fail("invalid_params", "direction must be left, right, up or down");
            }
        }
        const ratio = state.floatArg("ratio");
        if (ratio) |value| {
            if (!(value > 0 and value < 1)) return state.fail("invalid_params", "ratio must be between 0 and 1");
            if (state.env.app == null) return state.fail("app_not_running", "a split ratio needs the app");
        }
        const cwd = state.stringArg("cwd");
        var revision: u64 = 0;
        var created: std.ArrayList([]const u8) = .empty;
        try splitPanesTiled(state, &client, a, pane_id, count, direction, cwd, &created, &revision);
        if (state.stringArg("command")) |command| {
            for (created.items) |pane| try sendCommandTo(state, &client, pane, command);
        }
        if (ratio) |value| {
            const first = created.items[0];
            const Resize = struct { pane: []const u8, ratio: f64 };
            const resize_params = try std.json.Stringify.valueAlloc(state.env.allocator, Resize{
                .pane = first,
                .ratio = value,
            }, .{});
            defer state.env.allocator.free(resize_params);
            const resized = try state.appCall("pane.resize", resize_params);
            state.env.allocator.free(resized);
        }
        state.syncApp(created.items, null, null);
        const Out = struct {
            pane_id: []const u8,
            pane_ids: []const []const u8,
            revision: u64,
        };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{
            .pane_id = created.items[0],
            .pane_ids = created.items,
            .revision = revision,
        }, .{});
    }
    if (std.mem.eql(u8, op, "close")) {
        var client = try state.daemon();
        defer client.deinit();
        const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
        defer state.env.allocator.free(pane_id);
        const revision = try currentRevision(state, &client);
        const params = try std.fmt.allocPrint(state.env.allocator, "{{\"pane_id\":\"{s}\",\"expected_revision\":{d}}}", .{ pane_id, revision });
        defer state.env.allocator.free(params);
        const json = try state.daemonCall(&client, .@"pane.close", params);
        state.syncApp(&.{}, null, null);
        return json;
    }
    if (std.mem.eql(u8, op, "focus")) {
        var client = try state.daemon();
        defer client.deinit();
        const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
        defer state.env.allocator.free(pane_id);
        const app_params = try std.fmt.allocPrint(state.env.allocator, "{{\"pane\":\"{s}\"}}", .{pane_id});
        if (state.appCallOptional("pane.focus", app_params)) |json| {
            state.env.allocator.free(app_params);
            return json;
        }
        state.env.allocator.free(app_params);
        const params = try std.fmt.allocPrint(state.env.allocator, "{{\"pane_id\":\"{s}\"}}", .{pane_id});
        defer state.env.allocator.free(params);
        return state.daemonCall(&client, .@"pane.focus", params);
    }
    if (std.mem.eql(u8, op, "resize")) {
        var client = try state.daemon();
        defer client.deinit();
        const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
        defer state.env.allocator.free(pane_id);
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        try map.put(state.env.allocator, "pane", .{ .string = pane_id });
        if (state.floatArg("ratio")) |ratio| {
            try map.put(state.env.allocator, "ratio", .{ .float = ratio });
        }
        if (state.stringArg("direction")) |direction| {
            if (agents.Direction.fromText(direction) == null) {
                return state.fail("invalid_params", "direction must be left, right, up or down");
            }
            try map.put(state.env.allocator, "direction", .{ .string = direction });
        }
        if (state.floatArg("amount")) |amount| {
            try map.put(state.env.allocator, "amount", .{ .float = amount });
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        return state.appCall("pane.resize", params);
    }
    if (std.mem.eql(u8, op, "zoom") or std.mem.eql(u8, op, "equalize")) {
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        if (state.stringArg("pane")) |pane| {
            const resolved = if (state.env.app != null) blk: {
                var client = try state.daemon();
                defer client.deinit();
                break :blk try state.resolvePane(&client, pane);
            } else try state.env.allocator.dupe(u8, pane);
            defer state.env.allocator.free(resolved);
            try map.put(state.env.allocator, "pane", .{ .string = resolved });
        }
        if (std.mem.eql(u8, op, "zoom")) {
            if (state.boolArg("zoomed")) |flag| {
                try map.put(state.env.allocator, "zoomed", .{ .bool = flag });
            }
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        return state.appCall(if (std.mem.eql(u8, op, "zoom")) "pane.zoom" else "pane.equalize", params);
    }
    if (std.mem.eql(u8, op, "swap") or std.mem.eql(u8, op, "move")) {
        var client = try state.daemon();
        defer client.deinit();
        const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
        defer state.env.allocator.free(pane_id);
        const other_name = if (std.mem.eql(u8, op, "swap")) "other" else "beside";
        const other_raw = state.stringArg(other_name) orelse return state.fail("invalid_params", "davinci_pane needs the second pane");
        const other = try state.resolvePane(&client, other_raw);
        defer state.env.allocator.free(other);
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        try map.put(state.env.allocator, "pane", .{ .string = pane_id });
        try map.put(state.env.allocator, other_name, .{ .string = other });
        if (std.mem.eql(u8, op, "move")) {
            const direction = state.stringArg("direction") orelse "right";
            if (agents.Direction.fromText(direction) == null) {
                return state.fail("invalid_params", "direction must be left, right, up or down");
            }
            try map.put(state.env.allocator, "direction", .{ .string = direction });
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        return state.appCall(if (std.mem.eql(u8, op, "swap")) "pane.swap" else "pane.move", params);
    }
    if (std.mem.eql(u8, op, "rename")) {
        const title = state.stringArg("title") orelse state.stringArg("name") orelse
            return state.fail("invalid_params", "davinci_pane rename needs a title");
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        if (state.stringArg("pane")) |pane| {
            var client = try state.daemon();
            defer client.deinit();
            const resolved = try state.resolvePane(&client, pane);
            defer state.env.allocator.free(resolved);
            try map.put(state.env.allocator, "pane", .{ .string = resolved });
        }
        try map.put(state.env.allocator, "name", .{ .string = title });
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        return state.appCall("session.rename", params);
    }
    if (std.mem.eql(u8, op, "drop") or std.mem.eql(u8, op, "download")) {
        const is_drop = std.mem.eql(u8, op, "drop");
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        // The app resolves the pane: the local daemon doesn't know remote panes.
        const pane = state.stringArg("pane") orelse "";
        if (pane.len == 0) return state.fail("invalid_params", "davinci_pane drop and download need a pane");
        try map.put(state.env.allocator, "pane", .{ .string = pane });
        // The app checks these, so the rules for paths are in one place.
        const fields: []const []const u8 = if (is_drop)
            &.{ "files", "directory", "overwrite" }
        else
            &.{ "paths", "folder", "overwrite" };
        for (fields) |name| {
            if (state.valueArg(name)) |value| try map.put(state.env.allocator, name, value);
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        if (state.env.app) |app| app.timeout_ms = transfer_timeout_ms;
        defer if (state.env.app) |app| {
            app.timeout_ms = app_endpoint.default_timeout_ms;
        };
        return state.appCall(if (is_drop) "pane.drop" else "pane.download", params);
    }
    return state.fail("invalid_params", "op must be new, split, close, focus, resize, swap, move, zoom, equalize, rename, undo, drop or download");
}

fn toolSend(state: *Call) ![]u8 {
    var client = try state.daemon();
    defer client.deinit();
    const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
    defer state.env.allocator.free(pane_id);
    const text = state.stringArg("text");
    const key_text = state.stringArg("key");
    if (text == null and key_text == null) return state.fail("invalid_params", "davinci_send needs text or key");
    if (text != null and key_text != null) return state.fail("invalid_params", "davinci_send takes text or key, not both");
    if (text) |value| {
        try state.sendText(&client, pane_id, value);
        if (state.boolArg("submit") orelse false) try state.sendEnter(&client, pane_id);
    }
    if (key_text) |spec| {
        const event = key_mod.parse(spec) catch return state.fail("invalid_params", "invalid key spelling");
        const params = try scripting.sendParams(state.env.allocator, pane_id, .{ .key = event });
        defer state.env.allocator.free(params);
        const json = try state.daemonCall(&client, .@"pane.send", params);
        state.env.allocator.free(json);
    }
    return state.env.allocator.dupe(u8, "{\"sent\":true}");
}

fn toolRead(state: *Call) ![]u8 {
    var client = try state.daemon();
    defer client.deinit();
    const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
    defer state.env.allocator.free(pane_id);
    const source: scripting.Source = if (state.stringArg("source")) |value|
        std.meta.stringToEnum(scripting.Source, value) orelse return state.fail("invalid_params", "source must be screen or history")
    else
        .screen;
    const limit = state.intArg("limit");
    const params = try scripting.readParams(state.env.allocator, pane_id, .{ .source = source, .limit_bytes = limit });
    defer state.env.allocator.free(params);
    return state.daemonCall(&client, .@"pane.read", params);
}

fn toolWait(state: *Call) ![]u8 {
    var client = try state.daemon();
    defer client.deinit();
    const pane_id = try state.resolvePane(&client, state.stringArg("pane"));
    defer state.env.allocator.free(pane_id);
    const kind = state.stringArg("kind") orelse return state.fail("invalid_params", "davinci_wait needs kind");
    const timeout_ms = state.intArg("timeout_ms") orelse 30_000;

    if (std.mem.eql(u8, kind, "quiet")) {
        const start = nowMs();
        var last_change = start;
        var previous: ?[]u8 = null;
        defer if (previous) |bytes| state.env.allocator.free(bytes);
        while (true) {
            const screen = try state.readPane(&client, pane_id, .screen, null);
            if (previous) |old| {
                const changed = !std.mem.eql(u8, old, screen);
                state.env.allocator.free(old);
                previous = screen;
                if (changed) last_change = nowMs();
            } else {
                previous = screen;
            }
            const now = nowMs();
            if (now - last_change >= 500) return state.env.allocator.dupe(u8, "{\"matched\":true}");
            if (now - start >= timeout_ms) return state.env.allocator.dupe(u8, "{\"matched\":false}");
            sleepMs(200);
        }
    }

    const wait_kind: scripting.WaitKind = if (std.mem.eql(u8, kind, "prompt"))
        .prompt
    else if (std.mem.eql(u8, kind, "text"))
        .text
    else if (std.mem.eql(u8, kind, "exit"))
        .exit
    else
        return state.fail("invalid_params", "kind must be prompt, text, exit or quiet");
    const match_text = state.stringArg("text");
    if (wait_kind == .text and (match_text == null or match_text.?.len == 0)) {
        return state.fail("invalid_params", "a text wait needs text");
    }
    const params = try scripting.waitParams(state.env.allocator, pane_id, .{
        .kind = wait_kind,
        .text = match_text,
        .timeout_ms = timeout_ms,
    });
    defer state.env.allocator.free(params);
    return state.daemonCall(&client, .@"pane.wait", params);
}

fn toolOpen(state: *Call) ![]u8 {
    var client = try state.daemon();
    defer client.deinit();
    const url = state.stringArg("url") orelse return state.fail("invalid_params", "davinci_open needs a url");
    const direction = state.stringArg("direction") orelse "right";
    if (agents.Direction.fromText(direction) == null) return state.fail("invalid_params", "direction must be left, right, up or down");
    const pane_prefix = state.stringArg("pane") orelse state.env.pane;
    const json = if (pane_prefix) |prefix| blk: {
        const pane_id = try state.resolvePane(&client, prefix);
        defer state.env.allocator.free(pane_id);
        const NewPane = struct { kind: []const u8, url: []const u8 };
        const Params = struct { pane_id: []const u8, direction: []const u8, new_pane: NewPane };
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
            .pane_id = pane_id,
            .direction = direction,
            .new_pane = .{ .kind = "browser", .url = url },
        }, .{});
        defer state.env.allocator.free(params);
        break :blk try state.daemonCall(&client, .@"pane.split", params);
    } else blk: {
        const NewPane = struct { kind: []const u8, url: []const u8 };
        const Params = struct { pane: NewPane };
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
            .pane = .{ .kind = "browser", .url = url },
        }, .{});
        defer state.env.allocator.free(params);
        break :blk try state.daemonCall(&client, .@"window.create", params);
    };
    // Browser panes are not part of the terminal tab mirror; refresh the
    // app without waiting for a terminal pane ID to appear.
    state.syncApp(&.{}, null, null);
    return json;
}

fn toolAgentSpawn(state: *Call) ![]u8 {
    const agent = state.stringArg("agent") orelse return state.fail("invalid_params", "davinci_agent_spawn needs an agent");
    const direction: ?[]const u8 = state.stringArg("direction");
    if (direction) |value| {
        if (agents.Direction.fromText(value) == null) {
            return state.fail("invalid_params", "direction must be left, right, up or down");
        }
    }
    const of = state.stringArg("of");

    var worktree_path: ?[]u8 = null;
    defer if (worktree_path) |path| state.env.allocator.free(path);
    if (state.valueArg("worktree")) |wt_value| {
        const wt = objectField(wt_value) orelse return state.fail("invalid_params", "worktree must be an object");
        const branch = stringField(wt, "branch") orelse return state.fail("invalid_params", "worktree needs a branch");
        const base = stringField(wt, "base");
        agents.configure(state.env.io, state.env.connector);
        var added = worktree.worktreeAdd(state.env.allocator, .{
            .branch = branch,
            .base = base,
            .of = of,
        }) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not create the worktree",
            );
        };
        defer added.deinit(state.env.allocator);
        worktree_path = try state.env.allocator.dupe(u8, added.path);
    }

    agents.configure(state.env.io, state.env.connector);
    var spawned = agents.spawn(state.env.allocator, .{
        .name = agent,
        .task = state.stringArg("task"),
        .direction = direction,
        .of = of,
        .cwd = worktree_path,
        .title = state.stringArg("title"),
    }) catch {
        return state.fail(
            if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
            if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not spawn the agent",
        );
    };
    defer spawned.deinit(state.env.allocator);
    var expected = [_][]const u8{spawned.pane_id};
    state.syncApp(expected[0..], null, null);

    const Out = struct {
        pane_id: []const u8,
        cwd: []const u8,
        command: []const u8,
        worktree: ?[]const u8 = null,
    };
    return std.json.Stringify.valueAlloc(state.env.allocator, Out{
        .pane_id = spawned.pane_id,
        .cwd = spawned.cwd,
        .command = spawned.command,
        .worktree = worktree_path,
    }, .{ .emit_null_optional_fields = false });
}

fn toolAgentMessage(state: *Call) ![]u8 {
    const pane = state.stringArg("pane") orelse return state.fail("invalid_params", "davinci_agent_message needs a pane");
    const text = state.stringArg("text") orelse return state.fail("invalid_params", "davinci_agent_message needs text");
    agents.configure(state.env.io, state.env.connector);
    var sent = agents.message(state.env.allocator, .{
        .pane = pane,
        .text = text,
        .wait = state.boolArg("wait") orelse false,
        .timeout_ms = state.intArg("timeout_ms") orelse 120_000,
    }) catch {
        return state.fail(
            if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
            if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not message the pane",
        );
    };
    defer sent.deinit(state.env.allocator);
    const Out = struct { sent: bool, reply: ?[]const u8 = null, timed_out: bool };
    return std.json.Stringify.valueAlloc(state.env.allocator, Out{
        .sent = sent.sent,
        .reply = sent.reply,
        .timed_out = sent.timed_out,
    }, .{ .emit_null_optional_fields = false });
}

fn toolAgents(state: *Call) ![]u8 {
    agents.configure(state.env.io, state.env.connector);
    const panes = agents.list(state.env.allocator) catch {
        return state.fail(
            if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
            if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not list agents",
        );
    };
    defer agents.freeAgentPanes(state.env.allocator, panes);
    const Out = struct { agents: []const agents.AgentPane };
    return std.json.Stringify.valueAlloc(state.env.allocator, Out{ .agents = panes }, .{ .emit_null_optional_fields = false });
}

fn toolWorktree(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_worktree needs op");
    agents.configure(state.env.io, state.env.connector);
    if (std.mem.eql(u8, op, "add")) {
        const branch = state.stringArg("branch") orelse return state.fail("invalid_params", "worktree add needs a branch");
        var added = worktree.worktreeAdd(state.env.allocator, .{
            .branch = branch,
            .base = state.stringArg("base"),
            .path = state.stringArg("path"),
            .of = null,
        }) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not add the worktree",
            );
        };
        defer added.deinit(state.env.allocator);
        const Out = struct { path: []const u8, branch: []const u8 };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{ .path = added.path, .branch = added.branch }, .{});
    }
    if (std.mem.eql(u8, op, "list")) {
        var owned_repo: ?[]u8 = null;
        defer if (owned_repo) |path| state.env.allocator.free(path);
        const repo_arg: []const u8 = if (state.stringArg("repo")) |given|
            given
        else blk: {
            owned_repo = agents.paneCwdFor(state.env.allocator, null) catch null;
            break :blk owned_repo orelse "";
        };
        const list = worktree.worktreeList(state.env.allocator, repo_arg) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not list worktrees",
            );
        };
        defer worktree.freeWorktrees(state.env.allocator, list);
        const Item = struct { path: []const u8, branch: ?[]const u8 = null, head: ?[]const u8 = null };
        var items = try state.env.allocator.alloc(Item, list.len);
        defer state.env.allocator.free(items);
        for (list, 0..) |item, index| {
            items[index] = .{ .path = item.path, .branch = item.branch, .head = item.head };
        }
        const Out = struct { worktrees: []const Item };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{ .worktrees = items }, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, op, "remove")) {
        const force = state.boolArg("force") orelse false;
        var target: ?[]const u8 = state.stringArg("path");
        var resolved: ?[]u8 = null;
        defer if (resolved) |path| state.env.allocator.free(path);
        if (target == null) {
            const branch = state.stringArg("branch") orelse return state.fail("invalid_params", "worktree remove needs a path or branch");
            var owned_repo: ?[]u8 = null;
            defer if (owned_repo) |path| state.env.allocator.free(path);
            const repo_arg: []const u8 = if (state.stringArg("repo")) |given|
                given
            else blk: {
                owned_repo = agents.paneCwdFor(state.env.allocator, null) catch null;
                break :blk owned_repo orelse "";
            };
            const list = worktree.worktreeList(state.env.allocator, repo_arg) catch {
                return state.fail("error", "could not list worktrees");
            };
            defer worktree.freeWorktrees(state.env.allocator, list);
            for (list) |item| {
                if (item.branch) |item_branch| {
                    if (std.mem.eql(u8, item_branch, branch)) {
                        resolved = try state.env.allocator.dupe(u8, item.path);
                        target = resolved;
                    }
                }
            }
            if (target == null) return state.fail("not_found", "no worktree or branch with that name");
        }
        worktree.worktreeRemove(state.env.allocator, target.?, force) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not remove the worktree",
            );
        };
        const Out = struct { removed: bool, path: []const u8 };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{ .removed = true, .path = target.? }, .{});
    }
    if (std.mem.eql(u8, op, "diff")) {
        var diff = worktree.worktreeDiff(state.env.allocator, .{
            .path = state.stringArg("path"),
            .branch = state.stringArg("branch"),
            .repo = state.stringArg("repo"),
            .of = state.stringArg("pane"),
            .base = state.stringArg("base"),
            .file = state.stringArg("file"),
        }) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "error",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "could not diff the worktree",
            );
        };
        defer diff.deinit(state.env.allocator);
        return std.json.Stringify.valueAlloc(state.env.allocator, diff, .{ .emit_null_optional_fields = false });
    }
    if (std.mem.eql(u8, op, "comment")) {
        const pane = state.stringArg("pane") orelse return state.fail("invalid_params", "worktree comment needs a pane");
        if (pane.len == 0) return state.fail("invalid_params", "worktree comment needs a pane");
        const file = state.stringArg("file") orelse return state.fail("invalid_params", "worktree comment needs a file");
        const line = state.intArg("line") orelse return state.fail("invalid_params", "worktree comment needs a line");
        if (line == 0) return state.fail("invalid_params", "line must be at least 1");
        const comment = state.stringArg("comment") orelse return state.fail("invalid_params", "worktree comment needs comment text");
        const removed = state.boolArg("removed") orelse false;
        const wait = state.boolArg("wait") orelse false;
        const timeout_ms = state.intArg("timeout_ms") orelse 120_000;

        const message = worktree.formatLineComment(state.env.allocator, file, line, removed, comment) catch {
            return state.fail(
                if (agents.lastErrorCode().len != 0) agents.lastErrorCode() else "invalid_params",
                if (agents.lastErrorMessage().len != 0) agents.lastErrorMessage() else "invalid comment parameters",
            );
        };
        defer state.env.allocator.free(message);

        var client = try state.daemon();
        defer client.deinit();
        const pane_id = try state.resolvePane(&client, pane);
        defer state.env.allocator.free(pane_id);

        var screen_before: ?[]u8 = null;
        defer if (screen_before) |bytes| state.env.allocator.free(bytes);
        if (wait) {
            screen_before = state.readPane(&client, pane_id, .screen, null) catch null;
        }

        try state.sendText(&client, pane_id, message);
        try state.sendEnter(&client, pane_id);

        var reply: ?[]u8 = null;
        defer if (reply) |bytes| state.env.allocator.free(bytes);
        if (wait) {
            const start = nowMs();
            var last_change = start;
            var last_screen: ?[]u8 = null;
            defer if (last_screen) |bytes| state.env.allocator.free(bytes);
            while (true) {
                const screen = state.readPane(&client, pane_id, .screen, null) catch break;
                if (last_screen) |previous| {
                    const changed = !std.mem.eql(u8, previous, screen);
                    state.env.allocator.free(previous);
                    last_screen = screen;
                    if (changed) last_change = nowMs();
                } else {
                    last_screen = screen;
                }
                const now = nowMs();
                if (now - last_change >= 500) break;
                if (now - start >= timeout_ms) break;
                sleepMs(200);
            }
            if (last_screen) |after| {
                const changed = if (screen_before) |before| !std.mem.eql(u8, before, after) else after.len != 0;
                if (changed) {
                    const trimmed = std.mem.trim(u8, after, "\n");
                    if (trimmed.len != 0) reply = try state.env.allocator.dupe(u8, trimmed);
                }
            }
        }

        const Out = struct {
            sent: bool,
            pane_id: []const u8,
            file: []const u8,
            line: u32,
            removed: bool,
            message: []const u8,
            reply: ?[]const u8 = null,
        };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{
            .sent = true,
            .pane_id = pane_id,
            .file = file,
            .line = line,
            .removed = removed,
            .message = message,
            .reply = reply,
        }, .{ .emit_null_optional_fields = false });
    }
    return state.fail("invalid_params", "op must be add, list, remove, diff or comment");
}

fn toolFind(state: *Call) ![]u8 {
    const pane = state.stringArg("pane") orelse state.env.pane orelse return state.fail("invalid_params", "davinci_find needs a pane");
    const query = state.stringArg("query") orelse return state.fail("invalid_params", "davinci_find needs a query");
    var pane_id: []const u8 = pane;
    var owned: ?[]u8 = null;
    defer if (owned) |id| state.env.allocator.free(id);
    if (pane.len != 32) {
        if (state.daemon()) |client_value| {
            var client = client_value;
            defer client.deinit();
            owned = try state.resolvePane(&client, pane);
            pane_id = owned.?;
        } else |_| {}
    }
    const Params = struct { pane: []const u8, query: []const u8 };
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{ .pane = pane_id, .query = query }, .{});
    defer state.env.allocator.free(params);
    return state.appCall("ui.find", params);
}

fn toolImage(state: *Call) ![]u8 {
    const pane = state.stringArg("pane") orelse state.env.pane orelse return state.fail("invalid_params", "davinci_image needs a pane");
    var pane_id: []const u8 = pane;
    var owned: ?[]u8 = null;
    defer if (owned) |id| state.env.allocator.free(id);
    if (pane.len != 32) {
        if (state.daemon()) |client_value| {
            var client = client_value;
            defer client.deinit();
            owned = try state.resolvePane(&client, pane);
            pane_id = owned.?;
        } else |_| {}
    }
    const Params = struct { pane: []const u8 };
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{ .pane = pane_id }, .{});
    defer state.env.allocator.free(params);
    return state.appCall("pane.image", params);
}

fn flattenTabs(state: *Call, source_json: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const parsed = parseJson(state.env.allocator, source_json) catch
        return state.fail("error", "the state could not be read");
    defer parsed.deinit();
    const root = objectField(parsed.value) orelse
        return state.fail("error", "the state could not be read");
    const windows_value = root.get("windows") orelse
        return state.fail("error", "the state could not be read");
    if (windows_value != .array) return state.fail("error", "the state could not be read");
    var tabs: std.json.Array = .init(a);
    for (windows_value.array.items) |window_value| {
        const window = objectField(window_value) orelse continue;
        const window_id = stringField(window, "window_id") orelse "";
        const tabs_value = window.get("tabs") orelse continue;
        if (tabs_value != .array) continue;
        for (tabs_value.array.items) |tab_value| {
            const tab = objectField(tab_value) orelse continue;
            var object: std.json.ObjectMap = .empty;
            try object.put(a, "window_id", .{ .string = try a.dupe(u8, window_id) });
            try object.put(a, "tab_id", .{ .string = try a.dupe(u8, stringField(tab, "tab_id") orelse "") });
            try object.put(a, "title", .{ .string = try a.dupe(u8, stringField(tab, "title") orelse "") });
            var pane_ids: std.json.Array = .init(a);
            if (tab.get("panes")) |panes_value| {
                if (panes_value == .array) {
                    for (panes_value.array.items) |pane_value| {
                        if (objectField(pane_value)) |pane| {
                            if (stringField(pane, "pane_id")) |pane_id| {
                                try pane_ids.append(.{ .string = try a.dupe(u8, pane_id) });
                            }
                        }
                    }
                }
            }
            try object.put(a, "pane_ids", .{ .array = pane_ids });
            try tabs.append(.{ .object = object });
        }
    }
    var result: std.json.ObjectMap = .empty;
    try result.put(a, "tabs", .{ .array = tabs });
    return std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = result }, .{});
}

fn toolTab(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_tab needs op");
    if (std.mem.eql(u8, op, "list")) {
        if (state.env.app != null) {
            const source = try state.appCall("app.state", "{}");
            defer state.env.allocator.free(source);
            return flattenTabs(state, source);
        }
        var client = try state.daemon();
        defer client.deinit();
        const source = try state.daemonCall(&client, .@"window.list", "{}");
        defer state.env.allocator.free(source);
        return flattenTabs(state, source);
    }
    if (std.mem.eql(u8, op, "new")) {
        if (state.hostArg()) |host| {
            const Params = struct {
                host: []const u8,
                kind: []const u8 = "tab",
                count: ?u32 = null,
                direction: ?[]const u8 = null,
                cwd: ?[]const u8 = null,
                command: ?[]const u8 = null,
                title: ?[]const u8 = null,
            };
            const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
                .host = host,
                .count = state.intArg("count"),
                .direction = state.stringArg("direction"),
                .cwd = state.stringArg("cwd"),
                .command = state.stringArg("command"),
                .title = state.stringArg("title"),
            }, .{ .emit_null_optional_fields = false });
            defer state.env.allocator.free(params);
            return state.appCall("machine.open", params);
        }
        var client = try state.daemon();
        defer client.deinit();
        var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        var window_id: []const u8 = undefined;
        if (state.stringArg("window_id")) |given| {
            window_id = try a.dupe(u8, given);
        } else if (try locateWindow(state, &client, a, null, null, state.stringArg("pane"))) |location| {
            window_id = location.window_id;
        } else if (try locateWindow(state, &client, a, null, null, null)) |location| {
            window_id = location.window_id;
        } else {
            return state.fail("not_found", "no window to add a tab to");
        }
        const count = state.intArg("count") orelse 1;
        if (count == 0 or count > 64) return state.fail("invalid_params", "count must be from 1 through 64");
        const direction = state.stringArg("direction");
        if (direction) |value| {
            if (agents.Direction.fromText(value) == null) {
                return state.fail("invalid_params", "direction must be left, right, up or down");
            }
        }
        const cwd = state.stringArg("cwd");
        const NewPane = struct { cwd: ?[]const u8 = null };
        const Params = struct {
            window_id: []const u8,
            index: ?u32 = null,
            title: ?[]const u8 = null,
            new_pane: ?NewPane = null,
        };
        const params = try std.json.Stringify.valueAlloc(a, Params{
            .window_id = window_id,
            .index = state.intArg("index"),
            .title = state.stringArg("title"),
            .new_pane = if (cwd != null) .{ .cwd = cwd } else null,
        }, .{ .emit_null_optional_fields = false });
        const json = try state.daemonCall(&client, .@"tab.create", params);
        defer state.env.allocator.free(json);
        const parsed = parseJson(state.env.allocator, json) catch
            return state.fail("error", "the daemon returned an invalid tab result");
        defer parsed.deinit();
        const object = objectField(parsed.value) orelse
            return state.fail("error", "the daemon returned an invalid tab result");
        const tab_id = try a.dupe(u8, stringField(object, "tab_id") orelse
            return state.fail("error", "the daemon returned an invalid tab result"));
        const first_pane = try a.dupe(u8, stringField(object, "pane_id") orelse
            return state.fail("error", "the daemon returned an invalid tab result"));
        var revision: u64 = if (object.get("revision")) |value| numberAsU64(value) orelse 0 else 0;
        var created: std.ArrayList([]const u8) = .empty;
        try created.append(a, first_pane);
        if (count > 1) {
            try splitPanesTiled(state, &client, a, first_pane, count - 1, direction, cwd, &created, &revision);
        }
        if (state.stringArg("command")) |command| {
            for (created.items) |pane| try sendCommandTo(state, &client, pane, command);
        }
        state.syncApp(created.items, tab_id, window_id);
        const Out = struct {
            tab_id: []const u8,
            pane_id: []const u8,
            pane_ids: []const []const u8,
            window_id: []const u8,
            revision: u64,
        };
        return std.json.Stringify.valueAlloc(state.env.allocator, Out{
            .tab_id = tab_id,
            .pane_id = first_pane,
            .pane_ids = created.items,
            .window_id = window_id,
            .revision = revision,
        }, .{});
    }
    if (std.mem.eql(u8, op, "close")) {
        if (state.env.app != null) {
            var map: std.json.ObjectMap = .empty;
            defer map.deinit(state.env.allocator);
            if (state.stringArg("tab_id")) |tab_id| {
                try map.put(state.env.allocator, "tab_id", .{ .string = tab_id });
            } else if (state.stringArg("pane")) |pane| {
                var client = try state.daemon();
                defer client.deinit();
                const resolved = try state.resolvePane(&client, pane);
                defer state.env.allocator.free(resolved);
                try map.put(state.env.allocator, "pane", .{ .string = resolved });
            } else {
                return state.fail("invalid_params", "davinci_tab close needs tab_id or pane");
            }
            const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
            defer state.env.allocator.free(params);
            return state.appCall("tab.close", params);
        }
        var client = try state.daemon();
        defer client.deinit();
        var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const pane_resolved: ?[]const u8 = if (state.stringArg("pane")) |pane| blk: {
            const resolved = try state.resolvePane(&client, pane);
            defer state.env.allocator.free(resolved);
            break :blk try a.dupe(u8, resolved);
        } else null;
        const location = (try locateWindow(
            state,
            &client,
            a,
            null,
            state.stringArg("tab_id"),
            pane_resolved,
        )) orelse return state.fail("not_found", "no such tab");
        const revision = try currentRevision(state, &client);
        const params = try std.fmt.allocPrint(state.env.allocator, "{{\"tab_id\":\"{s}\",\"expected_revision\":{d}}}", .{ location.tab_id, revision });
        defer state.env.allocator.free(params);
        const json = try state.daemonCall(&client, .@"tab.close", params);
        state.syncApp(&.{}, null, null);
        return json;
    }
    if (std.mem.eql(u8, op, "rename") or std.mem.eql(u8, op, "select")) {
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        if (state.stringArg("tab_id")) |tab_id| {
            try map.put(state.env.allocator, "tab_id", .{ .string = tab_id });
        } else if (state.stringArg("pane")) |pane| {
            var client = try state.daemon();
            defer client.deinit();
            const resolved = try state.resolvePane(&client, pane);
            defer state.env.allocator.free(resolved);
            try map.put(state.env.allocator, "pane", .{ .string = resolved });
        } else {
            return state.fail("invalid_params", "davinci_tab needs tab_id or pane");
        }
        if (std.mem.eql(u8, op, "rename")) {
            const name = state.stringArg("name") orelse state.stringArg("title") orelse
                return state.fail("invalid_params", "davinci_tab rename needs a name");
            try map.put(state.env.allocator, "name", .{ .string = name });
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        return state.appCall(if (std.mem.eql(u8, op, "rename")) "session.rename" else "session.select", params);
    }
    if (std.mem.eql(u8, op, "move")) {
        var client = try state.daemon();
        defer client.deinit();
        var arena_state = std.heap.ArenaAllocator.init(state.env.allocator);
        defer arena_state.deinit();
        const a = arena_state.allocator();
        const tab_id = state.stringArg("tab_id") orelse return state.fail("invalid_params", "davinci_tab move needs tab_id");
        const index = state.intArg("index") orelse return state.fail("invalid_params", "davinci_tab move needs index");
        const location = (try locateWindow(state, &client, a, null, tab_id, null)) orelse
            return state.fail("not_found", "no such tab");
        const target_window = state.stringArg("window_id") orelse location.window_id;
        const revision = try currentRevision(state, &client);
        const params = try std.fmt.allocPrint(state.env.allocator, "{{\"tab_id\":\"{s}\",\"window_id\":\"{s}\",\"index\":{d},\"expected_revision\":{d}}}", .{ tab_id, target_window, index, revision });
        defer state.env.allocator.free(params);
        const json = try state.daemonCall(&client, .@"tab.move", params);
        state.syncApp(&.{}, null, null);
        return json;
    }
    return state.fail("invalid_params", "op must be new, close, rename, select, move or list");
}

fn toolWindow(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_window needs op");
    if (std.mem.eql(u8, op, "list")) return state.appCall("app.state", "{}");
    if (std.mem.eql(u8, op, "new")) {
        const Params = struct { title: ?[]const u8 = null };
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, Params{
            .title = state.stringArg("title"),
        }, .{ .emit_null_optional_fields = false });
        defer state.env.allocator.free(params);
        return state.appCall("window.new", params);
    }
    if (std.mem.eql(u8, op, "close") or std.mem.eql(u8, op, "select") or std.mem.eql(u8, op, "rename")) {
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(state.env.allocator);
        if (state.stringArg("window_id")) |window_id| {
            try map.put(state.env.allocator, "window_id", .{ .string = window_id });
        }
        if (std.mem.eql(u8, op, "rename")) {
            const title = state.stringArg("title") orelse state.stringArg("name") orelse
                return state.fail("invalid_params", "davinci_window rename needs a title");
            try map.put(state.env.allocator, "title", .{ .string = title });
        }
        const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
        defer state.env.allocator.free(params);
        const method = if (std.mem.eql(u8, op, "close"))
            "window.close"
        else if (std.mem.eql(u8, op, "select"))
            "window.select"
        else
            "window.rename";
        return state.appCall(method, params);
    }
    return state.fail("invalid_params", "op must be new, close, rename, select or list");
}

fn toolMachine(state: *Call) ![]u8 {
    const op = state.stringArg("op") orelse return state.fail("invalid_params", "davinci_machine needs op");
    if (std.mem.eql(u8, op, "list")) return state.appCall("machine.list", "{}");
    var map: std.json.ObjectMap = .empty;
    defer map.deinit(state.env.allocator);
    if (std.mem.eql(u8, op, "add")) {
        inline for (.{ "host", "address", "user", "port", "identity" }) |field| {
            if (state.stringArg(field)) |value| {
                try map.put(state.env.allocator, field, .{ .string = value });
            }
        }
        if (map.count() == 0) return state.fail("invalid_params", "machine add needs a host or address");
    } else if (std.mem.eql(u8, op, "remove")) {
        const host = state.stringArg("host") orelse return state.fail("invalid_params", "machine remove needs a host");
        try map.put(state.env.allocator, "host", .{ .string = host });
    } else if (std.mem.eql(u8, op, "connect") or std.mem.eql(u8, op, "disconnect")) {
        if (state.stringArg("host")) |host| {
            try map.put(state.env.allocator, "host", .{ .string = host });
        } else if (state.stringArg("machine_id")) |id| {
            try map.put(state.env.allocator, "machine_id", .{ .string = id });
        } else {
            return state.fail("invalid_params", "machine needs a host or machine_id");
        }
    } else if (std.mem.eql(u8, op, "open")) {
        if (state.stringArg("host")) |host| {
            try map.put(state.env.allocator, "host", .{ .string = host });
        } else if (state.stringArg("machine_id")) |id| {
            try map.put(state.env.allocator, "machine_id", .{ .string = id });
        } else {
            return state.fail("invalid_params", "machine open needs a host or machine_id");
        }
        inline for (.{ "kind", "direction", "cwd", "command", "title", "pane" }) |field| {
            if (state.stringArg(field)) |value| {
                try map.put(state.env.allocator, field, .{ .string = value });
            }
        }
        if (state.intArg("count")) |count| {
            try map.put(state.env.allocator, "count", .{ .integer = count });
        }
    } else {
        return state.fail("invalid_params", "op must be list, add, remove, connect, disconnect or open");
    }
    const params = try std.json.Stringify.valueAlloc(state.env.allocator, std.json.Value{ .object = map }, .{});
    defer state.env.allocator.free(params);
    const method = if (std.mem.eql(u8, op, "add"))
        "machine.add"
    else if (std.mem.eql(u8, op, "remove"))
        "machine.remove"
    else if (std.mem.eql(u8, op, "connect"))
        "machine.connect"
    else if (std.mem.eql(u8, op, "disconnect"))
        "machine.disconnect"
    else
        "machine.open";
    return state.appCall(method, params);
}

fn nowMs() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) return 0;
    return @as(u64, @intCast(time.sec)) * 1000 + @as(u64, @intCast(time.nsec)) / std.time.ns_per_ms;
}

fn sleepMs(ms: u64) void {
    var fds = [_]std.c.pollfd{};
    _ = std.c.poll(&fds, 0, @intCast(ms));
}

// --- Tool schemas ---------------------------------------------------------

const Props = struct {
    a: std.mem.Allocator,
    map: std.json.ObjectMap = .empty,
    required: std.json.Array,

    fn init(a: std.mem.Allocator) Props {
        return .{ .a = a, .required = std.json.Array.init(a) };
    }

    fn add(self: *Props, name: []const u8, value: std.json.Value, required: bool) !void {
        try self.map.put(self.a, try self.a.dupe(u8, name), value);
        if (required) try self.required.append(.{ .string = try self.a.dupe(u8, name) });
    }

    fn finish(self: *Props) !std.json.Value {
        var object: std.json.ObjectMap = .empty;
        try object.put(self.a, "type", .{ .string = "object" });
        try object.put(self.a, "properties", .{ .object = self.map });
        if (self.required.items.len != 0) {
            try object.put(self.a, "required", .{ .array = self.required });
        }
        return .{ .object = object };
    }
};

fn typeValue(a: std.mem.Allocator, kind: []const u8, description: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(a, "type", .{ .string = kind });
    if (description.len != 0) try object.put(a, "description", .{ .string = try a.dupe(u8, description) });
    return .{ .object = object };
}

fn enumValue(a: std.mem.Allocator, description: []const u8, values: []const []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(a, "type", .{ .string = "string" });
    if (description.len != 0) try object.put(a, "description", .{ .string = try a.dupe(u8, description) });
    var array: std.json.Array = .init(a);
    for (values) |value| try array.append(.{ .string = try a.dupe(u8, value) });
    try object.put(a, "enum", .{ .array = array });
    return .{ .object = object };
}

fn stringArrayValue(a: std.mem.Allocator, description: []const u8) !std.json.Value {
    var value = try typeValue(a, "array", description);
    try value.object.put(a, "items", try typeValue(a, "string", ""));
    return value;
}

fn enumFromZig(comptime T: type) [@typeInfo(T).@"enum".field_names.len][]const u8 {
    const names = @typeInfo(T).@"enum".field_names;
    var list: [names.len][]const u8 = undefined;
    for (names, 0..) |name, index| list[index] = name;
    return list;
}

const direction_values = enumFromZig(agents.Direction);
const source_values = [_][]const u8{ "screen", "history" };
const wait_kind_values = [_][]const u8{ "prompt", "text", "exit", "quiet" };
const settings_op_values = [_][]const u8{ "schema", "get", "set", "undo" };
const pane_op_values = [_][]const u8{
    "new", "split", "close", "focus", "resize", "swap", "move", "zoom", "equalize", "rename", "undo", "drop", "download",
};
const tab_op_values = [_][]const u8{ "new", "close", "rename", "select", "move", "list" };
const window_op_values = [_][]const u8{ "new", "close", "rename", "select", "list" };
const machine_op_values = [_][]const u8{ "list", "add", "remove", "connect", "disconnect", "open" };
const machine_kind_values = [_][]const u8{ "window", "tab", "pane" };
const worktree_op_values = [_][]const u8{ "add", "list", "remove", "diff", "comment" };

fn anyValue(a: std.mem.Allocator, description: []const u8) !std.json.Value {
    var object: std.json.ObjectMap = .empty;
    if (description.len != 0) try object.put(a, "description", .{ .string = try a.dupe(u8, description) });
    return .{ .object = object };
}

fn worktreeObjectValue(a: std.mem.Allocator, description: []const u8) !std.json.Value {
    var props = Props.init(a);
    try props.add("branch", try typeValue(a, "string", "Branch to create"), true);
    try props.add("base", try typeValue(a, "string", "Revision to start from"), false);
    var object: std.json.ObjectMap = .empty;
    try object.put(a, "type", .{ .string = "object" });
    try object.put(a, "description", .{ .string = try a.dupe(u8, description) });
    try object.put(a, "properties", .{ .object = props.map });
    try object.put(a, "required", .{ .array = props.required });
    return .{ .object = object };
}

/// Writes the MCP `tools/list` result object to `writer`.
pub fn writeToolsList(allocator: std.mem.Allocator, writer: *std.Io.Writer, catalog: Catalog) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var tools: std.json.Array = .init(a);

    const Entry = struct { name: []const u8, description: []const u8, schema: std.json.Value };
    var list: std.ArrayList(Entry) = .empty;

    {
        var props = Props.init(a);
        try list.append(a, .{
            .name = "davinci_state",
            .description = "daVinci: windows, tabs, sessions, panes, programs, focus, UI state and machines",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("group", try typeValue(a, "string", "Filter by action group"), false);
        try props.add("query", try typeValue(a, "string", "Filter by text"), false);
        try list.append(a, .{
            .name = "davinci_actions",
            .description = "daVinci: list every menu action with its parameters schema and whether it can run now",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        if (catalog.action_ids.len != 0) {
            try props.add("action", try enumValue(a, "Action ID", catalog.action_ids), true);
        } else {
            try props.add("action", try typeValue(a, "string", "Action ID"), true);
        }
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), false);
        try props.add("params", try anyValue(a, "Action parameters object matching the action's schema"), false);
        try list.append(a, .{
            .name = "davinci_do",
            .description = "daVinci: run any menu action (pane, split, tab, window, session, setting, find, zoom, font)",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &settings_op_values), true);
        if (catalog.config_keys.len != 0) {
            try props.add("key", try enumValue(a, "Setting key", catalog.config_keys), false);
        } else {
            try props.add("key", try typeValue(a, "string", "Setting key"), false);
        }
        try props.add("value", try anyValue(a, "Value to set"), false);
        try list.append(a, .{
            .name = "davinci_settings",
            .description = "daVinci: get, set or undo any setting; person-only settings are refused",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &pane_op_values), true);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix (default: your own pane; drop and download need the full ID)"), false);
        try props.add("direction", try enumValue(a, "Split direction", &direction_values), false);
        try props.add("ratio", try typeValue(a, "number", "Split ratio from 0.05 through 0.95"), false);
        try props.add("amount", try typeValue(a, "number", "Resize step, default 0.05"), false);
        try props.add("count", try typeValue(a, "integer", "Create many panes in one call, tiled"), false);
        try props.add("cwd", try typeValue(a, "string", "Working directory for the new pane"), false);
        try props.add("command", try typeValue(a, "string", "Command to run in the new pane"), false);
        try props.add("title", try typeValue(a, "string", "Title for a window or session"), false);
        try props.add("name", try typeValue(a, "string", "Session name when renaming"), false);
        try props.add("other", try typeValue(a, "string", "Second pane for swap"), false);
        try props.add("beside", try typeValue(a, "string", "Target pane for move"), false);
        try props.add("zoomed", try typeValue(a, "boolean", "Zoom on or off"), false);
        try props.add("host", try typeValue(a, "string", "SSH host of a machine, for new or split"), false);
        try props.add("machine", try typeValue(a, "string", "SSH host or machine, same as host"), false);
        try props.add("files", try stringArrayValue(a, "Absolute paths of local files to drop, at most 10"), false);
        try props.add("paths", try stringArrayValue(a, "Absolute paths on the pane's machine to download, at most 10"), false);
        try props.add("folder", try typeValue(a, "string", "Absolute path of the local folder to download into"), false);
        try props.add("directory", try typeValue(a, "string", "Absolute path on the remote machine to upload into, for drop"), false);
        try props.add("overwrite", try typeValue(a, "boolean", "Replace files that already exist, for drop or download"), false);
        try list.append(a, .{
            .name = "davinci_pane",
            .description = "daVinci: create, split, close, focus, resize, swap, move, zoom, equalize or rename panes; drop local files on a pane (upload to a remote machine) or download files from its machine",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try props.add("text", try typeValue(a, "string", "Literal text to send"), false);
        try props.add("key", try typeValue(a, "string", "Key spelling such as Enter or C-c"), false);
        try props.add("submit", try typeValue(a, "boolean", "Send Enter after the text"), false);
        try list.append(a, .{
            .name = "davinci_send",
            .description = "daVinci: type text or a key into a pane; submit adds Enter",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try props.add("source", try enumValue(a, "Text source", &source_values), false);
        try props.add("limit", try typeValue(a, "integer", "Maximum bytes"), false);
        try list.append(a, .{
            .name = "davinci_read",
            .description = "daVinci: read terminal text from a pane's screen or history",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try props.add("kind", try enumValue(a, "Condition to wait for", &wait_kind_values), true);
        try props.add("text", try typeValue(a, "string", "Text to wait for"), false);
        try props.add("timeout_ms", try typeValue(a, "integer", "Timeout in milliseconds"), false);
        try list.append(a, .{
            .name = "davinci_wait",
            .description = "daVinci: wait for a pane prompt, text, exit or quiet output",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("url", try typeValue(a, "string", "URL to open"), true);
        try props.add("pane", try typeValue(a, "string", "Pane to open beside"), false);
        try props.add("direction", try enumValue(a, "Split direction", &direction_values), false);
        try list.append(a, .{
            .name = "davinci_open",
            .description = "daVinci: open a browser pane on a URL",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &tab_op_values), true);
        try props.add("tab_id", try typeValue(a, "string", "Target tab or session ID"), false);
        try props.add("pane", try typeValue(a, "string", "Pane whose tab or session to use"), false);
        try props.add("window_id", try typeValue(a, "string", "Target window ID"), false);
        try props.add("index", try typeValue(a, "integer", "Tab position for new or move"), false);
        try props.add("title", try typeValue(a, "string", "Tab title for new"), false);
        try props.add("name", try typeValue(a, "string", "One lowercase word new session name"), false);
        try props.add("cwd", try typeValue(a, "string", "Working directory for the new tab"), false);
        try props.add("command", try typeValue(a, "string", "Command to run in the new tab"), false);
        try props.add("count", try typeValue(a, "integer", "Create several panes in the new tab"), false);
        try props.add("direction", try enumValue(a, "Split direction", &direction_values), false);
        try props.add("host", try typeValue(a, "string", "SSH host of a machine"), false);
        try props.add("machine", try typeValue(a, "string", "SSH host or machine, same as host"), false);
        try list.append(a, .{
            .name = "davinci_tab",
            .description = "daVinci: tabs and sessions - new, close, rename, select, move or list sessions",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &window_op_values), true);
        try props.add("window_id", try typeValue(a, "string", "Target window ID"), false);
        try props.add("title", try typeValue(a, "string", "Window or session title"), false);
        try props.add("name", try typeValue(a, "string", "Window or session title"), false);
        try list.append(a, .{
            .name = "davinci_window",
            .description = "daVinci: windows - new, close, rename, select or list windows",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &machine_op_values), true);
        try props.add("host", try typeValue(a, "string", "SSH host such as user@host"), false);
        try props.add("machine_id", try typeValue(a, "string", "Machine ID"), false);
        try props.add("address", try typeValue(a, "string", "Host name or address when adding"), false);
        try props.add("user", try typeValue(a, "string", "SSH user when adding"), false);
        try props.add("port", try typeValue(a, "string", "SSH port when adding"), false);
        try props.add("identity", try typeValue(a, "string", "Path to a private key when adding"), false);
        try props.add("kind", try enumValue(a, "What to open on the machine", &machine_kind_values), false);
        try props.add("count", try typeValue(a, "integer", "How many panes to create"), false);
        try props.add("direction", try enumValue(a, "Split direction", &direction_values), false);
        try props.add("cwd", try typeValue(a, "string", "Working directory"), false);
        try props.add("command", try typeValue(a, "string", "Command to run"), false);
        try props.add("title", try typeValue(a, "string", "Tab title"), false);
        try props.add("pane", try typeValue(a, "string", "Pane on the machine to split"), false);
        try list.append(a, .{
            .name = "davinci_machine",
            .description = "daVinci: machines and SSH - list, add or remove an SSH host, connect, disconnect or open a pane or window",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        if (catalog.agent_names.len != 0) {
            try props.add("agent", try enumValue(a, "Agent to start", catalog.agent_names), true);
        } else {
            try props.add("agent", try typeValue(a, "string", "Agent to start"), true);
        }
        try props.add("task", try typeValue(a, "string", "Task text substituted for {task}"), false);
        try props.add("direction", try enumValue(a, "Split direction", &direction_values), false);
        try props.add("of", try typeValue(a, "string", "Pane to split beside"), false);
        try props.add("worktree", try worktreeObjectValue(a, "Create a worktree first"), false);
        try props.add("title", try typeValue(a, "string", "Window or tab title"), false);
        try list.append(a, .{
            .name = "davinci_agent_spawn",
            .description = "daVinci: start an agent in a new pane, optionally in a new git worktree",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try props.add("text", try typeValue(a, "string", "Message text"), true);
        try props.add("wait", try typeValue(a, "boolean", "Wait for a quiet reply"), false);
        try props.add("timeout_ms", try typeValue(a, "integer", "Timeout in milliseconds"), false);
        try list.append(a, .{
            .name = "davinci_agent_message",
            .description = "daVinci: type a message to another agent in a pane and optionally return its reply",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try list.append(a, .{
            .name = "davinci_agents",
            .description = "daVinci: the agents running in panes",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("op", try enumValue(a, "Operation", &worktree_op_values), true);
        try props.add("branch", try typeValue(a, "string", "Branch name"), false);
        try props.add("base", try typeValue(a, "string", "Revision to start from or diff against"), false);
        try props.add("path", try typeValue(a, "string", "Worktree path"), false);
        try props.add("repo", try typeValue(a, "string", "Repository path override"), false);
        try props.add("force", try typeValue(a, "boolean", "Remove even when dirty"), false);
        try props.add("file", try typeValue(a, "string", "Relative file path for diff filter or comment"), false);
        try props.add("line", try typeValue(a, "integer", "1-based line number for comment"), false);
        try props.add("removed", try typeValue(a, "boolean", "True when commenting on a removed line"), false);
        try props.add("pane", try typeValue(a, "string", "Target agent pane ID or prefix"), false);
        try props.add("comment", try typeValue(a, "string", "Review comment text"), false);
        try props.add("wait", try typeValue(a, "boolean", "Wait for pane output to settle after commenting"), false);
        try props.add("timeout_ms", try typeValue(a, "integer", "Wait timeout in milliseconds"), false);
        try list.append(a, .{
            .name = "davinci_worktree",
            .description = "daVinci: git worktrees - add, list, remove, diff changes or comment on a line",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try props.add("query", try typeValue(a, "string", "Text to find"), true);
        try list.append(a, .{
            .name = "davinci_find",
            .description = "daVinci: find text in a pane and return match count",
            .schema = try props.finish(),
        });
    }
    {
        var props = Props.init(a);
        try props.add("pane", try typeValue(a, "string", "Target pane ID or prefix"), true);
        try list.append(a, .{
            .name = "davinci_image",
            .description = "daVinci: render a pane as a PNG image",
            .schema = try props.finish(),
        });
    }

    for (list.items) |tool| {
        var object: std.json.ObjectMap = .empty;
        try object.put(a, "name", .{ .string = try a.dupe(u8, tool.name) });
        try object.put(a, "description", .{ .string = try a.dupe(u8, tool.description) });
        try object.put(a, "inputSchema", tool.schema);
        try tools.append(.{ .object = object });
    }

    var root: std.json.ObjectMap = .empty;
    try root.put(a, "tools", .{ .array = tools });
    try std.json.Stringify.value(std.json.Value{ .object = root }, .{}, writer);
}

pub const Tool = struct {
    name: []const u8,
    description: []const u8,
    input_schema: []const u8,
};

/// Skeleton API: returns the tool table with generated schemas (no app).
pub fn definitions(allocator: std.mem.Allocator) ![]Tool {
    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    try writeToolsList(allocator, &out.writer, .{});
    const parsed = try parseJson(allocator, out.written());
    defer parsed.deinit();
    const root = objectField(parsed.value) orelse return error.Protocol;
    const tools_value = root.get("tools") orelse return error.Protocol;
    if (tools_value != .array) return error.Protocol;
    const tools = try allocator.alloc(Tool, tools_value.array.items.len);
    errdefer allocator.free(tools);
    var count: usize = 0;
    errdefer {
        for (tools[0..count]) |tool| {
            allocator.free(tool.name);
            allocator.free(tool.description);
            allocator.free(tool.input_schema);
        }
    }
    for (tools_value.array.items) |item| {
        const object = objectField(item) orelse continue;
        const name = stringField(object, "name") orelse continue;
        const description = stringField(object, "description") orelse "";
        const schema = object.get("inputSchema") orelse continue;
        const schema_json = try std.json.Stringify.valueAlloc(allocator, schema, .{});
        errdefer allocator.free(schema_json);
        tools[count] = .{
            .name = try allocator.dupe(u8, name),
            .description = try allocator.dupe(u8, description),
            .input_schema = schema_json,
        };
        count += 1;
    }
    return tools[0..count];
}

const testing = std.testing;

test "tools list has the documented tools and enum schemas" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const actions = [_][]const u8{ "split-right", "increase-font-size" };
    const keys = [_][]const u8{ "appearance", "pane.spacing" };
    const names = [_][]const u8{ "claude", "codex" };
    try writeToolsList(testing.allocator, &out.writer, .{
        .action_ids = &actions,
        .config_keys = &keys,
        .agent_names = &names,
    });
    const parsed = try parseJson(testing.allocator, out.written());
    defer parsed.deinit();
    const root = objectField(parsed.value).?;
    const tools = root.get("tools").?.array.items;
    try testing.expectEqual(@as(usize, 18), tools.len);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"davinci_settings\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"davinci_pane\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"davinci_tab\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"davinci_window\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"davinci_machine\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"count\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"ratio\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"host\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"swap\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"split-right\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"pane.spacing\"") != null);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"claude\"") != null);
}

test "call without an app reports a readable error result" {
    const result = call(.{
        .allocator = testing.allocator,
        .io = testing.io,
    }, "davinci_actions", "{}");
    defer testing.allocator.free(result.json);
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.json, "app_not_running") != null);
}

test "call rejects unknown tools and bad arguments" {
    const unknown = call(.{ .allocator = testing.allocator, .io = testing.io }, "nope", "{}");
    defer testing.allocator.free(unknown.json);
    try testing.expect(unknown.is_error);
    try testing.expect(std.mem.indexOf(u8, unknown.json, "unknown_tool") != null);

    const bad = call(.{ .allocator = testing.allocator, .io = testing.io }, "davinci_state", "[]");
    defer testing.allocator.free(bad.json);
    try testing.expect(bad.is_error);
}

test "tab, window and machine tools route to the app endpoint" {
    const pane_id = "11111111111111111111111111111111";
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "machine.list", .reply = .{ .result = "{\"machines\":[],\"saved\":[]}" } },
        .{ .method = "machine.add", .reply = .{ .result = "{\"saved\":true,\"host\":\"a@b\"}" } },
        .{ .method = "machine.remove", .reply = .{ .result = "{\"removed\":true,\"host\":\"a@b\"}" } },
        .{ .method = "machine.connect", .reply = .{ .result = "{\"machine_id\":\"m\",\"connecting\":true}" } },
        .{ .method = "machine.disconnect", .reply = .{ .result = "{\"disconnected\":true}" } },
        .{ .method = "machine.open", .reply = .{ .result = "{\"pane_id\":\"" ++ pane_id ++ "\",\"pane_ids\":[\"" ++ pane_id ++ "\"],\"window_id\":\"w\",\"tab_id\":\"t\"}" } },
        .{ .method = "window.new", .reply = .{ .result = "{\"window_id\":\"w\",\"tab_id\":\"t\",\"pane_id\":\"" ++ pane_id ++ "\"}" } },
        .{ .method = "window.select", .reply = .{ .result = "{\"window_id\":\"w\"}" } },
        .{ .method = "window.close", .reply = .{ .result = "{\"closed\":true}" } },
        .{ .method = "window.rename", .reply = .{ .result = "{\"title\":\"work\"}" } },
        .{ .method = "session.select", .reply = .{ .result = "{\"tab_id\":\"t\"}" } },
        .{ .method = "session.rename", .reply = .{ .result = "{\"tab_id\":\"t\",\"name\":\"work\"}" } },
        .{ .method = "tab.close", .reply = .{ .result = "{\"closed\":true}" } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .mcp, null, null);
    defer conn.deinit();
    const env: Env = .{ .allocator = testing.allocator, .io = testing.io, .app = &conn };

    const calls = [_]struct { tool: []const u8, arguments: []const u8 }{
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"list\"}" },
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"add\",\"host\":\"a@b\"}" },
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"remove\",\"host\":\"a@b\"}" },
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"connect\",\"host\":\"a@b\"}" },
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"disconnect\",\"host\":\"a@b\"}" },
        .{ .tool = "davinci_machine", .arguments = "{\"op\":\"open\",\"host\":\"a@b\",\"kind\":\"pane\",\"count\":2}" },
        .{ .tool = "davinci_window", .arguments = "{\"op\":\"new\"}" },
        .{ .tool = "davinci_window", .arguments = "{\"op\":\"select\",\"window_id\":\"w\"}" },
        .{ .tool = "davinci_window", .arguments = "{\"op\":\"close\",\"window_id\":\"w\"}" },
        .{ .tool = "davinci_window", .arguments = "{\"op\":\"rename\",\"title\":\"work\"}" },
        .{ .tool = "davinci_tab", .arguments = "{\"op\":\"select\",\"tab_id\":\"t\"}" },
        .{ .tool = "davinci_tab", .arguments = "{\"op\":\"rename\",\"tab_id\":\"t\",\"name\":\"work\"}" },
        .{ .tool = "davinci_tab", .arguments = "{\"op\":\"close\",\"tab_id\":\"t\"}" },
    };
    for (calls) |entry| {
        const result = call(env, entry.tool, entry.arguments);
        defer testing.allocator.free(result.json);
        try testing.expect(!result.is_error);
    }
    try testing.expectEqual(steps.len, fake.calls.items.len);
    try testing.expectEqualStrings("machine.add", fake.calls.items[1]);
    try testing.expect(std.mem.indexOf(u8, fake.params.items[1], "\"a@b\"") != null);
    try testing.expectEqualStrings("machine.open", fake.calls.items[5]);
    try testing.expect(std.mem.indexOf(u8, fake.params.items[5], "\"count\":2") != null);
    try testing.expectEqualStrings("session.rename", fake.calls.items[11]);
}

test "pane drop and download reach the app endpoint" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "pane.drop", .reply = .{ .result = "{\"dropped\":2}" } },
        .{ .method = "pane.drop", .reply = .{ .result = "{\"dropped\":1}" } },
        .{ .method = "pane.download", .reply = .{ .result = "{\"downloaded\":1}" } },
        .{ .method = "pane.download", .reply = .{ .result = "{\"downloaded\":2}" } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .mcp, null, null);
    defer conn.deinit();
    const env: Env = .{ .allocator = testing.allocator, .io = testing.io, .app = &conn };

    // The whole params object is compared, so an optional field that wasn't given can't slip in.
    const calls = [_]struct { op: []const u8, fields: []const u8 }{
        .{ .op = "drop", .fields = "\"pane\":\"m:1\",\"files\":[\"/a\",\"/b c\"],\"directory\":\"/srv\",\"overwrite\":true}" },
        .{ .op = "drop", .fields = "\"pane\":\"m:1\",\"files\":[\"/a\"]}" },
        .{ .op = "download", .fields = "\"pane\":\"m:1\",\"paths\":[\"/a\"],\"folder\":\"/tmp\"}" },
        .{ .op = "download", .fields = "\"pane\":\"m:1\",\"paths\":[\"/a\",\"/b\"],\"folder\":\"/tmp\",\"overwrite\":false}" },
    };
    for (calls, steps, 0..) |entry, step, index| {
        const arguments = try std.fmt.allocPrint(testing.allocator, "{{\"op\":\"{s}\",{s}", .{ entry.op, entry.fields });
        defer testing.allocator.free(arguments);
        const result = call(env, "davinci_pane", arguments);
        defer testing.allocator.free(result.json);
        try testing.expect(!result.is_error);
        try testing.expectEqualStrings(step.reply.result, result.json);
        try testing.expectEqualStrings(step.method, fake.calls.items[index]);
        try testing.expectEqualStrings(entry.fields, fake.params.items[index][1..]);
        try testing.expectEqual(transfer_timeout_ms, fake.read_timeout_ms);
        try testing.expectEqual(app_endpoint.default_timeout_ms, conn.timeout_ms);
    }
    try testing.expectEqual(steps.len, fake.calls.items.len);
}

test "pane drop and download need a pane, and pass the app's refusal on" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "pane.drop", .reply = .{ .failure = .{ .code = "exists", .message = "already there: a" } } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .mcp, null, null);
    defer conn.deinit();
    const env: Env = .{ .allocator = testing.allocator, .io = testing.io, .app = &conn };

    for ([_][]const u8{ "drop", "download" }) |op| {
        const arguments = try std.fmt.allocPrint(testing.allocator, "{{\"op\":\"{s}\",\"files\":[\"/a\"]}}", .{op});
        defer testing.allocator.free(arguments);
        const result = call(env, "davinci_pane", arguments);
        defer testing.allocator.free(result.json);
        try testing.expect(result.is_error);
        try testing.expect(std.mem.indexOf(u8, result.json, "need a pane") != null);
    }
    try testing.expectEqual(@as(usize, 0), fake.calls.items.len);

    const refused = call(env, "davinci_pane", "{\"op\":\"drop\",\"pane\":\"p\",\"files\":[\"/a\"]}");
    defer testing.allocator.free(refused.json);
    try testing.expect(refused.is_error);
    try testing.expect(std.mem.indexOf(u8, refused.json, "already there: a") != null);
    try testing.expectEqual(app_endpoint.default_timeout_ms, conn.timeout_ms);
}

test "mcp denied person_only has a clear message" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "config.set", .reply = .{ .failure = .{ .code = "denied", .message = "person_only" } } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .mcp, null, null);
    defer conn.deinit();
    const result = call(.{
        .allocator = testing.allocator,
        .io = testing.io,
        .app = &conn,
    }, "davinci_settings", "{\"op\":\"set\",\"key\":\"agent.endpoint\",\"value\":false}");
    defer testing.allocator.free(result.json);
    try testing.expect(result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"code\":\"denied\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "person_only: only the person") != null);
}

test "davinci_agent_message marks a reply cut short by its timeout" {
    const FakeDaemon = @import("test-server.zig");
    const pane = "22222222222222222222222222222222";
    const windows = "{\"revision\":1,\"windows\":[{\"window_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"panes\":[{\"pane_id\":\"" ++ pane ++ "\",\"kind\":\"terminal\"}]}]}]}";
    const steps = [_]FakeDaemon.Step{
        .{ .method = .@"window.list", .reply = .{ .result = windows } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"\",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"$\",\"truncated\":false}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"$\\nstep 1\",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"\",\"truncated\":false}" } },
    };
    var script: FakeDaemon.Script = .{ .steps = &steps };
    defer script.deinit(testing.allocator);
    var fake = FakeDaemon.Fake.init(testing.allocator, &script);
    defer fake.deinit();

    const result = call(.{
        .allocator = testing.allocator,
        .io = testing.io,
        .connector = fake.connector(),
    }, "davinci_agent_message", "{\"pane\":\"" ++ pane ++ "\",\"text\":\"go\",\"wait\":true,\"timeout_ms\":0}");
    defer testing.allocator.free(result.json);
    try testing.expect(!result.is_error);
    try testing.expectEqualStrings("{\"sent\":true,\"reply\":\"step 1\",\"timed_out\":true}", result.json);
}

test "davinci_worktree schema exposes diff and comment operations" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try writeToolsList(testing.allocator, &out.writer, .{});
    const text = out.written();
    try testing.expect(std.mem.indexOf(u8, text, "\"davinci_worktree\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"diff\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"comment\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"repo\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"file\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"line\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"removed\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"timeout_ms\"") != null);
}

test "davinci_worktree diff returns structured JSON for a temp git repo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const len = try tmp.dir.realPath(testing.io, &buf);
    const root = buf[0..len];
    const repo = try std.fs.path.join(testing.allocator, &.{ root, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(testing.io, repo);
    const init = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "init", "-q", "-b", "main", repo } });
    defer {
        testing.allocator.free(init.stdout);
        testing.allocator.free(init.stderr);
    }
    try testing.expect(init.term.success());

    const tracked = try std.fs.path.join(testing.allocator, &.{ repo, "app.zig" });
    defer testing.allocator.free(tracked);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = tracked, .data = "pub fn main() void {}\n" });
    const add = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "-C", repo, "add", "app.zig" } });
    defer {
        testing.allocator.free(add.stdout);
        testing.allocator.free(add.stderr);
    }
    try testing.expect(add.term.success());
    const commit = try std.process.run(testing.allocator, testing.io, .{ .argv = &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init" } });
    defer {
        testing.allocator.free(commit.stdout);
        testing.allocator.free(commit.stderr);
    }
    try testing.expect(commit.term.success());

    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = tracked, .data = "pub fn main() void { _ = 1; }\n" });
    const extra = try std.fs.path.join(testing.allocator, &.{ repo, "new.txt" });
    defer testing.allocator.free(extra);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = extra, .data = "hello\n" });

    const args_json = try std.json.Stringify.valueAlloc(testing.allocator, .{
        .op = "diff",
        .path = repo,
        .base = "HEAD",
    }, .{});
    defer testing.allocator.free(args_json);
    const result = call(.{ .allocator = testing.allocator, .io = testing.io }, "davinci_worktree", args_json);
    defer testing.allocator.free(result.json);
    try testing.expect(!result.is_error);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"files_total\":2") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"app.zig\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"new.txt\"") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"untracked\"") != null);
}

test "davinci_worktree comment validates args and sends one message plus Enter" {
    const FakeDaemon = @import("test-server.zig");
    const bad_cases = [_][]const u8{
        "{\"op\":\"comment\",\"file\":\"a.zig\",\"line\":1,\"comment\":\"hi\"}",
        "{\"op\":\"comment\",\"pane\":\"11111111\",\"file\":\"../a.zig\",\"line\":1,\"comment\":\"hi\"}",
        "{\"op\":\"comment\",\"pane\":\"11111111\",\"file\":\"a.zig\",\"line\":0,\"comment\":\"hi\"}",
        "{\"op\":\"comment\",\"pane\":\"11111111\",\"file\":\"a.zig\",\"line\":2,\"comment\":\" \\n\\t \"}",
        "{\"op\":\"comment\",\"pane\":\"11111111\",\"line\":2,\"comment\":\"hi\"}",
        "{\"op\":\"comment\",\"pane\":\"11111111\",\"file\":\"a.zig\",\"line\":2}",
    };
    for (bad_cases) |bad| {
        const res = call(.{ .allocator = testing.allocator, .io = testing.io }, "davinci_worktree", bad);
        defer testing.allocator.free(res.json);
        try testing.expect(res.is_error);
        try testing.expect(std.mem.indexOf(u8, res.json, "invalid_params") != null);
    }

    const windows = "{\"revision\":1,\"windows\":[{\"window_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"panes\":[{\"pane_id\":\"11111111111111111111111111111111\",\"kind\":\"terminal\"}]}]}]}";
    const steps = [_]FakeDaemon.Step{
        .{ .method = .@"window.list", .reply = .{ .result = windows } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
    };
    var script: FakeDaemon.Script = .{ .steps = &steps };
    defer script.deinit(testing.allocator);
    var fake = FakeDaemon.Fake.init(testing.allocator, &script);
    defer fake.deinit();

    const result = call(.{
        .allocator = testing.allocator,
        .io = testing.io,
        .connector = fake.connector(),
    }, "davinci_worktree", "{\"op\":\"comment\",\"pane\":\"11111111\",\"file\":\"src/a.zig\",\"line\":9,\"removed\":true,\"comment\":\"keep\\nthis line\"}");
    defer testing.allocator.free(result.json);
    try testing.expect(!result.is_error);
    try testing.expectEqual(@as(usize, steps.len), script.index);
    try testing.expectEqual(protocol.control.Method.@"window.list", script.calls.items[0]);
    try testing.expectEqual(protocol.control.Method.@"pane.send", script.calls.items[1]);
    try testing.expectEqual(protocol.control.Method.@"pane.send", script.calls.items[2]);
    try testing.expect(std.mem.indexOf(u8, result.json, "\"sent\":true") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "Review comment on src/a.zig:9 (removed): keep this line") != null);
    try testing.expect(std.mem.indexOf(u8, result.json, "[from agent") == null);
}

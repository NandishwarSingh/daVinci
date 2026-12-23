//! Agents run agents (P19.6): spawn a program in a new pane, message another
//! agent's pane and read its reply, and list the agents running in panes.
//!
//! Everything here composes existing daemon control methods. The daemon gains
//! no protocol change.

const std = @import("std");
const protocol = @import("protocol");
const connection = @import("connection.zig");
const unix = @import("unix.zig");
const scripting = @import("scripting.zig");
const key_mod = @import("key.zig");
const agent_commands = @import("agent-commands.zig");

pub const Direction = enum {
    left,
    right,
    up,
    down,

    pub fn fromText(text: []const u8) ?Direction {
        return std.meta.stringToEnum(Direction, text);
    }
};

pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_not_found: u8 = 3;
pub const exit_timeout: u8 = 4;

var last_exit_code: u8 = exit_ok;

pub fn lastExitCode() u8 {
    return last_exit_code;
}

var default_io: ?std.Io = null;
var default_connector: ?connection.Connector = null;
var state_dir_override: ?[]const u8 = null;
var last_code_buffer: [64]u8 = undefined;
var last_code_len: usize = 0;
var last_message_buffer: [1024]u8 = undefined;
var last_message_len: usize = 0;

/// Sets the I/O and daemon connector used by the exported API. The CLI and
/// MCP call this once at startup; tests point it at a fake daemon.
pub fn implicitIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

pub fn configure(io_arg: ?std.Io, connector: ?connection.Connector) void {
    if (io_arg) |value| default_io = value;
    default_connector = connector;
}

pub fn configureStateDir(dir: ?[]const u8) void {
    state_dir_override = dir;
}

pub fn io() !std.Io {
    return default_io orelse error.NotConfigured;
}

/// The CLI's real I/O, which can spawn processes such as git; tests set their
/// own through `configure`. Falls back to the single-threaded instance.
pub fn configuredIo() std.Io {
    return default_io orelse implicitIo();
}

pub fn setRuntimeIo(io_arg: std.Io) void {
    default_io = io_arg;
}

pub fn lastErrorCode() []const u8 {
    return last_code_buffer[0..last_code_len];
}

pub fn lastErrorMessage() []const u8 {
    return last_message_buffer[0..last_message_len];
}

pub fn setError(code: []const u8, text: []const u8) void {
    last_code_len = @min(code.len, last_code_buffer.len);
    @memcpy(last_code_buffer[0..last_code_len], code[0..last_code_len]);
    last_message_len = @min(text.len, last_message_buffer.len);
    @memcpy(last_message_buffer[0..last_message_len], text[0..last_message_len]);
}

fn setErrorMessage(text: []const u8) void {
    setError("error", text);
}

pub const Options = struct {
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    connector: ?connection.Connector = null,
    json: bool = false,
};

pub const SpawnOptions = struct {
    name: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    command: ?[]const u8 = null,
    task: ?[]const u8 = null,
    direction: ?[]const u8 = null,
    of: ?[]const u8 = null,
    tab: bool = false,
    window: bool = false,
    cwd: ?[]const u8 = null,
    title: ?[]const u8 = null,
    worktree: ?[]const u8 = null,
    base: ?[]const u8 = null,
};

pub const SpawnResult = struct {
    pane_id: []u8,
    cwd: []u8,
    command: []u8,

    pub fn deinit(self: *SpawnResult, allocator: std.mem.Allocator) void {
        allocator.free(self.pane_id);
        allocator.free(self.cwd);
        allocator.free(self.command);
    }
};

pub const MessageOptions = struct {
    pane: []const u8,
    text: []const u8,
    from_name: ?[]const u8 = null,
    from_pane: ?[]const u8 = null,
    wait: bool = false,
    quiet_ms: u32 = 1500,
    timeout_ms: u32 = 120_000,
};

pub const MessageResult = struct {
    sent: bool,
    reply: ?[]u8 = null,
    /// The wait ended on its timeout before the pane went quiet, so `reply`
    /// may be cut short.
    timed_out: bool = false,

    pub fn deinit(self: *MessageResult, allocator: std.mem.Allocator) void {
        if (self.reply) |reply| allocator.free(reply);
    }
};

pub const AgentPane = struct {
    pane_id: []u8,
    name: []u8,
    program: []u8,
    title: []u8,
    cwd: ?[]u8 = null,

    pub fn deinit(self: *AgentPane, allocator: std.mem.Allocator) void {
        allocator.free(self.pane_id);
        allocator.free(self.name);
        allocator.free(self.program);
        allocator.free(self.title);
        if (self.cwd) |cwd| allocator.free(cwd);
    }
};

pub fn freeAgentPanes(allocator: std.mem.Allocator, panes: []AgentPane) void {
    for (panes) |*pane| pane.deinit(allocator);
    allocator.free(panes);
}

pub fn connectDaemon(allocator: std.mem.Allocator) !connection.Client {
    const timeout_ms = connection.default_timeout_ms;
    var daemon: unix.Daemon = undefined;
    var socket_owned: ?[:0]u8 = null;
    defer if (socket_owned) |path| allocator.free(path);

    const connector: connection.Connector = if (default_connector) |configured|
        configured
    else blk: {
        const socket_path = if (std.c.getenv("DAVINCI_SOCKET")) |value| blk2: {
            const text = std.mem.span(value);
            if (text.len != 0) {
                socket_owned = allocator.dupeSentinel(u8, text, 0) catch return error.OutOfMemory;
                break :blk2 socket_owned.?;
            }
            break :blk2 try unix.socketPath(allocator);
        } else try unix.socketPath(allocator);
        if (socket_owned == null) socket_owned = socket_path;
        const daemon_image: ?[:0]const u8 = if (std.c.getenv("DAVINCI_DAEMON")) |value| blk3: {
            const text = std.mem.span(value);
            break :blk3 if (text.len == 0) null else allocator.dupeSentinel(u8, text, 0) catch null;
        } else null;
        daemon = .{ .options = .{ .socket_path = socket_path, .daemon_path = daemon_image } };
        break :blk unix.connector(&daemon);
    };

    const stream = connector.connect(allocator, timeout_ms) catch |failure| {
        setError(@errorName(failure), "could not connect to the daemon");
        return failure;
    };
    var client = connection.Client.init(allocator, stream, timeout_ms);
    errdefer client.deinit();
    client.handshake() catch |failure| {
        setError(@errorName(failure), "the daemon rejected the handshake");
        return failure;
    };
    return client;
}

pub fn callJson(
    allocator: std.mem.Allocator,
    client: *connection.Client,
    method: protocol.control.Method,
    params: []const u8,
) ![]u8 {
    var response = client.call(method, params) catch |failure| {
        setError(@errorName(failure), "could not talk to the daemon");
        return failure;
    };
    defer response.deinit();
    switch (response.outcome) {
        .result => |result| {
            return std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = result }, .{}) catch
                return error.OutOfMemory;
        },
        .failure => |failure| {
            setError(failure.wire_code, failure.message);
            return error.DaemonError;
        },
    }
}

fn parseObject(allocator: std.mem.Allocator, json: []const u8) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, json, .{ .parse_numbers = false });
}

fn stringField(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn boolField(object: std.json.ObjectMap, name: []const u8) ?bool {
    const value = object.get(name) orelse return null;
    if (value != .bool) return null;
    return value.bool;
}

pub const FoundPane = struct {
    pane_id: []u8,
    window_id: ?[]u8 = null,
    cwd: ?[]u8 = null,

    pub fn deinit(self: *FoundPane, allocator: std.mem.Allocator) void {
        allocator.free(self.pane_id);
        if (self.window_id) |id| allocator.free(id);
        if (self.cwd) |cwd| allocator.free(cwd);
    }
};

fn isHex(text: []const u8) bool {
    if (text.len == 0 or text.len > 32) return false;
    for (text) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

pub fn findPane(allocator: std.mem.Allocator, client: *connection.Client, prefix: []const u8) !FoundPane {
    if (!isHex(prefix)) return error.InvalidId;
    var lower: [32]u8 = undefined;
    for (prefix, 0..) |byte, index| lower[index] = std.ascii.toLower(byte);
    const needle = lower[0..prefix.len];

    var offset: u32 = 0;
    var found_id: ?[32]u8 = null;
    var found_window: ?[32]u8 = null;
    var ambiguous = false;
    while (true) {
        const params = if (offset == 0)
            try allocator.dupe(u8, "{}")
        else
            try std.fmt.allocPrint(allocator, "{{\"offset\":{d}}}", .{offset});
        defer allocator.free(params);
        const json = try callJson(allocator, client, .@"window.list", params);
        defer allocator.free(json);
        const parsed = try parseObject(allocator, json);
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return error.Protocol,
        };
        const windows_value = object.get("windows") orelse return error.Protocol;
        if (windows_value != .array) return error.Protocol;
        for (windows_value.array.items) |window| {
            if (window != .object) continue;
            const window_id = stringField(window.object, "window_id") orelse continue;
            const tabs = window.object.get("tabs") orelse continue;
            if (tabs != .array) continue;
            for (tabs.array.items) |tab| {
                if (tab != .object) continue;
                const panes = tab.object.get("panes") orelse continue;
                if (panes != .array) continue;
                for (panes.array.items) |pane| {
                    if (pane != .object) continue;
                    const pane_id = stringField(pane.object, "pane_id") orelse continue;
                    if (pane_id.len != 32 or needle.len > pane_id.len) continue;
                    var matches = true;
                    for (needle, pane_id[0..needle.len]) |want, have| {
                        if (std.ascii.toLower(have) != want) {
                            matches = false;
                            break;
                        }
                    }
                    if (!matches) continue;
                    if (found_id) |existing| {
                        if (!std.mem.eql(u8, &existing, pane_id)) ambiguous = true;
                    } else {
                        var id: [32]u8 = undefined;
                        @memcpy(&id, pane_id[0..32]);
                        found_id = id;
                        if (window_id.len == 32) {
                            var win: [32]u8 = undefined;
                            @memcpy(&win, window_id[0..32]);
                            found_window = win;
                        }
                    }
                }
            }
        }
        const next = object.get("next_offset") orelse break;
        offset = switch (next) {
            .number_string => |text| std.fmt.parseInt(u32, text, 10) catch break,
            else => break,
        };
    }
    if (ambiguous) return error.AmbiguousId;
    const id = found_id orelse return error.NotFound;
    return .{
        .pane_id = try allocator.dupe(u8, &id),
        .window_id = if (found_window) |win| try allocator.dupe(u8, &win) else null,
    };
}

fn envNonEmpty(name: [:0]const u8) ?[]const u8 {
    const value = std.c.getenv(name) orelse return null;
    const text = std.mem.span(value);
    if (text.len == 0) return null;
    return text;
}

fn readConfig(allocator: std.mem.Allocator) !?[]u8 {
    const configured_io = try io();
    const path = try agent_commands.configFilePath(allocator, configured_io, state_dir_override);
    defer allocator.free(path);
    return std.Io.Dir.cwd().readFileAlloc(configured_io, path, allocator, .limited(64 * 1024)) catch |failure| switch (failure) {
        error.FileNotFound, error.NotDir => null,
        else => return failure,
    };
}

fn defaultCommand(name: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, name, "claude")) return "claude {task}";
    if (std.mem.eql(u8, name, "codex")) return "codex {task}";
    if (std.mem.eql(u8, name, "opencode")) return "opencode --prompt {task}";
    return null;
}

fn configuredCommand(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    const config = try readConfig(allocator);
    defer if (config) |bytes| allocator.free(bytes);
    if (config) |text| {
        const key = try std.fmt.allocPrint(allocator, "agents.{s}.command", .{name});
        defer allocator.free(key);
        if (findConfigValue(text, key)) |raw| {
            return try unquote(allocator, raw);
        }
    }
    if (defaultCommand(name)) |command| return try allocator.dupe(u8, command);
    return null;
}

fn findConfigValue(text: []const u8, wanted: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0 or trimmed[0] == '#') continue;
        const equals = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
        const key = std.mem.trim(u8, trimmed[0..equals], " \t");
        if (!std.mem.eql(u8, key, wanted)) continue;
        return std.mem.trim(u8, trimmed[equals + 1 ..], " \t");
    }
    return null;
}

fn unquote(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r");
    if (trimmed.len < 2 or trimmed[0] != '"' or trimmed[trimmed.len - 1] != '"') {
        return allocator.dupe(u8, trimmed);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 1;
    while (index + 1 < trimmed.len) : (index += 1) {
        const byte = trimmed[index];
        if (byte == '\\' and index + 2 < trimmed.len) {
            index += 1;
            switch (trimmed[index]) {
                'n' => try out.append(allocator, '\n'),
                't' => try out.append(allocator, '\t'),
                '"' => try out.append(allocator, '"'),
                '\\' => try out.append(allocator, '\\'),
                else => {
                    try out.append(allocator, '\\');
                    try out.append(allocator, trimmed[index]);
                },
            }
        } else {
            try out.append(allocator, byte);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn shellQuote(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (text) |byte| {
        if (byte == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, byte);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn renderCommand(allocator: std.mem.Allocator, template: []const u8, task: ?[]const u8) ![]u8 {
    const quoted = if (task) |value| try shellQuote(allocator, value) else try allocator.dupe(u8, "");
    defer allocator.free(quoted);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < template.len) {
        if (std.mem.startsWith(u8, template[index..], "{task}")) {
            try out.appendSlice(allocator, quoted);
            index += "{task}".len;
        } else {
            try out.append(allocator, template[index]);
            index += 1;
        }
    }
    // A missing task should not leave a trailing space after the program.
    while (out.items.len != 0 and (out.items[out.items.len - 1] == ' ' or out.items[out.items.len - 1] == '\t')) {
        _ = out.pop();
    }
    return out.toOwnedSlice(allocator);
}

fn commandProgram(allocator: std.mem.Allocator, command: []const u8) ![]u8 {
    var tokens = std.mem.tokenizeAny(u8, command, " \t");
    const first = tokens.next() orelse "";
    return allocator.dupe(u8, std.fs.path.basename(first));
}

pub fn agentNames(allocator: std.mem.Allocator) ![][]u8 {
    var names: std.ArrayList([]u8) = .empty;
    errdefer {
        for (names.items) |name| allocator.free(name);
        names.deinit(allocator);
    }
    const defaults = [_][]const u8{ "claude", "codex", "opencode" };
    for (defaults) |name| try names.append(allocator, try allocator.dupe(u8, name));

    const config = readConfig(allocator) catch null;
    defer if (config) |bytes| allocator.free(bytes);
    if (config) |text| {
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const trimmed = std.mem.trim(u8, line, " \t\r");
            if (trimmed.len == 0 or trimmed[0] == '#') continue;
            const equals = std.mem.indexOfScalar(u8, trimmed, '=') orelse continue;
            const key = std.mem.trim(u8, trimmed[0..equals], " \t");
            if (!std.mem.startsWith(u8, key, "agents.") or !std.mem.endsWith(u8, key, ".command")) continue;
            const name = key["agents.".len .. key.len - ".command".len];
            if (name.len == 0) continue;
            var exists = false;
            for (names.items) |existing| {
                if (std.mem.eql(u8, existing, name)) exists = true;
            }
            if (!exists) try names.append(allocator, try allocator.dupe(u8, name));
        }
    }
    return names.toOwnedSlice(allocator);
}

pub fn freeAgentNames(allocator: std.mem.Allocator, names: [][]u8) void {
    for (names) |name| allocator.free(name);
    allocator.free(names);
}

const OpenOptions = struct {
    cwd: ?[]const u8 = null,
    direction: ?Direction = null,
    of: ?[]const u8 = null,
    tab: bool = false,
    window: bool = false,
    title: ?[]const u8 = null,
};

const OpenedPane = struct {
    pane_id: []u8,
    cwd: []u8,

    fn deinit(self: *OpenedPane, allocator: std.mem.Allocator) void {
        allocator.free(self.pane_id);
        allocator.free(self.cwd);
    }
};

pub fn paneInfoCwd(allocator: std.mem.Allocator, client: *connection.Client, pane_id: []const u8) !?[]u8 {
    const params = try std.fmt.allocPrint(allocator, "{{\"pane_id\":\"{s}\"}}", .{pane_id});
    defer allocator.free(params);
    const json = callJson(allocator, client, .@"pane.info", params) catch return null;
    defer allocator.free(json);
    const parsed = parseObject(allocator, json) catch return null;
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const cwd = stringField(object, "cwd") orelse return null;
    return try allocator.dupe(u8, cwd);
}

fn openPane(
    allocator: std.mem.Allocator,
    client: *connection.Client,
    options: OpenOptions,
) !OpenedPane {
    const explicit_target = options.of orelse envNonEmpty("DAVINCI_PANE");
    var target: ?FoundPane = null;
    defer if (target) |*found| found.deinit(allocator);
    if (explicit_target) |prefix| {
        target = findPane(allocator, client, prefix) catch |failure| switch (failure) {
            error.NotFound => {
                setError("not_found", "no matching pane");
                return failure;
            },
            error.AmbiguousId => {
                setError("invalid_params", "the pane prefix matches more than one pane");
                return failure;
            },
            error.InvalidId => {
                setError("invalid_params", "a pane ID is 1 to 32 hexadecimal digits");
                return failure;
            },
            else => return failure,
        };
    }

    var cwd: ?[]u8 = null;
    defer if (cwd) |value| allocator.free(value);
    if (options.cwd) |given| {
        cwd = try allocator.dupe(u8, given);
    } else if (target) |found| {
        cwd = try paneInfoCwd(allocator, client, found.pane_id);
    }

    const NewPane = struct {
        kind: ?[]const u8 = null,
        cwd: ?[]const u8 = null,
        url: ?[]const u8 = null,
    };

    var pane_id: ?[]u8 = null;
    errdefer if (pane_id) |id| allocator.free(id);

    if (options.window) {
        const Params = struct { title: ?[]const u8 = null, pane: ?NewPane = null };
        const params = try std.json.Stringify.valueAlloc(allocator, Params{
            .title = options.title,
            .pane = if (cwd) |dir| .{ .cwd = dir } else null,
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(params);
        const json = try callJson(allocator, client, .@"window.create", params);
        defer allocator.free(json);
        const parsed = try parseObject(allocator, json);
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return error.Protocol,
        };
        const id = stringField(object, "pane_id") orelse return error.Protocol;
        pane_id = try allocator.dupe(u8, id);
    } else if (options.tab) {
        const found = target orelse {
            setError("invalid_params", "tab needs a target pane (--of or DAVINCI_PANE)");
            return error.NoTarget;
        };
        const window_id = found.window_id orelse {
            setError("not_found", "could not find the target window");
            return error.NoTarget;
        };
        const Params = struct {
            window_id: []const u8,
            title: ?[]const u8 = null,
            pane: ?NewPane = null,
        };
        const params = try std.json.Stringify.valueAlloc(allocator, Params{
            .window_id = window_id,
            .title = options.title,
            .pane = if (cwd) |dir| .{ .cwd = dir } else null,
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(params);
        const json = try callJson(allocator, client, .@"tab.create", params);
        defer allocator.free(json);
        const parsed = try parseObject(allocator, json);
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return error.Protocol,
        };
        const id = stringField(object, "pane_id") orelse return error.Protocol;
        pane_id = try allocator.dupe(u8, id);
    } else {
        const found = target orelse {
            setError("invalid_params", "split needs a target pane (--of or DAVINCI_PANE)");
            return error.NoTarget;
        };
        const direction = options.direction orelse .right;
        const Params = struct {
            pane_id: []const u8,
            direction: []const u8,
            new_pane: ?NewPane = null,
        };
        const params = try std.json.Stringify.valueAlloc(allocator, Params{
            .pane_id = found.pane_id,
            .direction = @tagName(direction),
            .new_pane = if (cwd) |dir| .{ .cwd = dir } else null,
        }, .{ .emit_null_optional_fields = false });
        defer allocator.free(params);
        const json = try callJson(allocator, client, .@"pane.split", params);
        defer allocator.free(json);
        const parsed = try parseObject(allocator, json);
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return error.Protocol,
        };
        const id = stringField(object, "pane_id") orelse return error.Protocol;
        pane_id = try allocator.dupe(u8, id);
    }

    const resolved_cwd = try allocator.dupe(u8, cwd orelse "");
    return .{
        .pane_id = pane_id.?,
        .cwd = resolved_cwd,
    };
}

fn sendText(allocator: std.mem.Allocator, client: *connection.Client, pane_id: []const u8, text: []const u8) !void {
    const params = try scripting.sendParams(allocator, pane_id, .{ .text = text });
    defer allocator.free(params);
    const json = try callJson(allocator, client, .@"pane.send", params);
    allocator.free(json);
}

fn sendEnter(allocator: std.mem.Allocator, client: *connection.Client, pane_id: []const u8) !void {
    const event = key_mod.parse("Enter") catch return error.InvalidKey;
    const params = try scripting.sendParams(allocator, pane_id, .{ .key = event });
    defer allocator.free(params);
    const json = try callJson(allocator, client, .@"pane.send", params);
    allocator.free(json);
}

fn readPane(
    allocator: std.mem.Allocator,
    client: *connection.Client,
    pane_id: []const u8,
    source: scripting.Source,
    limit_bytes: ?u32,
) ![]u8 {
    const params = try scripting.readParams(allocator, pane_id, .{ .source = source, .limit_bytes = limit_bytes });
    defer allocator.free(params);
    const json = try callJson(allocator, client, .@"pane.read", params);
    defer allocator.free(json);
    const parsed = try parseObject(allocator, json);
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return error.Protocol,
    };
    const text = stringField(object, "text") orelse return error.Protocol;
    return allocator.dupe(u8, text);
}

/// Spawns an agent (or any command) in a new split, tab or window.
pub fn spawn(allocator: std.mem.Allocator, options: SpawnOptions) !SpawnResult {
    var client = try connectDaemon(allocator);
    defer client.deinit();
    return spawnWith(allocator, &client, options);
}

pub fn spawnWith(allocator: std.mem.Allocator, client: *connection.Client, options: SpawnOptions) !SpawnResult {
    var owned_worktree: ?@import("worktree.zig").WorktreeResult = null;
    defer if (owned_worktree) |*added| added.deinit(allocator);
    var cwd = options.cwd;
    if (options.worktree) |branch| {
        owned_worktree = @import("worktree.zig").worktreeAdd(allocator, .{
            .branch = branch,
            .base = options.base,
            .of = options.of,
        }) catch |failure| return failure;
        cwd = owned_worktree.?.path;
    }
    const template = if (options.command) |command|
        try allocator.dupe(u8, command)
    else blk: {
        const name = options.agent orelse options.name orelse {
            setError("invalid_params", "spawn needs an agent name or --cmd");
            return error.MissingAgent;
        };
        const command = (try configuredCommand(allocator, name)) orelse {
            setError("invalid_params", "unknown agent; configure agents.<name>.command or pass --cmd");
            return error.UnknownAgent;
        };
        break :blk command;
    };
    defer allocator.free(template);

    const command = try renderCommand(allocator, template, options.task);
    errdefer allocator.free(command);

    const direction = if (options.direction) |text|
        Direction.fromText(text) orelse return error.InvalidDirection
    else
        null;

    var opened = try openPane(allocator, client, .{
        .cwd = cwd,
        .direction = direction,
        .of = options.of,
        .tab = options.tab,
        .window = options.window,
        .title = options.title,
    });
    errdefer opened.deinit(allocator);

    if (command.len != 0) {
        try sendText(allocator, client, opened.pane_id, command);
        try sendEnter(allocator, client, opened.pane_id);
    }
    return .{
        .pane_id = opened.pane_id,
        .cwd = opened.cwd,
        .command = command,
    };
}

/// Opens a pane (no command) in the given place. Used by `worktree --open`.
pub fn openPaneOnly(allocator: std.mem.Allocator, options: SpawnOptions) !SpawnResult {
    var client = try connectDaemon(allocator);
    defer client.deinit();
    return openPaneWith(allocator, &client, options);
}

pub fn openPaneWith(allocator: std.mem.Allocator, client: *connection.Client, options: SpawnOptions) !SpawnResult {
    const direction = if (options.direction) |text|
        Direction.fromText(text) orelse return error.InvalidDirection
    else
        null;
    var opened = try openPane(allocator, client, .{
        .cwd = options.cwd,
        .direction = direction,
        .of = options.of,
        .tab = options.tab,
        .window = options.window,
        .title = options.title,
    });
    errdefer opened.deinit(allocator);
    return .{
        .pane_id = opened.pane_id,
        .cwd = opened.cwd,
        .command = try allocator.dupe(u8, ""),
    };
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

/// Types a message into another agent's pane, optionally waiting for its
/// reply to appear in the pane history or visible screen.
pub fn message(allocator: std.mem.Allocator, options: MessageOptions) !MessageResult {
    var client = try connectDaemon(allocator);
    defer client.deinit();
    return messageWith(allocator, &client, options);
}

pub fn messageWith(allocator: std.mem.Allocator, client: *connection.Client, options: MessageOptions) !MessageResult {
    var target = findPane(allocator, client, options.pane) catch |failure| switch (failure) {
        error.NotFound => {
            setError("not_found", "no matching pane");
            return failure;
        },
        error.AmbiguousId => {
            setError("invalid_params", "the pane prefix matches more than one pane");
            return failure;
        },
        error.InvalidId => {
            setError("invalid_params", "a pane ID is 1 to 32 hexadecimal digits");
            return failure;
        },
        else => return failure,
    };
    defer target.deinit(allocator);

    const from_name = options.from_name orelse envNonEmpty("DAVINCI_AGENT") orelse "agent";
    const from_pane = options.from_pane orelse envNonEmpty("DAVINCI_PANE") orelse "";
    const from_prefix = from_pane[0..@min(from_pane.len, 8)];

    const prefix = try std.fmt.allocPrint(allocator, "[from {s} {s}] ", .{ from_name, from_prefix });
    defer allocator.free(prefix);
    const full_text = try std.fmt.allocPrint(allocator, "{s}{s}", .{ prefix, options.text });
    defer allocator.free(full_text);

    var history_before: ?[]u8 = null;
    defer if (history_before) |bytes| allocator.free(bytes);
    var screen_before: ?[]u8 = null;
    defer if (screen_before) |bytes| allocator.free(bytes);
    if (options.wait) {
        history_before = try readPane(allocator, client, target.pane_id, .history, null);
        screen_before = try readPane(allocator, client, target.pane_id, .screen, null);
    }

    try sendText(allocator, client, target.pane_id, full_text);
    try sendEnter(allocator, client, target.pane_id);

    if (!options.wait) {
        return .{ .sent = true };
    }

    const start = nowMs();
    var last_change = start;
    var timed_out = false;
    var last_screen: ?[]u8 = null;
    defer if (last_screen) |bytes| allocator.free(bytes);
    while (true) {
        const screen = try readPane(allocator, client, target.pane_id, .screen, null);
        if (last_screen) |previous| {
            const changed = !std.mem.eql(u8, previous, screen);
            allocator.free(previous);
            last_screen = screen;
            if (changed) last_change = nowMs();
        } else {
            last_screen = screen;
        }
        const now = nowMs();
        if (now - last_change >= options.quiet_ms) break;
        if (now - start >= options.timeout_ms) {
            timed_out = true;
            break;
        }
        sleepMs(200);
    }

    const history_after = try readPane(allocator, client, target.pane_id, .history, null);
    defer allocator.free(history_after);
    return .{
        .sent = true,
        .reply = try diffReply(
            allocator,
            history_before orelse "",
            screen_before orelse "",
            history_after,
            last_screen orelse "",
        ),
        .timed_out = timed_out,
    };
}

fn combineSnapshot(allocator: std.mem.Allocator, history: []const u8, screen: []const u8) ![]u8 {
    if (history.len == 0) return allocator.dupe(u8, screen);
    if (screen.len == 0) return allocator.dupe(u8, history);
    if (history[history.len - 1] == '\n') {
        return std.fmt.allocPrint(allocator, "{s}{s}", .{ history, screen });
    }
    return std.fmt.allocPrint(allocator, "{s}\n{s}", .{ history, screen });
}

fn suffixAfter(before: []const u8, after: []const u8) ?[]const u8 {
    if (after.len >= before.len and std.mem.startsWith(u8, after, before)) {
        return after[before.len..];
    }
    const trimmed_before = std.mem.trimEnd(u8, before, "\n");
    if (trimmed_before.len != 0 and after.len >= trimmed_before.len and std.mem.startsWith(u8, after, trimmed_before)) {
        return after[trimmed_before.len..];
    }
    return null;
}

fn diffReply(
    allocator: std.mem.Allocator,
    history_before: []const u8,
    screen_before: []const u8,
    history_after: []const u8,
    screen_after: []const u8,
) !?[]u8 {
    const full_before = try combineSnapshot(allocator, history_before, screen_before);
    defer allocator.free(full_before);
    const full_after = try combineSnapshot(allocator, history_after, screen_after);
    defer allocator.free(full_after);

    if (suffixAfter(full_before, full_after)) |tail| {
        const trimmed = std.mem.trim(u8, tail, "\n");
        return if (trimmed.len == 0) null else try allocator.dupe(u8, trimmed);
    }

    const history_tail: []const u8 = if (suffixAfter(history_before, history_after)) |tail|
        std.mem.trim(u8, tail, "\n")
    else if (!std.mem.eql(u8, history_before, history_after))
        std.mem.trim(u8, history_after, "\n")
    else
        "";

    const screen_tail: []const u8 = if (std.mem.eql(u8, screen_before, screen_after))
        ""
    else if (suffixAfter(screen_before, screen_after)) |tail|
        std.mem.trim(u8, tail, "\n")
    else
        std.mem.trim(u8, screen_after, "\n");

    const combined = try combineSnapshot(allocator, history_tail, screen_tail);
    defer allocator.free(combined);
    const trimmed = std.mem.trim(u8, combined, "\n");
    return if (trimmed.len == 0) null else try allocator.dupe(u8, trimmed);
}

/// Lists the panes whose running program matches a configured agent command.
pub fn list(allocator: std.mem.Allocator) ![]AgentPane {
    var client = try connectDaemon(allocator);
    defer client.deinit();
    return listWith(allocator, &client);
}

pub fn listWith(allocator: std.mem.Allocator, client: *connection.Client) ![]AgentPane {
    const names = try agentNames(allocator);
    defer freeAgentNames(allocator, names);

    const Program = struct { name: []u8, program: []u8 };
    var programs: std.ArrayList(Program) = .empty;
    defer {
        for (programs.items) |item| {
            allocator.free(item.name);
            allocator.free(item.program);
        }
        programs.deinit(allocator);
    }
    for (names) |name| {
        const command = (try configuredCommand(allocator, name)) orelse continue;
        defer allocator.free(command);
        const program = try commandProgram(allocator, command);
        try programs.append(allocator, .{ .name = try allocator.dupe(u8, name), .program = program });
    }

    var result: std.ArrayList(AgentPane) = .empty;
    errdefer {
        for (result.items) |*pane| pane.deinit(allocator);
        result.deinit(allocator);
    }

    var offset: u32 = 0;
    while (true) {
        const params = if (offset == 0)
            try allocator.dupe(u8, "{}")
        else
            try std.fmt.allocPrint(allocator, "{{\"offset\":{d}}}", .{offset});
        defer allocator.free(params);
        const json = try callJson(allocator, client, .@"window.list", params);
        defer allocator.free(json);
        const parsed = try parseObject(allocator, json);
        defer parsed.deinit();
        const object = switch (parsed.value) {
            .object => |value| value,
            else => return error.Protocol,
        };
        const windows = object.get("windows") orelse return error.Protocol;
        if (windows != .array) return error.Protocol;
        for (windows.array.items) |window| {
            if (window != .object) continue;
            const tabs = window.object.get("tabs") orelse continue;
            if (tabs != .array) continue;
            for (tabs.array.items) |tab| {
                if (tab != .object) continue;
                const panes = tab.object.get("panes") orelse continue;
                if (panes != .array) continue;
                for (panes.array.items) |pane| {
                    if (pane != .object) continue;
                    const pane_id = stringField(pane.object, "pane_id") orelse continue;
                    const kind = stringField(pane.object, "kind") orelse "terminal";
                    if (!std.mem.eql(u8, kind, "terminal")) continue;
                    const info_params = std.fmt.allocPrint(allocator, "{{\"pane_id\":\"{s}\"}}", .{pane_id}) catch continue;
                    defer allocator.free(info_params);
                    const info_json = callJson(allocator, client, .@"pane.info", info_params) catch continue;
                    defer allocator.free(info_json);
                    const info_parsed = parseObject(allocator, info_json) catch continue;
                    defer info_parsed.deinit();
                    const info = switch (info_parsed.value) {
                        .object => |value| value,
                        else => continue,
                    };
                    const executable = stringField(info, "executable");
                    const info_name = stringField(info, "name");
                    var matched: ?[]const u8 = null;
                    var program_text: []const u8 = info_name orelse executable orelse "";
                    if (executable) |path| program_text = std.fs.path.basename(path);
                    for (programs.items) |item| {
                        if (std.mem.eql(u8, item.program, program_text) or
                            (info_name != null and std.mem.eql(u8, item.program, info_name.?)))
                        {
                            matched = item.name;
                            break;
                        }
                    }
                    const agent_name = matched orelse continue;
                    try result.append(allocator, .{
                        .pane_id = try allocator.dupe(u8, pane_id),
                        .name = try allocator.dupe(u8, agent_name),
                        .program = try allocator.dupe(u8, program_text),
                        .title = try allocator.dupe(u8, stringField(info, "title") orelse ""),
                        .cwd = if (stringField(info, "cwd")) |cwd| try allocator.dupe(u8, cwd) else null,
                    });
                }
            }
        }
        const next = object.get("next_offset") orelse break;
        offset = switch (next) {
            .number_string => |text| std.fmt.parseInt(u32, text, 10) catch break,
            else => break,
        };
    }
    return result.toOwnedSlice(allocator);
}

fn printError(writer: *std.Io.Writer, code: []const u8, text: []const u8) void {
    if (code.len != 0) {
        writer.print("davinci: {s}: {s}\n", .{ code, text }) catch {};
    } else {
        writer.print("davinci: {s}\n", .{text}) catch {};
    }
}

fn exitForError() u8 {
    const code = lastErrorCode();
    if (std.mem.eql(u8, code, "not_found") or std.mem.eql(u8, code, "app_not_running")) return exit_not_found;
    if (std.mem.eql(u8, code, "invalid_params") or std.mem.eql(u8, code, "invalid_request") or
        std.mem.eql(u8, code, "unknown_method") or std.mem.eql(u8, code, "error")) return exit_usage;
    if (std.mem.eql(u8, code, "timeout") or std.mem.eql(u8, code, "Timeout")) return exit_timeout;
    return exit_error;
}

pub fn reportCurrentError(writer: *std.Io.Writer) u8 {
    const code = lastErrorCode();
    const text = lastErrorMessage();
    printError(writer, if (std.mem.eql(u8, code, "error")) "" else code, text);
    return exitForError();
}

/// Returns the working directory of the named pane (or DAVINCI_PANE).
pub fn paneCwdFor(allocator: std.mem.Allocator, prefix: ?[]const u8) !?[]u8 {
    const wanted = prefix orelse envNonEmpty("DAVINCI_PANE") orelse return null;
    var client = try connectDaemon(allocator);
    defer client.deinit();
    var found = findPane(allocator, &client, wanted) catch |failure| switch (failure) {
        error.NotFound => {
            setError("not_found", "no matching pane");
            return failure;
        },
        error.AmbiguousId, error.InvalidId => {
            setError("invalid_params", "invalid pane");
            return failure;
        },
        else => return failure,
    };
    defer found.deinit(allocator);
    return paneInfoCwd(allocator, &client, found.pane_id);
}

pub fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8, out: *std.Io.Writer) !void {
    const runtime_io = configuredIo();
    var err_buffer: [4096]u8 = undefined;
    var err_writer = std.Io.File.stderr().writerStreaming(runtime_io, &err_buffer);
    defer err_writer.interface.flush() catch {};
    const code = run(allocator, argv, .{ .io = runtime_io, .out = out, .err = &err_writer.interface });
    last_exit_code = code;
    if (code != exit_ok) return error.CommandFailed;
}

/// CLI entry for `davinci agent spawn|send|list`. `argv` starts with `agent`.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    configure(options.io, options.connector);
    var args = argv;
    if (args.len != 0 and std.mem.eql(u8, args[0], "agent")) args = args[1..];
    if (args.len == 0) {
        printError(options.err, "", "agent needs spawn, send or list");
        return exit_usage;
    }
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "spawn")) return runSpawn(allocator, rest, options);
    if (std.mem.eql(u8, sub, "send")) return runSend(allocator, rest, options);
    if (std.mem.eql(u8, sub, "list")) return runList(allocator, rest, options);
    printError(options.err, "", "agent needs spawn, send or list");
    return exit_usage;
}

fn runSpawn(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var spawn_options: SpawnOptions = .{};
    var name: ?[]const u8 = null;
    var worktree_branch: ?[]const u8 = null;
    var worktree_base: ?[]const u8 = null;
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--cmd")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--cmd needs a value");
            spawn_options.command = argv[index];
        } else if (std.mem.eql(u8, token, "--task")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--task needs a value");
            spawn_options.task = argv[index];
        } else if (std.mem.eql(u8, token, "--split")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--split needs a direction");
            if (Direction.fromText(argv[index]) == null) {
                return usageError(options.err, "direction must be left, right, up or down");
            }
            spawn_options.direction = argv[index];
        } else if (std.mem.eql(u8, token, "--tab")) {
            spawn_options.tab = true;
        } else if (std.mem.eql(u8, token, "--window")) {
            spawn_options.window = true;
        } else if (std.mem.eql(u8, token, "--of")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--of needs a pane");
            spawn_options.of = argv[index];
        } else if (std.mem.eql(u8, token, "--worktree")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--worktree needs a branch");
            worktree_branch = argv[index];
        } else if (std.mem.eql(u8, token, "--base")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--base needs a revision");
            worktree_base = argv[index];
        } else if (std.mem.eql(u8, token, "--title")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--title needs a value");
            spawn_options.title = argv[index];
        } else if (std.mem.eql(u8, token, "--cwd")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--cwd needs a path");
            spawn_options.cwd = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            return usageError(options.err, "unknown option for agent spawn");
        } else if (name == null) {
            name = token;
        } else {
            return usageError(options.err, "unexpected argument for agent spawn");
        }
    }
    if (name == null and spawn_options.command == null) {
        return usageError(options.err, "agent spawn needs an agent name or --cmd");
    }
    spawn_options.name = name;

    var worktree_path: ?[]u8 = null;
    defer if (worktree_path) |path| allocator.free(path);
    if (worktree_branch) |branch| {
        const worktree = @import("worktree.zig");
        var added = worktree.worktreeAdd(allocator, .{
            .branch = branch,
            .base = worktree_base,
            .of = spawn_options.of,
        }) catch return reportCurrentError(options.err);
        defer added.deinit(allocator);
        worktree_path = allocator.dupe(u8, added.path) catch return exit_error;
        spawn_options.cwd = worktree_path;
    }

    var result = spawn(allocator, spawn_options) catch return reportCurrentError(options.err);
    defer result.deinit(allocator);
    if (json) {
        const Out = struct { pane_id: []const u8, cwd: []const u8, command: []const u8 };
        writeJson(options.out, Out{
            .pane_id = result.pane_id,
            .cwd = result.cwd,
            .command = result.command,
        }) catch return exit_error;
    } else {
        options.out.print("pane {s} cwd {s} command {s}\n", .{ result.pane_id, result.cwd, result.command }) catch {};
    }
    return exit_ok;
}

fn runSend(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var pane: ?[]const u8 = null;
    var text: ?[]const u8 = null;
    var wait = false;
    var quiet: u32 = 1500;
    var timeout: u32 = 120_000;
    var from_name: ?[]const u8 = null;
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--wait")) {
            wait = true;
        } else if (std.mem.eql(u8, token, "--quiet")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--quiet needs milliseconds");
            quiet = std.fmt.parseInt(u32, argv[index], 10) catch return usageError(options.err, "invalid --quiet");
        } else if (std.mem.eql(u8, token, "--timeout")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--timeout needs milliseconds");
            timeout = std.fmt.parseInt(u32, argv[index], 10) catch return usageError(options.err, "invalid --timeout");
        } else if (std.mem.eql(u8, token, "--from")) {
            index += 1;
            if (index >= argv.len) return usageError(options.err, "--from needs a name");
            from_name = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            return usageError(options.err, "unknown option for agent send");
        } else if (pane == null) {
            pane = token;
        } else if (text == null) {
            text = token;
        } else {
            return usageError(options.err, "unexpected argument for agent send");
        }
    }
    const target = pane orelse return usageError(options.err, "agent send needs a pane");
    const body = text orelse return usageError(options.err, "agent send needs text");

    var result = message(allocator, .{
        .pane = target,
        .text = body,
        .from_name = from_name,
        .wait = wait,
        .quiet_ms = quiet,
        .timeout_ms = timeout,
    }) catch return reportCurrentError(options.err);
    defer result.deinit(allocator);

    if (json) {
        const Out = struct { sent: bool, reply: ?[]const u8 = null, timed_out: bool };
        writeJson(options.out, Out{ .sent = result.sent, .reply = result.reply, .timed_out = result.timed_out }) catch return exit_error;
    } else if (result.reply) |reply| {
        options.out.writeAll(reply) catch {};
        if (reply.len == 0 or reply[reply.len - 1] != '\n') options.out.writeAll("\n") catch {};
    }
    if (result.timed_out) {
        options.err.print("davinci: timeout: the pane did not go quiet within {d} ms; the reply may be incomplete\n", .{timeout}) catch {};
        return exit_timeout;
    }
    return exit_ok;
}

fn runList(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var json = options.json;
    for (argv) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else {
            return usageError(options.err, "agent list accepts only --json");
        }
    }
    const panes = list(allocator) catch return reportCurrentError(options.err);
    defer freeAgentPanes(allocator, panes);
    if (json) {
        const Out = struct { agents: []const AgentPane };
        writeJson(options.out, Out{ .agents = panes }) catch return exit_error;
        return exit_ok;
    }
    for (panes) |pane| {
        options.out.print("{s}\t{s}\t{s}\t{s}\t{s}\n", .{
            pane.pane_id,
            pane.name,
            pane.program,
            pane.cwd orelse "",
            pane.title,
        }) catch {};
    }
    return exit_ok;
}

fn usageError(writer: *std.Io.Writer, text: []const u8) u8 {
    printError(writer, "", text);
    return exit_usage;
}

fn writeJson(writer: *std.Io.Writer, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    try writer.writeAll(out.written());
    try writer.writeAll("\n");
}

const testing = std.testing;

test "shell quote and task substitution" {
    const quoted = try shellQuote(testing.allocator, "it's a test");
    defer testing.allocator.free(quoted);
    try testing.expectEqualStrings("'it'\\''s a test'", quoted);

    const command = try renderCommand(testing.allocator, "claude {task}", "add tests");
    defer testing.allocator.free(command);
    try testing.expectEqualStrings("claude 'add tests'", command);

    const empty = try renderCommand(testing.allocator, "claude {task}", null);
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("claude", empty);
}

test "configured agent command defaults and config overrides" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "config.toml" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "agents.claude.command = \"my-claude --go {task}\"\n",
    });
    configure(testing.io, null);
    configureStateDir(dir);
    defer configureStateDir(null);
    const command = (try configuredCommand(testing.allocator, "claude")).?;
    defer testing.allocator.free(command);
    try testing.expectEqualStrings("my-claude --go {task}", command);
    const codex = (try configuredCommand(testing.allocator, "codex")).?;
    defer testing.allocator.free(codex);
    try testing.expectEqualStrings("codex {task}", codex);
    try testing.expect((try configuredCommand(testing.allocator, "other")) == null);
}

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

test "spawn --cmd cat and message --wait against a scripted daemon" {
    const FakeDaemon = @import("test-server.zig");
    const windows = "{\"revision\":1,\"windows\":[{\"window_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"panes\":[{\"pane_id\":\"11111111111111111111111111111111\",\"kind\":\"terminal\"},{\"pane_id\":\"22222222222222222222222222222222\",\"kind\":\"terminal\"}]}]}]}";
    const steps = [_]FakeDaemon.Step{
        .{ .method = .@"window.list", .reply = .{ .result = windows } },
        .{ .method = .@"pane.info", .reply = .{ .result = "{\"cwd\":\"/tmp\"}" } },
        .{ .method = .@"pane.split", .reply = .{ .result = "{\"pane_id\":\"22222222222222222222222222222222\",\"revision\":1}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"window.list", .reply = .{ .result = windows } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"\",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"$ cat\",\"truncated\":false}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"$ cat\\n[from agent ] ping\\n[from agent ] ping\",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"\",\"truncated\":false}" } },
    };
    var script: FakeDaemon.Script = .{ .steps = &steps };
    defer script.deinit(testing.allocator);
    var fake = FakeDaemon.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    configure(testing.io, fake.connector());

    var spawned = try spawn(testing.allocator, .{
        .command = "cat",
        .direction = "right",
        .of = "11111111111111111111111111111111",
    });
    defer spawned.deinit(testing.allocator);
    try testing.expectEqualStrings("22222222222222222222222222222222", spawned.pane_id);
    try testing.expectEqualStrings("cat", spawned.command);

    var sent = try message(testing.allocator, .{
        .pane = "22222222222222222222222222222222",
        .text = "ping",
        .wait = true,
        .quiet_ms = 0,
        .timeout_ms = 2000,
    });
    defer sent.deinit(testing.allocator);
    try testing.expect(sent.sent);
    const reply = sent.reply orelse return error.TestExpectedReply;
    try testing.expectEqualStrings("[from agent ] ping\n[from agent ] ping", reply);
    try testing.expectEqual(@as(usize, steps.len), script.index);
}

test "message --wait returns history-only reply unchanged" {
    const FakeDaemon = @import("test-server.zig");
    const windows = "{\"revision\":1,\"windows\":[{\"window_id\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb\",\"panes\":[{\"pane_id\":\"22222222222222222222222222222222\",\"kind\":\"terminal\"}]}]}]}";
    const steps = [_]FakeDaemon.Step{
        .{ .method = .@"window.list", .reply = .{ .result = windows } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"prompt$ \",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"prompt$ \",\"truncated\":false}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.send", .reply = .{ .result = "{}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"prompt$ \",\"truncated\":false}" } },
        .{ .method = .@"pane.read", .reply = .{ .result = "{\"text\":\"prompt$ [from agent ] ping\\npong\\n\",\"truncated\":false}" } },
    };
    var script: FakeDaemon.Script = .{ .steps = &steps };
    defer script.deinit(testing.allocator);
    var fake = FakeDaemon.Fake.init(testing.allocator, &script);
    defer fake.deinit();
    configure(testing.io, fake.connector());

    var sent = try message(testing.allocator, .{
        .pane = "22222222222222222222222222222222",
        .text = "ping",
        .wait = true,
        .quiet_ms = 0,
        .timeout_ms = 2000,
    });
    defer sent.deinit(testing.allocator);
    try testing.expect(sent.sent);
    const reply = sent.reply orelse return error.TestExpectedReply;
    try testing.expectEqualStrings("[from agent ] ping\npong", reply);
    try testing.expectEqual(@as(usize, steps.len), script.index);
}

test "agent send --wait exits 4 and marks the reply when the pane never goes quiet" {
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
    const cases = [_]struct { json: bool, out: []const u8 }{
        .{ .json = false, .out = "step 1\n" },
        .{ .json = true, .out = "{\"sent\":true,\"reply\":\"step 1\",\"timed_out\":true}\n" },
    };
    for (cases) |case| {
        var script: FakeDaemon.Script = .{ .steps = &steps };
        defer script.deinit(testing.allocator);
        var fake = FakeDaemon.Fake.init(testing.allocator, &script);
        defer fake.deinit();
        var out: std.Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        var err: std.Io.Writer.Allocating = .init(testing.allocator);
        defer err.deinit();

        // A zero timeout ends the wait after the first look at the screen.
        const argv = [_][]const u8{ "send", pane, "go", "--wait", "--timeout", "0" };
        const code = run(testing.allocator, &argv, .{
            .io = testing.io,
            .out = &out.writer,
            .err = &err.writer,
            .connector = fake.connector(),
            .json = case.json,
        });
        try testing.expectEqual(exit_timeout, code);
        try testing.expectEqualStrings(case.out, out.written());
        try testing.expect(std.mem.indexOf(u8, err.written(), "may be incomplete") != null);
    }
}

test "diffReply handles visible screen, scrollback spillover and unchanged panes" {
    const visible_only = try diffReply(testing.allocator, "", "$ cat", "", "$ cat\n[from agent ] hi\n[from agent ] hi");
    defer if (visible_only) |text| testing.allocator.free(text);
    try testing.expectEqualStrings("[from agent ] hi\n[from agent ] hi", visible_only.?);

    const scrolled = try diffReply(testing.allocator, "old1", "old2\nprompt$ ", "old1\nold2\nprompt$ [from agent ] ping\nr1", "r2\nprompt$ ");
    defer if (scrolled) |text| testing.allocator.free(text);
    try testing.expectEqualStrings("[from agent ] ping\nr1\nr2\nprompt$ ", scrolled.?);

    const unchanged = try diffReply(testing.allocator, "h1", "s1", "h1", "s1");
    defer if (unchanged) |text| testing.allocator.free(text);
    try testing.expect(unchanged == null);

    const redrawn = try diffReply(testing.allocator, "", "old", "", "fresh answer");
    defer if (redrawn) |text| testing.allocator.free(text);
    try testing.expectEqualStrings("fresh answer", redrawn.?);
}

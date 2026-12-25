//! `davinci state`, `actions`, `action` and `config` (P19.4).
//!
//! App-owned commands call the app endpoint. `config` also works without the
//! app: it reads and writes `config.toml` through the embedded schema, so a
//! person or agent can still change a setting while the app is closed.

const std = @import("std");
const app_endpoint = @import("app-endpoint.zig");
const connection = @import("connection.zig");
const mcp_tools = @import("mcp-tools.zig");

pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_not_found: u8 = 3;
pub const exit_timeout: u8 = 4;

pub const embedded_schema_json = "[{\"key\":\"appearance\",\"type\":\"enum\",\"values\":[\"system\",\"light\",\"dark\"],\"default\":\"system\",\"live\":true,\"description\":\"daVinci's own windows and menus follow macOS, or a pinned appearance.\"},{\"key\":\"window.restoreFrames\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Restore each window's size and position from the last run.\"},{\"key\":\"window.showOnLaunch\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Open a window when daVinci starts.\"},{\"key\":\"terminal.font.family\",\"type\":\"string\",\"default\":\"Menlo\",\"live\":true,\"description\":\"The terminal font family; empty selects SF Mono.\"},{\"key\":\"terminal.font.size\",\"type\":\"double\",\"min\":8,\"max\":72,\"default\":12.0,\"live\":true,\"description\":\"Terminal font size in points.\"},{\"key\":\"terminal.font.weight\",\"type\":\"int\",\"min\":1,\"max\":1000,\"default\":400,\"live\":true,\"description\":\"Terminal font weight from 1 through 1000.\"},{\"key\":\"terminal.font.style\",\"type\":\"string\",\"default\":\"\",\"live\":true,\"description\":\"A face of the family by PostScript or style name.\"},{\"key\":\"terminal.font.lineHeight\",\"type\":\"double\",\"min\":-20,\"max\":100,\"default\":0.0,\"live\":true,\"description\":\"Percentage adjustment to the face's own line height.\"},{\"key\":\"terminal.font.thickness\",\"type\":\"double\",\"min\":60,\"max\":140,\"default\":85.0,\"live\":true,\"description\":\"Percentage of drawn glyph ink.\"},{\"key\":\"theme.light\",\"type\":\"string\",\"default\":\"Daylight\",\"live\":true,\"description\":\"The theme that paints the light appearance.\"},{\"key\":\"theme.dark\",\"type\":\"string\",\"default\":\"Midnight\",\"live\":true,\"description\":\"The theme that paints the dark appearance.\"},{\"key\":\"history.save\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Save terminal text between runs.\"},{\"key\":\"terminal.copyOnSelect\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Copy text to the clipboard as soon as a mouse selection ends.\"},{\"key\":\"pane.dimInactive\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Dim panes that do not have keyboard focus.\"},{\"key\":\"pane.dimAmount\",\"type\":\"double\",\"min\":0,\"max\":0.6,\"default\":0.2,\"live\":true,\"description\":\"How far an inactive pane recedes.\"},{\"key\":\"pane.material\",\"type\":\"enum\",\"values\":[\"glass\",\"paper\"],\"default\":\"glass\",\"live\":true,\"description\":\"Draw pane paper as glass or opaque paper.\"},{\"key\":\"pane.headerControls\",\"type\":\"enum\",\"values\":[\"focused\",\"always\"],\"default\":\"focused\",\"live\":true,\"description\":\"When a pane shows its header controls.\"},{\"key\":\"pane.spacing\",\"type\":\"enum\",\"values\":[\"comfortable\",\"compact\"],\"default\":\"comfortable\",\"live\":true,\"description\":\"Space between pane cards.\"},{\"key\":\"window.tintWithTheme\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Tint window and Settings chrome with the active terminal theme.\"},{\"key\":\"terminal.cursor.color\",\"type\":\"enum\",\"values\":[\"text\",\"accent\"],\"default\":\"text\",\"live\":true,\"description\":\"Terminal cursor colour.\"},{\"key\":\"terminal.cursor.style\",\"type\":\"enum\",\"values\":[\"block\",\"bar\",\"underline\"],\"default\":\"block\",\"live\":true,\"description\":\"Cursor shape.\"},{\"key\":\"terminal.cursor.blink\",\"type\":\"enum\",\"values\":[\"off\",\"slow\",\"normal\",\"fast\"],\"default\":\"normal\",\"live\":true,\"description\":\"Cursor blink speed.\"},{\"key\":\"terminal.cursor.forceStyle\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Draw the chosen cursor shape even when a program asks for another.\"},{\"key\":\"terminal.colors.minimumContrast\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Lift terminal text that fails the readable-contrast floor.\"},{\"key\":\"terminal.colors.displayP3\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Interpret colours in Display P3 instead of sRGB.\"},{\"key\":\"terminal.mouse.hideWhileTyping\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Hide the pointer while typing until the mouse moves.\"},{\"key\":\"ssh.agent\",\"type\":\"enum\",\"values\":[\"system\",\"none\",\"custom\"],\"default\":\"system\",\"live\":true,\"description\":\"How ssh finds keys.\"},{\"key\":\"ssh.agentSocket\",\"type\":\"string\",\"default\":\"\",\"live\":true,\"description\":\"An absolute socket path used when ssh.agent is custom.\"},{\"key\":\"developer.mode\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Show diagnostics in Settings > Developer.\"},{\"key\":\"notifications.position\",\"type\":\"enum\",\"values\":[\"top-left\",\"top-centre\",\"top-right\",\"bottom-left\",\"bottom-centre\",\"bottom-right\"],\"default\":\"bottom-right\",\"live\":true,\"description\":\"Where an in-app toast sits.\"},{\"key\":\"notifications.system\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Master switch for system notifications.\"},{\"key\":\"notifications.badge\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Master switch for dock badges.\"},{\"key\":\"notifications.sound\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Master switch for sounds.\"},{\"key\":\"notifications.volume\",\"type\":\"int\",\"min\":0,\"max\":100,\"default\":70,\"live\":true,\"description\":\"Sound volume from 0 through 100.\"},{\"key\":\"notifications.working.system\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Working state: system notification.\"},{\"key\":\"notifications.working.badge\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Working state: dock badge.\"},{\"key\":\"notifications.working.sound\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Working state: sound.\"},{\"key\":\"notifications.working.soundName\",\"type\":\"string\",\"default\":\"Glass\",\"live\":true,\"description\":\"Working state: sound name.\"},{\"key\":\"notifications.failed.system\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Failed state: system notification.\"},{\"key\":\"notifications.failed.badge\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Failed state: dock badge.\"},{\"key\":\"notifications.failed.sound\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Failed state: sound.\"},{\"key\":\"notifications.failed.soundName\",\"type\":\"string\",\"default\":\"Glass\",\"live\":true,\"description\":\"Failed state: sound name.\"},{\"key\":\"notifications.done.system\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Done state: system notification.\"},{\"key\":\"notifications.done.badge\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Done state: dock badge.\"},{\"key\":\"notifications.done.sound\",\"type\":\"bool\",\"default\":false,\"live\":true,\"description\":\"Done state: sound.\"},{\"key\":\"notifications.done.soundName\",\"type\":\"string\",\"default\":\"Glass\",\"live\":true,\"description\":\"Done state: sound name.\"},{\"key\":\"browser.openLinks\",\"type\":\"enum\",\"values\":[\"loopback\",\"all\"],\"default\":\"loopback\",\"live\":true,\"description\":\"Which web links open in a browser pane: loopback or all.\"},{\"key\":\"agent.endpoint\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Serve the app endpoint on app.sock while the app runs.\",\"personOnly\":true},{\"key\":\"agents.autoSetup\",\"type\":\"bool\",\"default\":true,\"live\":true,\"description\":\"Set up installed agents automatically when daVinci starts.\"},{\"key\":\"agents.claude.command\",\"type\":\"string\",\"default\":\"claude {task}\",\"live\":true,\"description\":\"Command used for the claude agent; {task} is shell-quoted.\"},{\"key\":\"agents.codex.command\",\"type\":\"string\",\"default\":\"codex {task}\",\"live\":true,\"description\":\"Command used for the codex agent; {task} is shell-quoted.\"},{\"key\":\"agents.opencode.command\",\"type\":\"string\",\"default\":\"opencode --prompt {task}\",\"live\":true,\"description\":\"Command used for the opencode agent; {task} is shell-quoted.\"}]";

pub const Options = struct {
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    /// A ready app connection for tests. Null connects when the app runs.
    app: ?*app_endpoint.AppConnection = null,
    /// Skip connecting to the app; tests use this to exercise the file path.
    no_app: bool = false,
    /// Override the state directory for the config file.
    state_dir: ?[]const u8 = null,
    /// A daemon connector for tests. Null uses the CLI's own daemon socket.
    connector: ?connection.Connector = null,
};

const Context = struct {
    allocator: std.mem.Allocator,
    options: Options,
    json: bool = false,
};

/// Runs one command. `argv` starts with the command name, e.g. `state` or
/// `config`.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    if (argv.len == 0) {
        printError(options.err, "missing command");
        return exit_usage;
    }
    const command = argv[0];
    const rest = argv[1..];
    if (std.mem.eql(u8, command, "state")) return execState(allocator, rest, options);
    if (std.mem.eql(u8, command, "actions")) return execActions(allocator, rest, options);
    if (std.mem.eql(u8, command, "action")) return execAction(allocator, rest, options);
    if (std.mem.eql(u8, command, "config")) return execConfig(allocator, rest, options);
    if (std.mem.eql(u8, command, "machine")) return execMachine(allocator, rest, options);
    printError(options.err, "unknown agent command");
    return exit_usage;
}

const AppHandle = struct {
    provided: ?*app_endpoint.AppConnection = null,
    owned: ?app_endpoint.AppConnection = null,
    failure: ?app_endpoint.Error = null,

    fn conn(self: *AppHandle) ?*app_endpoint.AppConnection {
        if (self.provided) |provided| return provided;
        if (self.owned) |*owned| return owned;
        return null;
    }

    fn deinit(self: *AppHandle) void {
        if (self.owned) |*owned_conn| owned_conn.deinit();
    }
};

fn acquireApp(allocator: std.mem.Allocator, options: Options) AppHandle {
    if (options.app) |provided| return .{ .provided = provided };
    if (options.no_app) return .{};
    const conn = app_endpoint.connect(allocator) catch |failure| {
        if (failure == error.AppNotRunning) return .{};
        return .{ .failure = failure };
    };
    return .{ .owned = conn };
}

fn reportAppFailure(ctx: *Context, failure: app_endpoint.Error, code: []const u8, message: []const u8) u8 {
    const shown_code = if (code.len != 0) code else @errorName(failure);
    const shown_message = if (message.len != 0) message else appErrorMessage(failure);
    ctx.options.err.print("davinci: {s}: {s}\n", .{ shown_code, shown_message }) catch {};
    return exitForApp(failure, code);
}

fn appErrorMessage(failure: app_endpoint.Error) []const u8 {
    return switch (failure) {
        error.AppNotRunning => "the app is not running",
        error.AppNotReady => "the app is still launching",
        error.Denied => "the call was denied",
        error.NotFound => "the target was not found",
        error.InvalidParams => "invalid parameters",
        error.UnknownMethod => "the app does not know that method",
        error.Timeout => "timed out waiting for the app",
        error.EndOfStream => "the app closed the connection",
        error.Connect => "could not connect to the app",
        error.Handshake => "the app rejected the handshake",
        error.Protocol => "the app sent an invalid reply",
        error.Read => "could not read from the app",
        error.Write => "could not write to the app",
        error.CallFailed => "the app returned an error",
        error.OutOfMemory => "out of memory",
    };
}

fn exitForApp(failure: app_endpoint.Error, code: []const u8) u8 {
    if (std.mem.eql(u8, code, "app_not_running") or std.mem.eql(u8, code, "not_found")) return exit_not_found;
    if (std.mem.eql(u8, code, "timeout") or std.mem.eql(u8, code, "Timeout")) return exit_timeout;
    if (std.mem.eql(u8, code, "invalid_params") or std.mem.eql(u8, code, "invalid_request") or
        std.mem.eql(u8, code, "unknown_method")) return exit_usage;
    return switch (failure) {
        error.AppNotRunning, error.NotFound => exit_not_found,
        error.Timeout => exit_timeout,
        error.InvalidParams, error.UnknownMethod => exit_usage,
        else => exit_error,
    };
}

fn printError(writer: *std.Io.Writer, message: []const u8) void {
    writer.print("davinci: {s}\n", .{message}) catch {};
}

fn parseJsonValue(allocator: std.mem.Allocator, text: []const u8) ?std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch null;
}

fn parseSchema(allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
    return std.json.parseFromSlice(std.json.Value, allocator, embedded_schema_json, .{
        .parse_numbers = false,
    });
}

fn schemaObject(allocator: std.mem.Allocator) !std.json.Parsed(std.json.Value) {
    return parseJsonValue(allocator, embedded_schema_json) orelse error.InvalidSchema;
}

fn findSchemaEntry(schema: std.json.Value, key: []const u8) ?std.json.ObjectMap {
    if (schema != .array) return null;
    for (schema.array.items) |entry| {
        if (entry != .object) continue;
        const key_value = entry.object.get("key") orelse continue;
        if (key_value == .string and std.mem.eql(u8, key_value.string, key)) return entry.object;
    }
    return null;
}

fn execState(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    for (argv) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            ctx.json = true;
        } else {
            printError(options.err, "state accepts only --json");
            return exit_usage;
        }
    }

    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(&ctx, failure, "", "");
    const conn = handle.conn() orelse return reportAppFailure(&ctx, error.AppNotRunning, "app_not_running", "the app is not running");

    const result = conn.call("app.state", "{}") catch |failure|
        return reportAppFailure(&ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
    defer allocator.free(result);

    if (ctx.json) {
        options.out.writeAll(result) catch {};
        options.out.writeAll("\n") catch {};
        return exit_ok;
    }

    const parsed = parseJsonValue(allocator, result) orelse return protocolError(&ctx);
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return protocolError(&ctx),
    };

    if (object.get("appearance")) |appearance| {
        if (appearance == .string) {
            const font_size = object.get("font_size") orelse std.json.Value{ .integer = 0 };
            options.out.print("appearance {s}, font size ", .{appearance.string}) catch {};
            writeNumber(options.out, font_size);
            options.out.writeAll("\n") catch {};
        }
    }
    if (object.get("open_ui")) |open_ui| {
        if (open_ui == .string and open_ui.string.len != 0) {
            options.out.print("ui {s}\n", .{open_ui.string}) catch {};
        }
    }
    if (object.get("windows")) |windows| {
        if (windows == .array) {
            for (windows.array.items) |window| writeWindow(&ctx, window);
        }
    }
    if (object.get("focused_pane")) |focused| {
        if (focused == .string) options.out.print("focused {s}\n", .{focused.string}) catch {};
    }
    return exit_ok;
}

fn writeWindow(ctx: *Context, window: std.json.Value) void {
    if (window != .object) return;
    const object = window.object;
    const window_id = stringField(object, "window_id") orelse "";
    const title = stringField(object, "title") orelse "";
    ctx.options.out.print("window {s} {s}\n", .{ shortId(window_id), title }) catch {};
    const tabs = object.get("tabs") orelse return;
    if (tabs != .array) return;
    for (tabs.array.items) |tab| {
        if (tab != .object) continue;
        const tab_object = tab.object;
        const tab_id = stringField(tab_object, "tab_id") orelse "";
        const tab_title = stringField(tab_object, "title") orelse "";
        ctx.options.out.print("  tab {s} {s}\n", .{ shortId(tab_id), tab_title }) catch {};
        const panes = tab_object.get("panes") orelse continue;
        if (panes != .array) continue;
        for (panes.array.items) |pane| {
            if (pane != .object) continue;
            const pane_object = pane.object;
            const pane_id = stringField(pane_object, "pane_id") orelse "";
            const kind = stringField(pane_object, "kind") orelse "terminal";
            const pane_title = stringField(pane_object, "title") orelse "";
            const program = stringField(pane_object, "program") orelse "";
            const focused = if (pane_object.get("focused")) |value| value == .bool and value.bool else false;
            ctx.options.out.print("    pane {s} {s} {s} {s}{s}", .{
                shortId(pane_id),
                kind,
                program,
                pane_title,
                if (focused) " *" else "",
            }) catch {};
            if (stringField(pane_object, "cwd")) |cwd| {
                ctx.options.out.print(" ({s})", .{cwd}) catch {};
            }
            ctx.options.out.writeAll("\n") catch {};
        }
    }
}

fn execActions(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    var group: ?[]const u8 = null;
    var query: ?[]const u8 = null;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            ctx.json = true;
        } else if (std.mem.eql(u8, token, "--group")) {
            index += 1;
            if (index >= argv.len) return missingValue(&ctx, "--group");
            group = argv[index];
        } else if (std.mem.eql(u8, token, "--query")) {
            index += 1;
            if (index >= argv.len) return missingValue(&ctx, "--query");
            query = argv[index];
        } else {
            printError(options.err, "actions accepts --group, --query and --json");
            return exit_usage;
        }
    }

    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(&ctx, failure, "", "");
    const conn = handle.conn() orelse return reportAppFailure(&ctx, error.AppNotRunning, "app_not_running", "the app is not running");

    const Params = struct { group: ?[]const u8 = null, query: ?[]const u8 = null };
    const params = std.json.Stringify.valueAlloc(allocator, Params{ .group = group, .query = query }, .{
        .emit_null_optional_fields = false,
    }) catch return outOfMemory(&ctx);
    defer allocator.free(params);

    const result = conn.call("actions.list", params) catch |failure|
        return reportAppFailure(&ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
    defer allocator.free(result);

    if (ctx.json) {
        options.out.writeAll(result) catch {};
        options.out.writeAll("\n") catch {};
        return exit_ok;
    }

    const parsed = parseJsonValue(allocator, result) orelse return protocolError(&ctx);
    defer parsed.deinit();
    if (parsed.value != .object) return protocolError(&ctx);
    const actions = parsed.value.object.get("actions") orelse return protocolError(&ctx);
    if (actions != .array) return protocolError(&ctx);
    for (actions.array.items) |action| {
        if (action != .object) continue;
        const object = action.object;
        const id = stringField(object, "id") orelse "";
        const title = stringField(object, "title") orelse "";
        const action_group = stringField(object, "group") orelse "";
        const available = if (object.get("available")) |value| value == .bool and value.bool else true;
        const shortcut = stringField(object, "shortcut") orelse "";
        options.out.print("{s}\t{s}\t{s}\t{s}{s}\n", .{
            id,
            title,
            action_group,
            shortcut,
            if (available) "" else " (unavailable)",
        }) catch {};
    }
    return exit_ok;
}

fn execAction(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    var action_id: ?[]const u8 = null;
    var pane: ?[]const u8 = null;
    var param_pairs: std.ArrayList([]const u8) = .empty;
    defer param_pairs.deinit(allocator);

    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            ctx.json = true;
        } else if (std.mem.eql(u8, token, "--pane")) {
            index += 1;
            if (index >= argv.len) return missingValue(&ctx, "--pane");
            pane = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            printError(options.err, "unknown option for action");
            return exit_usage;
        } else if (action_id == null) {
            action_id = token;
        } else if (std.mem.indexOfScalar(u8, token, '=') != null) {
            param_pairs.append(allocator, token) catch return outOfMemory(&ctx);
        } else {
            printError(options.err, "action parameters use k=v");
            return exit_usage;
        }
    }
    const id = action_id orelse {
        printError(options.err, "action needs an action id");
        return exit_usage;
    };

    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(&ctx, failure, "", "");
    const conn = handle.conn() orelse return reportAppFailure(&ctx, error.AppNotRunning, "app_not_running", "the app is not running");

    var params_object: std.json.ObjectMap = .empty;
    defer params_object.deinit(allocator);
    for (param_pairs.items) |pair| {
        const equals = std.mem.indexOfScalar(u8, pair, '=').?;
        const key = pair[0..equals];
        const raw = pair[equals + 1 ..];
        if (key.len == 0) {
            printError(options.err, "action parameter needs a name");
            return exit_usage;
        }
        if (parseJsonValue(allocator, raw)) |parsed| {
            defer parsed.deinit();
            params_object.put(allocator, key, parsed.value) catch return outOfMemory(&ctx);
        } else {
            params_object.put(allocator, key, .{ .string = raw }) catch return outOfMemory(&ctx);
        }
    }

    const Params = struct {
        action: []const u8,
        pane: ?[]const u8 = null,
        params: ?std.json.Value = null,
    };
    const params = std.json.Stringify.valueAlloc(allocator, Params{
        .action = id,
        .pane = pane,
        .params = if (params_object.count() == 0) null else .{ .object = params_object },
    }, .{ .emit_null_optional_fields = false }) catch return outOfMemory(&ctx);
    defer allocator.free(params);

    const result = conn.call("actions.invoke", params) catch |failure|
        return reportAppFailure(&ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
    defer allocator.free(result);

    if (ctx.json) {
        options.out.writeAll(result) catch {};
        options.out.writeAll("\n") catch {};
        return exit_ok;
    }
    options.out.print("ran {s}\n", .{id}) catch {};
    if (parseJsonValue(allocator, result)) |parsed| {
        defer parsed.deinit();
        if (parsed.value == .object) {
            if (stringField(parsed.value.object, "focused_pane")) |focused| {
                options.out.print("focused {s}\n", .{focused}) catch {};
            }
        }
    }
    return exit_ok;
}

fn execConfig(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);
    for (argv) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            ctx.json = true;
        } else {
            tokens.append(allocator, token) catch return outOfMemory(&ctx);
        }
    }
    if (tokens.items.len == 0) {
        printError(options.err, "config needs schema, get, set or undo");
        return exit_usage;
    }
    const sub = tokens.items[0];
    const rest = tokens.items[1..];

    if (std.mem.eql(u8, sub, "schema")) {
        if (rest.len != 0) {
            printError(options.err, "config schema takes no arguments");
            return exit_usage;
        }
        return configSchema(&ctx, rest);
    }
    if (std.mem.eql(u8, sub, "get")) {
        if (rest.len > 1) {
            printError(options.err, "config get takes at most one key");
            return exit_usage;
        }
        return configGet(&ctx, rest);
    }
    if (std.mem.eql(u8, sub, "set")) {
        if (rest.len != 2) {
            printError(options.err, "config set needs a key and a value");
            return exit_usage;
        }
        return configSet(&ctx, rest[0], rest[1]);
    }
    if (std.mem.eql(u8, sub, "undo")) {
        if (rest.len != 0) {
            printError(options.err, "config undo takes no arguments");
            return exit_usage;
        }
        return configUndo(&ctx);
    }
    printError(options.err, "config needs schema, get, set or undo");
    return exit_usage;
}

fn configSchema(ctx: *Context, rest: []const []const u8) u8 {
    _ = rest;
    var handle = acquireApp(ctx.allocator, ctx.options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(ctx, failure, "", "");
    if (handle.conn()) |conn| {
        const result = conn.call("config.schema", "{}") catch |failure|
            return reportAppFailure(ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
        defer ctx.allocator.free(result);
        if (ctx.json) {
            ctx.options.out.writeAll(result) catch {};
            ctx.options.out.writeAll("\n") catch {};
            return exit_ok;
        }
        return printSchemaHuman(ctx, result);
    }

    if (ctx.json) {
        ctx.options.out.writeAll(embedded_schema_json) catch {};
        ctx.options.out.writeAll("\n") catch {};
        return exit_ok;
    }
    return printSchemaHuman(ctx, embedded_schema_json);
}

fn printSchemaHuman(ctx: *Context, json: []const u8) u8 {
    const parsed = parseJsonValue(ctx.allocator, json) orelse return protocolError(ctx);
    defer parsed.deinit();
    if (parsed.value != .object) return protocolError(ctx);
    const keys = parsed.value.object.get("keys") orelse return protocolError(ctx);
    if (keys != .array) return protocolError(ctx);
    for (keys.array.items) |entry| {
        if (entry != .object) continue;
        const object = entry.object;
        const key = stringField(object, "key") orelse "";
        const kind = stringField(object, "type") orelse "";
        var default_owned: ?[]u8 = null;
        defer if (default_owned) |text| ctx.allocator.free(text);
        if (object.get("default")) |value| default_owned = valueText(ctx.allocator, value) catch null;
        const default_text = default_owned orelse "";
        const description = stringField(object, "description") orelse "";
        ctx.options.out.print("{s}\t{s}\t{s}\t{s}\n", .{ key, kind, default_text, description }) catch {};
    }
    return exit_ok;
}

fn configGet(ctx: *Context, rest: []const []const u8) u8 {
    const key: ?[]const u8 = if (rest.len == 1) rest[0] else null;

    var handle = acquireApp(ctx.allocator, ctx.options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(ctx, failure, "", "");
    if (handle.conn()) |conn| {
        const Params = struct { keys: ?[]const []const u8 = null };
        const params = std.json.Stringify.valueAlloc(ctx.allocator, Params{
            .keys = if (key) |value| &.{value} else null,
        }, .{ .emit_null_optional_fields = false }) catch return outOfMemory(ctx);
        defer ctx.allocator.free(params);
        const result = conn.call("config.get", params) catch |failure|
            return reportAppFailure(ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
        defer ctx.allocator.free(result);
        if (ctx.json) {
            ctx.options.out.writeAll(result) catch {};
            ctx.options.out.writeAll("\n") catch {};
            return exit_ok;
        }
        return printValuesHuman(ctx, result, key);
    }

    return configGetFile(ctx, key);
}

fn printValuesHuman(ctx: *Context, json: []const u8, only: ?[]const u8) u8 {
    const parsed = parseJsonValue(ctx.allocator, json) orelse return protocolError(ctx);
    defer parsed.deinit();
    if (parsed.value != .object) return protocolError(ctx);
    const values = parsed.value.object.get("values") orelse return protocolError(ctx);
    if (values != .object) return protocolError(ctx);
    if (only) |wanted| {
        if (values.object.get(wanted)) |value| {
            const text = valueText(ctx.allocator, value) catch return outOfMemory(ctx);
            defer ctx.allocator.free(text);
            ctx.options.out.print("{s} = {s}\n", .{ wanted, text }) catch {};
            return exit_ok;
        }
        printError(ctx.options.err, "unknown setting");
        return exit_usage;
    }
    var iterator = values.object.iterator();
    while (iterator.next()) |entry| {
        const text = valueText(ctx.allocator, entry.value_ptr.*) catch return outOfMemory(ctx);
        defer ctx.allocator.free(text);
        ctx.options.out.print("{s} = {s}\n", .{ entry.key_ptr.*, text }) catch {};
    }
    return exit_ok;
}

fn configSet(ctx: *Context, key: []const u8, raw_value: []const u8) u8 {
    const schema_parsed = schemaObject(ctx.allocator) catch return outOfMemory(ctx);
    defer schema_parsed.deinit();
    const entry = findSchemaEntry(schema_parsed.value, key) orelse {
        printError(ctx.options.err, "unknown setting");
        return exit_usage;
    };
    var converted = convertValue(ctx, entry, raw_value) catch |failure| {
        printError(ctx.options.err, @errorName(failure));
        return exit_usage;
    };
    defer converted.deinit(ctx.allocator);

    var handle = acquireApp(ctx.allocator, ctx.options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(ctx, failure, "", "");
    if (handle.conn()) |conn| {
        const Params = struct { key: []const u8, value: std.json.Value };
        const params = std.json.Stringify.valueAlloc(ctx.allocator, Params{
            .key = key,
            .value = converted.value,
        }, .{}) catch return outOfMemory(ctx);
        defer ctx.allocator.free(params);
        const result = conn.call("config.set", params) catch |failure|
            return reportAppFailure(ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
        defer ctx.allocator.free(result);
        if (ctx.json) {
            ctx.options.out.writeAll(result) catch {};
            ctx.options.out.writeAll("\n") catch {};
            return exit_ok;
        }
        ctx.options.out.print("{s} = {s}\n", .{ key, converted.toml }) catch {};
        return exit_ok;
    }

    return configSetFile(ctx, key, converted.value, converted.toml);
}

const Converted = struct {
    value: std.json.Value,
    toml: []u8,

    fn deinit(self: *Converted, allocator: std.mem.Allocator) void {
        allocator.free(self.toml);
        if (self.value == .string) allocator.free(self.value.string);
    }
};

fn convertValue(ctx: *Context, entry: std.json.ObjectMap, raw: []const u8) !Converted {
    const kind = stringField(entry, "type") orelse return error.InvalidSchema;
    if (std.mem.eql(u8, kind, "bool")) {
        if (std.mem.eql(u8, raw, "true")) {
            return .{ .value = .{ .bool = true }, .toml = try ctx.allocator.dupe(u8, "true") };
        }
        if (std.mem.eql(u8, raw, "false")) {
            return .{ .value = .{ .bool = false }, .toml = try ctx.allocator.dupe(u8, "false") };
        }
        return error.InvalidValue;
    }
    if (std.mem.eql(u8, kind, "int")) {
        const number = std.fmt.parseInt(i64, raw, 10) catch return error.InvalidValue;
        try checkRange(entry, @floatFromInt(number));
        return .{
            .value = .{ .integer = number },
            .toml = try std.fmt.allocPrint(ctx.allocator, "{d}", .{number}),
        };
    }
    if (std.mem.eql(u8, kind, "double")) {
        const number = std.fmt.parseFloat(f64, raw) catch return error.InvalidValue;
        if (!std.math.isFinite(number)) return error.InvalidValue;
        try checkRange(entry, number);
        return .{
            .value = .{ .float = number },
            .toml = try std.fmt.allocPrint(ctx.allocator, "{d}", .{number}),
        };
    }
    if (std.mem.eql(u8, kind, "enum")) {
        const values = entry.get("values") orelse return error.InvalidSchema;
        if (values != .array) return error.InvalidSchema;
        var found = false;
        for (values.array.items) |item| {
            if (item == .string and std.mem.eql(u8, item.string, raw)) found = true;
        }
        if (!found) return error.InvalidValue;
        return .{
            .value = .{ .string = try ctx.allocator.dupe(u8, raw) },
            .toml = try quoteToml(ctx.allocator, raw),
        };
    }
    if (std.mem.eql(u8, kind, "string")) {
        if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.InvalidValue;
        return .{
            .value = .{ .string = try ctx.allocator.dupe(u8, raw) },
            .toml = try quoteToml(ctx.allocator, raw),
        };
    }
    return error.InvalidSchema;
}

fn checkRange(entry: std.json.ObjectMap, number: f64) !void {
    if (entry.get("min")) |min_value| {
        const min = numberValue(min_value) orelse return error.InvalidSchema;
        if (number < min) return error.InvalidValue;
    }
    if (entry.get("max")) |max_value| {
        const max = numberValue(max_value) orelse return error.InvalidSchema;
        if (number > max) return error.InvalidValue;
    }
}

fn configSetFile(ctx: *Context, key: []const u8, value: std.json.Value, toml: []const u8) u8 {
    const dir = stateDir(ctx.allocator, ctx.options) catch return outOfMemory(ctx);
    defer ctx.allocator.free(dir);
    const path = std.fs.path.join(ctx.allocator, &.{ dir, "config.toml" }) catch return outOfMemory(ctx);
    defer ctx.allocator.free(path);

    const text = readFileAlloc(ctx.allocator, ctx.options.io, path) catch |failure| {
        printError(ctx.options.err, @errorName(failure));
        return exit_error;
    };
    defer if (text) |bytes| ctx.allocator.free(bytes);
    const current = text orelse "";
    const previous = effectiveValue(ctx.allocator, current, key) catch return outOfMemory(ctx);
    defer ctx.allocator.free(previous);

    const patched = patchConfigText(ctx.allocator, current, key, toml) catch return outOfMemory(ctx);
    defer ctx.allocator.free(patched);
    writeConfigFile(ctx.allocator, ctx.options.io, dir, path, patched) catch |failure| {
        printError(ctx.options.err, @errorName(failure));
        return exit_error;
    };

    const previous_value = parseTomlValue(ctx.allocator, previous) catch std.json.Value{ .string = previous };
    defer freeValue(ctx.allocator, previous_value);

    const undo_path = std.fs.path.join(ctx.allocator, &.{ dir, "config.undo.json" }) catch return outOfMemory(ctx);
    defer ctx.allocator.free(undo_path);
    const Undo = struct { key: []const u8, value: std.json.Value };
    const undo_json = std.json.Stringify.valueAlloc(ctx.allocator, Undo{ .key = key, .value = previous_value }, .{}) catch
        return outOfMemory(ctx);
    defer ctx.allocator.free(undo_json);
    writeConfigFile(ctx.allocator, ctx.options.io, dir, undo_path, undo_json) catch {};

    if (ctx.json) {
        const Result = struct { key: []const u8, value: std.json.Value, previous: std.json.Value, applied: bool };
        const json = std.json.Stringify.valueAlloc(ctx.allocator, Result{
            .key = key,
            .value = value,
            .previous = previous_value,
            .applied = true,
        }, .{}) catch return outOfMemory(ctx);
        defer ctx.allocator.free(json);
        ctx.options.out.writeAll(json) catch {};
        ctx.options.out.writeAll("\n") catch {};
    } else {
        ctx.options.out.print("{s} = {s}\n", .{ key, toml }) catch {};
    }
    return exit_ok;
}

fn configUndo(ctx: *Context) u8 {
    var handle = acquireApp(ctx.allocator, ctx.options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(ctx, failure, "", "");
    if (handle.conn()) |conn| {
        const result = conn.call("config.undo", "{}") catch |failure|
            return reportAppFailure(ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
        defer ctx.allocator.free(result);
        if (ctx.json) {
            ctx.options.out.writeAll(result) catch {};
            ctx.options.out.writeAll("\n") catch {};
            return exit_ok;
        }
        if (parseJsonValue(ctx.allocator, result)) |parsed| {
            defer parsed.deinit();
            if (parsed.value == .object) {
                const key = stringField(parsed.value.object, "key") orelse "";
                if (parsed.value.object.get("value")) |value| {
                    var text: ?[]u8 = null;
                    defer if (text) |owned| ctx.allocator.free(owned);
                    text = valueText(ctx.allocator, value) catch null;
                    ctx.options.out.print("{s} = {s}\n", .{ key, text orelse "" }) catch {};
                }
            }
        }
        return exit_ok;
    }

    const dir = stateDir(ctx.allocator, ctx.options) catch return outOfMemory(ctx);
    defer ctx.allocator.free(dir);
    const undo_path = std.fs.path.join(ctx.allocator, &.{ dir, "config.undo.json" }) catch return outOfMemory(ctx);
    defer ctx.allocator.free(undo_path);
    const undo_text = readFileAlloc(ctx.allocator, ctx.options.io, undo_path) catch null;
    defer if (undo_text) |bytes| ctx.allocator.free(bytes);
    const undo_json = undo_text orelse {
        printError(ctx.options.err, "nothing to undo");
        return exit_error;
    };
    const parsed = parseJsonValue(ctx.allocator, undo_json) orelse {
        printError(ctx.options.err, "the undo record is invalid");
        return exit_error;
    };
    defer parsed.deinit();
    if (parsed.value != .object) {
        printError(ctx.options.err, "the undo record is invalid");
        return exit_error;
    }
    const key = stringField(parsed.value.object, "key") orelse {
        printError(ctx.options.err, "the undo record is invalid");
        return exit_error;
    };
    const value = parsed.value.object.get("value") orelse {
        printError(ctx.options.err, "the undo record is invalid");
        return exit_error;
    };

    const schema_parsed = schemaObject(ctx.allocator) catch return outOfMemory(ctx);
    defer schema_parsed.deinit();
    const entry = findSchemaEntry(schema_parsed.value, key) orelse {
        printError(ctx.options.err, "the undo record names an unknown setting");
        return exit_error;
    };
    const rendered = renderToml(ctx.allocator, entry, value) catch {
        printError(ctx.options.err, "the undo record is invalid");
        return exit_error;
    };
    defer ctx.allocator.free(rendered);

    const path = std.fs.path.join(ctx.allocator, &.{ dir, "config.toml" }) catch return outOfMemory(ctx);
    defer ctx.allocator.free(path);
    const text = readFileAlloc(ctx.allocator, ctx.options.io, path) catch null;
    defer if (text) |bytes| ctx.allocator.free(bytes);
    const patched = patchConfigText(ctx.allocator, text orelse "", key, rendered) catch return outOfMemory(ctx);
    defer ctx.allocator.free(patched);
    writeConfigFile(ctx.allocator, ctx.options.io, dir, path, patched) catch |failure| {
        printError(ctx.options.err, @errorName(failure));
        return exit_error;
    };
    std.Io.Dir.cwd().deleteFile(ctx.options.io, undo_path) catch {};
    if (ctx.json) {
        const Result = struct { key: []const u8, value: std.json.Value };
        const json = std.json.Stringify.valueAlloc(ctx.allocator, Result{ .key = key, .value = value }, .{}) catch
            return outOfMemory(ctx);
        defer ctx.allocator.free(json);
        ctx.options.out.writeAll(json) catch {};
        ctx.options.out.writeAll("\n") catch {};
    } else {
        ctx.options.out.print("{s} = {s}\n", .{ key, rendered }) catch {};
    }
    return exit_ok;
}

fn configGetFile(ctx: *Context, only: ?[]const u8) u8 {
    const dir = stateDir(ctx.allocator, ctx.options) catch return outOfMemory(ctx);
    defer ctx.allocator.free(dir);
    const path = std.fs.path.join(ctx.allocator, &.{ dir, "config.toml" }) catch return outOfMemory(ctx);
    defer ctx.allocator.free(path);
    const text = readFileAlloc(ctx.allocator, ctx.options.io, path) catch null;
    defer if (text) |bytes| ctx.allocator.free(bytes);
    const current = text orelse "";

    const schema_parsed = schemaObject(ctx.allocator) catch return outOfMemory(ctx);
    defer schema_parsed.deinit();
    if (schema_parsed.value != .array) return protocolError(ctx);

    if (only) |wanted| {
        const entry = findSchemaEntry(schema_parsed.value, wanted) orelse {
            printError(ctx.options.err, "unknown setting");
            return exit_usage;
        };
        const value = effectiveJsonValue(ctx.allocator, current, entry) catch return outOfMemory(ctx);
        defer freeValue(ctx.allocator, value);
        if (ctx.json) {
            const Values = struct { values: std.json.Value };
            var map: std.json.ObjectMap = .empty;
            defer map.deinit(ctx.allocator);
            map.put(ctx.allocator, wanted, value) catch return outOfMemory(ctx);
            const json = std.json.Stringify.valueAlloc(ctx.allocator, Values{ .values = .{ .object = map } }, .{}) catch
                return outOfMemory(ctx);
            defer ctx.allocator.free(json);
            ctx.options.out.writeAll(json) catch {};
            ctx.options.out.writeAll("\n") catch {};
        } else {
            var rendered: ?[]u8 = null;
            defer if (rendered) |owned_text| ctx.allocator.free(owned_text);
            rendered = valueToml(ctx.allocator, entry, value) catch null;
            ctx.options.out.print("{s} = {s}\n", .{ wanted, rendered orelse "" }) catch {};
        }
        return exit_ok;
    }

    if (ctx.json) {
        var map: std.json.ObjectMap = .empty;
        defer map.deinit(ctx.allocator);
        for (schema_parsed.value.array.items) |entry| {
            if (entry != .object) continue;
            const key = stringField(entry.object, "key") orelse continue;
            const value = effectiveJsonValue(ctx.allocator, current, entry.object) catch return outOfMemory(ctx);
            map.put(ctx.allocator, key, value) catch {
                freeValue(ctx.allocator, value);
                return outOfMemory(ctx);
            };
        }
        const Values = struct { values: std.json.Value };
        const json = std.json.Stringify.valueAlloc(ctx.allocator, Values{ .values = .{ .object = map } }, .{}) catch
            return outOfMemory(ctx);
        defer ctx.allocator.free(json);
        ctx.options.out.writeAll(json) catch {};
        ctx.options.out.writeAll("\n") catch {};
        var value_iterator = map.iterator();
        while (value_iterator.next()) |map_entry| freeValue(ctx.allocator, map_entry.value_ptr.*);
        return exit_ok;
    }

    for (schema_parsed.value.array.items) |entry| {
        if (entry != .object) continue;
        const key = stringField(entry.object, "key") orelse continue;
        const value = effectiveJsonValue(ctx.allocator, current, entry.object) catch return outOfMemory(ctx);
        defer freeValue(ctx.allocator, value);
        var rendered: ?[]u8 = null;
        defer if (rendered) |owned_text| ctx.allocator.free(owned_text);
        rendered = valueToml(ctx.allocator, entry.object, value) catch null;
        ctx.options.out.print("{s} = {s}\n", .{ key, rendered orelse "" }) catch {};
    }
    return exit_ok;
}

fn effectiveJsonValue(allocator: std.mem.Allocator, text: []const u8, entry: std.json.ObjectMap) !std.json.Value {
    const key = stringField(entry, "key") orelse return error.InvalidSchema;
    if (findFileValue(text, key)) |raw| {
        return parseTomlValue(allocator, raw) catch .{ .string = try allocator.dupe(u8, raw) };
    }
    const default = entry.get("default") orelse return .null;
    return cloneValue(allocator, default);
}

fn cloneValue(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
    return switch (value) {
        .string => |text| .{ .string = try allocator.dupe(u8, text) },
        .number_string => |text| .{ .string = try allocator.dupe(u8, text) },
        else => value,
    };
}

fn freeValue(allocator: std.mem.Allocator, value: std.json.Value) void {
    switch (value) {
        .string => |text| allocator.free(text),
        else => {},
    }
}

fn effectiveValue(allocator: std.mem.Allocator, text: []const u8, key: []const u8) ![]u8 {
    if (findFileValue(text, key)) |raw| return allocator.dupe(u8, raw);
    const schema_parsed = try schemaObject(allocator);
    defer schema_parsed.deinit();
    const entry = findSchemaEntry(schema_parsed.value, key) orelse return allocator.dupe(u8, "");
    const value = entry.get("default") orelse return allocator.dupe(u8, "");
    return valueText(allocator, value);
}

fn renderToml(allocator: std.mem.Allocator, entry: std.json.ObjectMap, value: std.json.Value) ![]u8 {
    const kind = stringField(entry, "type") orelse return error.InvalidSchema;
    if (std.mem.eql(u8, kind, "bool")) {
        const flag = switch (value) {
            .bool => |flag| flag,
            else => return error.InvalidValue,
        };
        return allocator.dupe(u8, if (flag) "true" else "false");
    }
    if (std.mem.eql(u8, kind, "string") or std.mem.eql(u8, kind, "enum")) {
        const text = switch (value) {
            .string => |text| text,
            else => return error.InvalidValue,
        };
        return quoteToml(allocator, text);
    }
    return valueText(allocator, value);
}

fn valueToml(allocator: std.mem.Allocator, entry: std.json.ObjectMap, value: std.json.Value) ![]u8 {
    return renderToml(allocator, entry, value);
}

fn patchConfigText(allocator: std.mem.Allocator, text: []const u8, key: []const u8, rendered: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var body = text;
    const has_bom = std.mem.startsWith(u8, body, "\xEF\xBB\xBF");
    if (has_bom) body = body[3..];
    const had_trailing_newline = std.mem.endsWith(u8, body, "\n");
    if (had_trailing_newline) body = body[0 .. body.len - 1];

    var seen = false;
    var first = true;
    if (body.len != 0 or text.len == 0) {
        var lines = std.mem.splitScalar(u8, body, '\n');
        while (lines.next()) |line| {
            const replacement = if (lineKey(line)) |line_key|
                if (std.mem.eql(u8, line_key, key)) blk: {
                    seen = true;
                    break :blk try std.fmt.allocPrint(allocator, "{s}{s} = {s}", .{ leadingWhitespace(line), key, rendered });
                } else null
            else
                null;
            if (replacement) |new_line| {
                defer allocator.free(new_line);
                try appendLine(allocator, &out, &first, new_line);
            } else {
                try appendLine(allocator, &out, &first, line);
            }
        }
    }
    if (!seen) {
        const new_line = try std.fmt.allocPrint(allocator, "{s} = {s}", .{ key, rendered });
        defer allocator.free(new_line);
        try appendLine(allocator, &out, &first, new_line);
    }
    if (had_trailing_newline or out.items.len != 0) try out.append(allocator, '\n');
    if (has_bom) {
        var with_bom: std.ArrayList(u8) = .empty;
        errdefer with_bom.deinit(allocator);
        try with_bom.appendSlice(allocator, "\xEF\xBB\xBF");
        try with_bom.appendSlice(allocator, out.items);
        out.deinit(allocator);
        return with_bom.toOwnedSlice(allocator);
    }
    return out.toOwnedSlice(allocator);
}

fn appendLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), first: *bool, line: []const u8) !void {
    if (!first.*) try out.append(allocator, '\n');
    first.* = false;
    try out.appendSlice(allocator, line);
}

fn lineKey(line: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, line, " \t\r");
    if (trimmed.len == 0 or trimmed[0] == '#') return null;
    const equals = std.mem.indexOfScalar(u8, trimmed, '=') orelse return null;
    const key = std.mem.trim(u8, trimmed[0..equals], " \t");
    if (key.len == 0) return null;
    return key;
}

fn leadingWhitespace(line: []const u8) []const u8 {
    var end: usize = 0;
    while (end < line.len and (line[end] == ' ' or line[end] == '\t')) end += 1;
    return line[0..end];
}

fn findFileValue(text: []const u8, key: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const found_key = lineKey(line) orelse continue;
        if (!std.mem.eql(u8, found_key, key)) continue;
        const trimmed = std.mem.trim(u8, line, " \t\r");
        const equals = std.mem.indexOfScalar(u8, trimmed, '=').?;
        const value = std.mem.trim(u8, trimmed[equals + 1 ..], " \t");
        return stripComment(value);
    }
    return null;
}

fn stripComment(value: []const u8) []const u8 {
    var in_string = false;
    var escaped = false;
    for (value, 0..) |byte, index| {
        if (escaped) {
            escaped = false;
            continue;
        }
        if (in_string and byte == '\\') {
            escaped = true;
            continue;
        }
        if (byte == '"') {
            in_string = !in_string;
            continue;
        }
        if (!in_string and byte == '#') return std.mem.trim(u8, value[0..index], " \t");
    }
    return value;
}

fn parseTomlValue(allocator: std.mem.Allocator, raw: []const u8) !std.json.Value {
    const value = stripComment(std.mem.trim(u8, raw, " \t\r"));
    if (value.len == 0) return .{ .string = try allocator.dupe(u8, "") };
    if (std.mem.eql(u8, value, "true")) return .{ .bool = true };
    if (std.mem.eql(u8, value, "false")) return .{ .bool = false };
    if (value[0] == '"') {
        return .{ .string = try unquoteToml(allocator, value) };
    }
    if (std.fmt.parseInt(i64, value, 10)) |number| {
        return .{ .integer = number };
    } else |_| {}
    if (std.fmt.parseFloat(f64, value)) |number| {
        if (std.math.isFinite(number)) return .{ .float = number };
    } else |_| {}
    return .{ .string = try allocator.dupe(u8, value) };
}

fn unquoteToml(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    if (raw.len < 2 or raw[0] != '"' or raw[raw.len - 1] != '"') {
        return allocator.dupe(u8, raw);
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 1;
    while (index + 1 < raw.len) : (index += 1) {
        const byte = raw[index];
        if (byte == '\\' and index + 2 < raw.len) {
            index += 1;
            const next = raw[index];
            switch (next) {
                'n' => try out.append(allocator, '\n'),
                't' => try out.append(allocator, '\t'),
                '"' => try out.append(allocator, '"'),
                '\\' => try out.append(allocator, '\\'),
                else => {
                    try out.append(allocator, '\\');
                    try out.append(allocator, next);
                },
            }
        } else {
            try out.append(allocator, byte);
        }
    }
    return out.toOwnedSlice(allocator);
}

fn quoteToml(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (text) |byte| {
        switch (byte) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, byte),
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

fn stateDir(allocator: std.mem.Allocator, options: Options) ![]u8 {
    if (options.state_dir) |dir| return allocator.dupe(u8, dir);
    if (std.c.getenv("DAVINCI_STATE_DIR")) |value| {
        const text = std.mem.span(value);
        if (text.len != 0) return allocator.dupe(u8, text);
    }
    const home = std.c.getenv("HOME") orelse return error.NoHome;
    return std.fs.path.join(allocator, &.{ std.mem.span(home), "Library", "Application Support", "daVinci" });
}

pub fn configFilePath(allocator: std.mem.Allocator, io: std.Io, state_override: ?[]const u8) ![]u8 {
    const options: Options = .{
        .io = io,
        .out = undefined,
        .err = undefined,
        .state_dir = state_override,
    };
    const dir = try stateDir(allocator, options);
    defer allocator.free(dir);
    return std.fs.path.join(allocator, &.{ dir, "config.toml" });
}

fn readFileAlloc(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024)) catch |failure| switch (failure) {
        error.FileNotFound, error.NotDir => null,
        else => return failure,
    };
}

fn writeConfigFile(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, path: []const u8, bytes: []const u8) !void {
    std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    const temp_path = try std.fmt.allocPrint(allocator, "{s}.tmp.{d}.{d}", .{ path, std.c.getpid(), std.Io.Clock.real.now(io).toSeconds() });
    defer allocator.free(temp_path);
    const file = try std.Io.Dir.createFileAbsolute(io, temp_path, .{
        .truncate = true,
        .permissions = std.Io.File.Permissions.fromMode(0o600),
    });
    defer file.close(io);
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    try std.Io.Dir.renameAbsolute(temp_path, path, io);
}

fn stringField(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn numberValue(value: std.json.Value) ?f64 {
    return switch (value) {
        .integer => |number| @floatFromInt(number),
        .float => |number| number,
        .number_string => |text| std.fmt.parseFloat(f64, text) catch null,
        else => null,
    };
}

fn writeNumber(writer: *std.Io.Writer, value: std.json.Value) void {
    switch (value) {
        .integer => |number| writer.print("{d}", .{number}) catch {},
        .float => |number| writer.print("{d}", .{number}) catch {},
        .number_string => |text| writer.writeAll(text) catch {},
        else => writer.writeAll("0") catch {},
    }
}

fn valueText(allocator: std.mem.Allocator, value: std.json.Value) ![]u8 {
    return switch (value) {
        .string => |text| quoteToml(allocator, text),
        .bool => |flag| allocator.dupe(u8, if (flag) "true" else "false"),
        .integer => |number| std.fmt.allocPrint(allocator, "{d}", .{number}),
        .float => |number| std.fmt.allocPrint(allocator, "{d}", .{number}),
        .number_string => |text| allocator.dupe(u8, text),
        .null => allocator.dupe(u8, "null"),
        else => std.json.Stringify.valueAlloc(allocator, value, .{}),
    };
}

fn shortId(id: []const u8) []const u8 {
    return id[0..@min(id.len, 8)];
}

fn missingValue(ctx: *Context, flag: []const u8) u8 {
    ctx.options.err.print("davinci: {s} needs a value\n", .{flag}) catch {};
    return exit_usage;
}

fn outOfMemory(ctx: *Context) u8 {
    printError(ctx.options.err, "out of memory");
    return exit_error;
}

fn protocolError(ctx: *Context) u8 {
    printError(ctx.options.err, "the app returned an incomplete result");
    return exit_error;
}

var last_exit_code: u8 = exit_ok;

pub fn lastExitCode() u8 {
    return last_exit_code;
}

fn implicitIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

var runtime_io: ?std.Io = null;

pub fn setRuntimeIo(io: std.Io) void {
    runtime_io = io;
}

const Exec = *const fn (std.mem.Allocator, []const []const u8, Options) u8;

fn skeletonRun(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer, exec: Exec) !void {
    const io = runtime_io orelse implicitIo();
    var err_buffer: [4096]u8 = undefined;
    var err_writer = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    defer err_writer.interface.flush() catch {};
    const code = exec(allocator, args, .{ .io = io, .out = out, .err = &err_writer.interface });
    last_exit_code = code;
    if (code != exit_ok) return error.CommandFailed;
}

pub fn runState(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    return skeletonRun(allocator, args, out, execState);
}

pub fn runActions(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    return skeletonRun(allocator, args, out, execActions);
}

pub fn runAction(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    return skeletonRun(allocator, args, out, execAction);
}

pub fn runConfig(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    return skeletonRun(allocator, args, out, execConfig);
}

pub fn runMachine(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    return skeletonRun(allocator, args, out, execMachine);
}

fn execMachine(allocator: std.mem.Allocator, argv: []const []const u8, options: Options) u8 {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    var tokens: std.ArrayList([]const u8) = .empty;
    defer tokens.deinit(allocator);
    for (argv) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            ctx.json = true;
        } else {
            tokens.append(allocator, token) catch return outOfMemory(&ctx);
        }
    }
    if (tokens.items.len == 0) {
        printError(options.err, "machine needs list, add, remove, connect, disconnect or open");
        return exit_usage;
    }
    const sub = tokens.items[0];
    const rest = tokens.items[1..];
    const method: []const u8 = if (std.mem.eql(u8, sub, "list"))
        "machine.list"
    else if (std.mem.eql(u8, sub, "add"))
        "machine.add"
    else if (std.mem.eql(u8, sub, "remove"))
        "machine.remove"
    else if (std.mem.eql(u8, sub, "connect"))
        "machine.connect"
    else if (std.mem.eql(u8, sub, "disconnect"))
        "machine.disconnect"
    else if (std.mem.eql(u8, sub, "open"))
        "machine.open"
    else {
        printError(options.err, "machine needs list, add, remove, connect, disconnect or open");
        return exit_usage;
    };

    var map: std.json.ObjectMap = .empty;
    defer map.deinit(allocator);
    var positional: ?[]const u8 = null;
    var index: usize = 0;
    while (index < rest.len) : (index += 1) {
        const token = rest[index];
        const value_flag: ?[]const u8 = if (std.mem.eql(u8, token, "--host"))
            "host"
        else if (std.mem.eql(u8, token, "--machine-id"))
            "machine_id"
        else if (std.mem.eql(u8, token, "--address"))
            "address"
        else if (std.mem.eql(u8, token, "--user"))
            "user"
        else if (std.mem.eql(u8, token, "--port"))
            "port"
        else if (std.mem.eql(u8, token, "--identity"))
            "identity"
        else if (std.mem.eql(u8, token, "--kind"))
            "kind"
        else if (std.mem.eql(u8, token, "--direction"))
            "direction"
        else if (std.mem.eql(u8, token, "--cwd"))
            "cwd"
        else if (std.mem.eql(u8, token, "--command"))
            "command"
        else if (std.mem.eql(u8, token, "--title"))
            "title"
        else if (std.mem.eql(u8, token, "--target-pane"))
            "pane"
        else
            null;
        if (value_flag) |field| {
            index += 1;
            if (index >= rest.len) return missingValue(&ctx, token);
            map.put(allocator, field, .{ .string = rest[index] }) catch return outOfMemory(&ctx);
        } else if (std.mem.eql(u8, token, "--count")) {
            index += 1;
            if (index >= rest.len) return missingValue(&ctx, token);
            const count = std.fmt.parseInt(i64, rest[index], 10) catch {
                printError(options.err, "--count needs a whole number");
                return exit_usage;
            };
            map.put(allocator, "count", .{ .integer = count }) catch return outOfMemory(&ctx);
        } else if (std.mem.eql(u8, token, "--window")) {
            map.put(allocator, "kind", .{ .string = "window" }) catch return outOfMemory(&ctx);
        } else if (std.mem.eql(u8, token, "--tab")) {
            map.put(allocator, "kind", .{ .string = "tab" }) catch return outOfMemory(&ctx);
        } else if (std.mem.eql(u8, token, "--pane")) {
            map.put(allocator, "kind", .{ .string = "pane" }) catch return outOfMemory(&ctx);
        } else if (std.mem.startsWith(u8, token, "-")) {
            printError(options.err, "unknown option for machine");
            return exit_usage;
        } else if (positional == null) {
            positional = token;
        } else {
            printError(options.err, "unexpected argument for machine");
            return exit_usage;
        }
    }
    if (positional) |value| {
        const field = if (std.mem.eql(u8, sub, "add"))
            "host"
        else if (std.mem.eql(u8, sub, "remove"))
            "host"
        else if (std.mem.eql(u8, sub, "connect"))
            "host"
        else if (std.mem.eql(u8, sub, "disconnect"))
            "host"
        else if (std.mem.eql(u8, sub, "open"))
            "host"
        else
            "";
        if (field.len != 0 and map.get(field) == null) {
            map.put(allocator, field, .{ .string = value }) catch return outOfMemory(&ctx);
        }
    }
    if (std.mem.eql(u8, sub, "add") and map.get("host") == null and map.get("address") == null) {
        printError(options.err, "machine add needs a host or address");
        return exit_usage;
    }
    if ((std.mem.eql(u8, sub, "remove") or std.mem.eql(u8, sub, "connect") or
        std.mem.eql(u8, sub, "disconnect") or std.mem.eql(u8, sub, "open")) and
        map.get("host") == null and map.get("machine_id") == null)
    {
        printError(options.err, "machine needs a host or machine id");
        return exit_usage;
    }
    const params = std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = map }, .{}) catch
        return outOfMemory(&ctx);
    defer allocator.free(params);

    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    if (handle.failure) |failure| return reportAppFailure(&ctx, failure, "", "");
    const conn = handle.conn() orelse return reportAppFailure(&ctx, error.AppNotRunning, "app_not_running", "the app is not running");
    const result = conn.call(method, params) catch |failure|
        return reportAppFailure(&ctx, failure, conn.lastErrorCode(), conn.lastErrorMessage());
    defer allocator.free(result);
    if (ctx.json) {
        options.out.writeAll(result) catch {};
        options.out.writeAll("\n") catch {};
        return exit_ok;
    }
    const parsed = parseJsonValue(allocator, result) orelse return protocolError(&ctx);
    defer parsed.deinit();
    const object = switch (parsed.value) {
        .object => |value| value,
        else => return protocolError(&ctx),
    };
    if (std.mem.eql(u8, sub, "list")) {
        if (object.get("machines")) |machines| {
            if (machines == .array) {
                for (machines.array.items) |item| {
                    if (item != .object) continue;
                    const machine = item.object;
                    const id = stringField(machine, "id") orelse "";
                    const display = stringField(machine, "display_name") orelse "";
                    const state = stringField(machine, "state") orelse "";
                    const local = if (machine.get("local")) |flag| flag == .bool and flag.bool else false;
                    options.out.print("machine {s} {s} {s} {s}\n", .{
                        shortId(id),
                        display,
                        if (local) "local" else (stringField(machine, "host") orelse ""),
                        state,
                    }) catch {};
                }
            }
        }
        if (object.get("saved")) |saved| {
            if (saved == .array) {
                for (saved.array.items) |item| {
                    if (item != .object) continue;
                    const host = stringField(item.object, "host") orelse "";
                    options.out.print("saved {s}\n", .{host}) catch {};
                }
            }
        }
        return exit_ok;
    }
    if (std.mem.eql(u8, sub, "open")) {
        options.out.print("window {s} tab {s} pane {s}\n", .{
            shortId(stringField(object, "window_id") orelse ""),
            shortId(stringField(object, "tab_id") orelse ""),
            shortId(stringField(object, "pane_id") orelse ""),
        }) catch {};
        return exit_ok;
    }
    if (object.get("host")) |host| {
        if (host == .string) options.out.print("{s} {s}\n", .{ sub, host.string }) catch {};
    } else {
        options.out.writeAll(result) catch {};
        options.out.writeAll("\n") catch {};
    }
    return exit_ok;
}

pub const ToolReply = union(enum) {
    /// The tool's result, owned by the caller.
    json: []u8,
    /// The tool failed, and the reason is already on `options.err`.
    exit: u8,
};

/// Runs one of the tools behind `davinci mcp`, so a command does exactly what
/// an agent gets from the same tool. `arguments` is a JSON object.
pub fn runTool(allocator: std.mem.Allocator, tool: []const u8, arguments: []const u8, options: Options) ToolReply {
    var ctx: Context = .{ .allocator = allocator, .options = options };
    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    if (handle.failure) |failure| return .{ .exit = reportAppFailure(&ctx, failure, "", "") };

    const result = mcp_tools.call(.{
        .allocator = allocator,
        .io = options.io,
        .connector = options.connector,
        .app = handle.conn(),
    }, tool, arguments);
    if (!result.is_error) return .{ .json = result.json };
    defer allocator.free(result.json);

    const parsed = parseJsonValue(allocator, result.json) orelse return .{ .exit = protocolError(&ctx) };
    defer parsed.deinit();
    const failure = switch (parsed.value) {
        .object => |object| object.get("error") orelse return .{ .exit = protocolError(&ctx) },
        else => return .{ .exit = protocolError(&ctx) },
    };
    if (failure != .object) return .{ .exit = protocolError(&ctx) };
    return .{ .exit = reportAppFailure(
        &ctx,
        error.CallFailed,
        stringField(failure.object, "code") orelse "error",
        stringField(failure.object, "message") orelse "",
    ) };
}

/// A new tab or pane, and the window it was added to.
pub const Added = struct { window: []const u8, id: []const u8 };

/// Asks a running app to read the daemon's layout again. With `added` it then
/// waits until the app shows that ID, so the next command can act on it. An
/// app that doesn't have the window has nothing to show.
pub fn syncApp(allocator: std.mem.Allocator, added: ?Added, options: Options) void {
    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    const conn = handle.conn() orelse return;
    const synced = conn.call("app.sync", "{}") catch return;
    allocator.free(synced);

    const wanted = added orelse return;
    var attempt: usize = 0;
    while (attempt < 150) : (attempt += 1) {
        const state = conn.call("app.state", "{}") catch return;
        defer allocator.free(state);
        if (std.mem.indexOf(u8, state, wanted.window) == null) return;
        if (std.mem.indexOf(u8, state, wanted.id) != null) return;
        var none = [_]std.c.pollfd{};
        _ = std.c.poll(&none, 0, 10);
    }
}

/// Whether an app answers on the endpoint.
pub fn appRuns(allocator: std.mem.Allocator, options: Options) bool {
    var handle = acquireApp(allocator, options);
    defer handle.deinit();
    return handle.conn() != null;
}

const testing = std.testing;

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

test "machine command routes list, add and connect through the app endpoint" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "machine.list", .reply = .{ .result = "{\"machines\":[{\"id\":\"local\",\"display_name\":\"This Mac\",\"local\":true,\"state\":\"Connected\"}],\"saved\":[{\"host\":\"a@b\"}]}" } },
        .{ .method = "machine.add", .reply = .{ .result = "{\"saved\":true,\"host\":\"a@b\"}" } },
        .{ .method = "machine.connect", .reply = .{ .result = "{\"machine_id\":\"m\",\"host\":\"a@b\",\"connecting\":true}" } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();
    var out1: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out1.deinit();
    var out2: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out2.deinit();
    var out3: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out3.deinit();
    var err_out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err_out.deinit();
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{ "machine", "list" }, .{ .io = testing.io, .out = &out1.writer, .err = &err_out.writer, .app = &conn }));
    try testing.expect(std.mem.indexOf(u8, out1.written(), "saved a@b") != null);
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{ "machine", "add", "a@b" }, .{ .io = testing.io, .out = &out2.writer, .err = &err_out.writer, .app = &conn }));
    try testing.expect(std.mem.indexOf(u8, out2.written(), "add a@b") != null);
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{ "machine", "connect", "a@b" }, .{ .io = testing.io, .out = &out3.writer, .err = &err_out.writer, .app = &conn }));
    try testing.expect(std.mem.indexOf(u8, out3.written(), "connect a@b") != null);
    try testing.expectEqual(steps.len, fake.index);
    try testing.expect(std.mem.indexOf(u8, fake.params.items[1], "\"host\":\"a@b\"") != null);
}

test "embedded schema is valid json and has agent defaults" {
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, embedded_schema_json, .{
        .parse_numbers = false,
    });
    defer parsed.deinit();
    try testing.expect(parsed.value == .array);
    try testing.expect(findSchemaEntry(parsed.value, "appearance") != null);
    try testing.expect(findSchemaEntry(parsed.value, "agents.claude.command") != null);
    try testing.expect(findSchemaEntry(parsed.value, "agent.endpoint") != null);
    for (parsed.value.array.items) |entry| {
        if (entry != .object) continue;
        const key = stringField(entry.object, "key") orelse continue;
        try testing.expect(!std.mem.startsWith(u8, key, "ask"));
    }
    const material = findSchemaEntry(parsed.value, "pane.material") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("enum", stringField(material, "type").?);
    try testing.expectEqualStrings("glass", stringField(material, "default").?);
    const material_values = material.get("values") orelse return error.TestUnexpectedResult;
    try testing.expect(material_values == .array and material_values.array.items.len == 2);
    try testing.expectEqualStrings("paper", material_values.array.items[1].string);
}

test "patchConfigText keeps comments and replaces one key" {
    const before = "# keep me\nappearance = \"system\"\nterminal.font.size = 12 # size\n";
    const after = try patchConfigText(testing.allocator, before, "appearance", "\"dark\"");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(
        "# keep me\nappearance = \"dark\"\nterminal.font.size = 12 # size\n",
        after,
    );

    const added = try patchConfigText(testing.allocator, before, "pane.spacing", "\"compact\"");
    defer testing.allocator.free(added);
    try testing.expect(std.mem.endsWith(u8, added, "pane.spacing = \"compact\"\n"));
}

test "findFileValue strips comments and respects quotes" {
    const text = "appearance = \"dark\" # note\nterminal.font.family = \"A # B\"\n";
    try testing.expectEqualStrings("\"dark\"", findFileValue(text, "appearance").?);
    try testing.expectEqualStrings("\"A # B\"", findFileValue(text, "terminal.font.family").?);
    try testing.expect(findFileValue(text, "missing") == null);
}

test "config set and undo edit a temp config file without the app" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(dir);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();

    const options: Options = .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .no_app = true,
        .state_dir = dir,
    };
    const code = run(testing.allocator, &.{ "config", "set", "appearance", "dark" }, options);
    try testing.expectEqual(exit_ok, code);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "config.toml" });
    defer testing.allocator.free(path);
    const text = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "appearance = \"dark\"") != null);

    const undo = run(testing.allocator, &.{ "config", "undo" }, options);
    try testing.expectEqual(exit_ok, undo);
    const after = try std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(4096));
    defer testing.allocator.free(after);
    try testing.expect(std.mem.indexOf(u8, after, "appearance = \"system\"") != null);
}

test "config set rejects a value outside the schema range" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = run(testing.allocator, &.{ "config", "set", "terminal.font.size", "100" }, .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .no_app = true,
        .state_dir = "/nonexistent",
    });
    try testing.expectEqual(exit_usage, code);
    try testing.expect(std.mem.indexOf(u8, err.written(), "InvalidValue") != null);
}

test "config get without the app reports defaults and file overrides" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(dir);
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "config.toml" });
    defer testing.allocator.free(path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = path,
        .data = "appearance = \"light\"\n",
    });

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = run(testing.allocator, &.{ "config", "get", "appearance", "--json" }, .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .no_app = true,
        .state_dir = dir,
    });
    try testing.expectEqual(exit_ok, code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"appearance\":\"light\"") != null);
}

test "state prints app state and json" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "app.state", .reply = .{ .result =
        \\{"appearance":"dark","font_size":12,"focused_pane":"33333333333333333333333333333333","windows":[{"window_id":"11111111111111111111111111111111","title":"work","tabs":[{"tab_id":"22222222222222222222222222222222","title":"main","panes":[{"pane_id":"33333333333333333333333333333333","kind":"terminal","title":"shell","program":"zsh","focused":true}]}]}]}
        } },
        .{ .method = "app.state", .reply = .{ .result = "{\"windows\":[]}" } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const options: Options = .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .app = &conn,
    };
    const code = run(testing.allocator, &.{ "state", "--json" }, options);
    try testing.expectEqual(exit_ok, code);
    try testing.expect(std.mem.indexOf(u8, out.written(), "\"appearance\":\"dark\"") != null);
}

test "actions, action and config forward to the app endpoint" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "actions.list", .reply = .{ .result =
        \\{"actions":[{"id":"split-right","title":"Split Right","group":"Panes","effect":"change","params":[],"available":true}]}
        } },
        .{ .method = "actions.invoke", .reply = .{ .result = "{\"ran\":true}" } },
        .{ .method = "config.set", .reply = .{ .result = "{\"key\":\"appearance\",\"value\":\"dark\",\"previous\":\"system\",\"applied\":true}" } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const options: Options = .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .app = &conn,
    };
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{"actions"}, options));
    try testing.expect(std.mem.indexOf(u8, out.written(), "split-right") != null);
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{ "action", "split-right", "--pane", "3333" }, options));
    try testing.expectEqual(exit_ok, run(testing.allocator, &.{ "config", "set", "appearance", "dark" }, options));
    try testing.expectEqualStrings("config.set", fake.calls.items[2]);
    try testing.expect(std.mem.indexOf(u8, fake.params.items[1], "\"pane\":\"3333\"") != null);
}

test "app not running maps to exit 3" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = run(testing.allocator, &.{"state"}, .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .no_app = true,
    });
    try testing.expectEqual(exit_not_found, code);
    try testing.expect(std.mem.indexOf(u8, err.written(), "app_not_running") != null);
}

test "unknown setting and missing action id are usage errors" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const options: Options = .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .no_app = true,
        .state_dir = "/nonexistent",
    };
    try testing.expectEqual(exit_usage, run(testing.allocator, &.{ "config", "get", "no.such.key" }, options));
    try testing.expectEqual(exit_usage, run(testing.allocator, &.{"action"}, options));
}

test "config set reports person-only denial from the app endpoint" {
    const steps = [_]app_endpoint.FakeApp.Step{
        .{ .method = "config.set", .reply = .{ .failure = .{ .code = "denied", .message = "person_only" } } },
    };
    var fake = app_endpoint.FakeApp.init(testing.allocator, &steps);
    defer fake.deinit();
    var conn = try app_endpoint.init(testing.allocator, fake.stream(), .cli, null, null);
    defer conn.deinit();

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = run(testing.allocator, &.{ "config", "set", "agent.endpoint", "false" }, .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
        .app = &conn,
    });
    try testing.expectEqual(exit_error, code);
    try testing.expectEqual(@as(usize, 1), fake.calls.items.len);
    try testing.expectEqualStrings("config.set", fake.calls.items[0]);
    try testing.expect(std.mem.indexOf(u8, fake.params.items[0], "\"value\":false") != null);
    try testing.expect(std.mem.indexOf(u8, err.written(), "denied") != null);
    try testing.expect(std.mem.indexOf(u8, err.written(), "person_only") != null);
}

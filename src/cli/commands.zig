//! Command execution against the documented control API.

const std = @import("std");
const protocol = @import("protocol");
const args = @import("args.zig");
const connection = @import("connection.zig");
const help = @import("help.zig");
const attach_mod = @import("attach.zig");
const unix = @import("unix.zig");
const client = @import("client");
const key_mod = @import("key.zig");
const scripting = @import("scripting.zig");
const run_local = @import("run-local.zig");
const agent_commands = @import("agent-commands.zig");
const app_endpoint = @import("app-endpoint.zig");
const mcp = @import("mcp.zig");
const agents = @import("agents.zig");
const worktree = @import("worktree.zig");
const setup = @import("setup.zig");

pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_not_found: u8 = 3;
pub const exit_timeout: u8 = 4;

const IdText = [32]u8;

pub const AttachRunner = struct {
    context: ?*anyopaque = null,
    run: *const fn (?*anyopaque, std.mem.Allocator, u128) u8,
};

const Resolved = struct {
    id: IdText,
    /// The tab and window that hold it. A window has no tab of its own.
    tab: IdText,
    window: IdText,
    revision: u64,
};

/// How the panes after the first one are made, and what is typed into all.
const Fill = struct {
    count: u8,
    direction: ?args.Direction,
    cwd: ?[]const u8,
    command: ?[]const u8,
    /// Wait for the app too, because it may have the window open.
    sync: bool = false,
};

pub const Runner = struct {
    allocator: std.mem.Allocator,
    client: *connection.Client,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    json: bool,
    exit: u8 = exit_ok,
    attach_runner: ?AttachRunner = null,
    open_pane: ?[]const u8 = null,
    /// Where the shared agent tools connect. Null means this daemon and the
    /// app endpoint beside it; tests replace both.
    tool_connector: ?connection.Connector = null,
    app: ?*app_endpoint.AppConnection = null,
    no_app: bool = false,

    pub fn execute(self: *Runner, command: args.Command) u8 {
        switch (command) {
            .help => help.write(self.out) catch {},
            .help_agents => help.writeAgents(self.out) catch {},
            .state, .actions, .action, .config, .mcp, .agent, .worktree, .setup, .machine => return runStub(self.allocator, command, self.out, self.err, std.Io.Threaded.global_single_threaded.io()),
            .new => |options| return self.createWindow(options, null),
            .ls => return self.list(),
            .attach => |value| return self.attach(value.pane),
            .split => |value| return self.split(value),
            .close => |value| return self.close(value.id, value.target),
            .undo => |value| return self.undo(value.closed_id),
            .tab => |value| return self.runTab(value),
            .window => |value| return self.runWindow(value),
            .open => |value| return self.open(value.url, value.title),
            .send => |value| return self.send(value),
            .read => |value| return self.read(value),
            .wait => |value| return self.wait(value),
            .status => return self.status(),
            .stop => return self.stop(),
            .run => |value| return self.runHere(value),
            // `run` answers doctor and version before connecting; neither has
            // a daemon method.
            .doctor => return exit_ok,
            .version => return exit_ok,
        }
        return exit_ok;
    }

    /// A browser pane belongs beside the terminal the command runs in, not in
    /// a new window. `DAVINCI_PANE` names that pane. An explicit window title
    /// still asks for a separate window, so the previous form keeps working.
    fn open(self: *Runner, url: []const u8, title: ?[]const u8) u8 {
        if (title == null) {
            if (self.open_pane) |pane| {
                if (isFullId(pane)) return self.openBeside(pane, url);
            }
        }
        return self.createWindow(.{ .title = title }, url);
    }

    fn openBeside(self: *Runner, pane: []const u8, url: []const u8) u8 {
        const Params = struct {
            pane_id: []const u8,
            direction: []const u8,
            new_pane: struct {
                kind: []const u8,
                url: []const u8,
            },
        };
        const params = std.json.Stringify.valueAlloc(self.allocator, Params{
            .pane_id = pane,
            .direction = "right",
            .new_pane = .{ .kind = "browser", .url = url },
        }, .{}) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.split", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            const pane_id = readString(result, "pane_id") orelse return self.internal();
            self.emitf("new pane {s}\n", .{pane_id});
        }
        return exit_ok;
    }

    fn createWindow(self: *Runner, options: args.NewOptions, url: ?[]const u8) u8 {
        const params = self.newParams(options, url) orelse return self.exit;
        defer self.allocator.free(params);

        var response = self.request(.@"window.create", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (options.count != null or options.command != null) {
            const created = readString(result, "window_id") orelse return self.internal();
            return self.finishCreate(result, created, .{
                .count = options.count orelse 1,
                .direction = options.direction,
                .cwd = options.cwd,
                .command = options.command,
            });
        }
        if (self.json) {
            self.emitResultJson(result);
            return exit_ok;
        }

        const window_id = readString(result, "window_id") orelse return self.internal();
        const tab_id = readString(result, "tab_id") orelse return self.internal();
        const pane_id = readString(result, "pane_id") orelse return self.internal();
        self.emitf("window {s} tab {s} pane {s}\n", .{ window_id, tab_id, pane_id });
        return exit_ok;
    }

    fn list(self: *Runner) u8 {
        var serialized: std.ArrayList(u8) = .empty;
        defer serialized.deinit(self.allocator);

        var offset: u32 = 0;
        var revision: u64 = 0;
        var first = true;
        while (true) {
            const params = self.offsetParams(offset) orelse return self.exit;
            defer self.allocator.free(params);

            var response = self.request(.@"window.list", params) orelse return self.exit;
            defer response.deinit();
            const result = resultObject(response) orelse return self.internal();
            if (offset == 0) revision = readU64(result, "revision") orelse return self.internal();

            const windows = arrayFieldObject(result, "windows") orelse return self.internal();
            for (windows) |window| {
                if (self.json) {
                    const text = std.json.Stringify.valueAlloc(self.allocator, window, .{}) catch return self.internal();
                    defer self.allocator.free(text);
                    if (!first) serialized.append(self.allocator, ',') catch return self.internal();
                    serialized.appendSlice(self.allocator, text) catch return self.internal();
                    first = false;
                } else {
                    self.writeWindow(window) catch return self.writeFailed();
                }
            }

            const next = result.get("next_offset") orelse break;
            offset = readU32(next) orelse break;
        }

        if (self.json) {
            self.emitf("{{\"revision\":{d},\"windows\":[", .{revision});
            self.emit(serialized.items);
            self.emit("]}\n");
        }
        return exit_ok;
    }

    fn attach(self: *Runner, prefix: []const u8) u8 {
        const target = self.resolve(prefix, .pane) orelse return self.exit;
        const pane_id = client.machine.parseHexId(&target.id) orelse return self.internal();
        if (self.attach_runner) |runner| return runner.run(runner.context, self.allocator, pane_id);

        const socket_path = unix.socketPath(self.allocator) catch return self.internal();
        defer self.allocator.free(socket_path);
        return attach_mod.run(self.allocator, .{
            .pane_id = pane_id,
            .socket_path = socket_path,
        }).code;
    }

    fn split(self: *Runner, options: args.SplitOptions) u8 {
        const target = self.resolve(options.pane, .pane) orelse return self.exit;
        if (options.count != null or options.command != null or options.cwd != null) {
            return self.splitMany(target, options);
        }
        const params = std.fmt.allocPrint(
            self.allocator,
            "{{\"pane_id\":\"{s}\",\"direction\":\"{s}\"}}",
            .{ target.id, @tagName(options.direction) },
        ) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.split", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            const pane_id = readString(result, "pane_id") orelse return self.internal();
            self.emitf("new pane {s}\n", .{pane_id});
        }
        return exit_ok;
    }

    fn close(self: *Runner, prefix: []const u8, target: args.Target) u8 {
        const kind: Kind = switch (target) {
            .pane => .pane,
            .tab => .tab,
            .window => .window,
        };
        const resolved = self.resolve(prefix, kind) orelse return self.exit;
        return self.closeResolved(resolved, target);
    }

    fn closeResolved(self: *Runner, resolved: Resolved, target: args.Target) u8 {
        const method: protocol.control.Method = switch (target) {
            .pane => .@"pane.close",
            .tab => .@"tab.close",
            .window => .@"window.close",
        };
        const field = switch (target) {
            .pane => "pane_id",
            .tab => "tab_id",
            .window => "window_id",
        };
        const params = std.fmt.allocPrint(
            self.allocator,
            "{{\"{s}\":\"{s}\",\"expected_revision\":{d}}}",
            .{ field, resolved.id, resolved.revision },
        ) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(method, params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            self.emitf("closed {s} {s}\n", .{ @tagName(target), resolved.id });
        }
        return exit_ok;
    }

    /// Adds the panes a new window or tab still needs, types the command and
    /// reports every ID. `result` is the daemon's reply that made the first
    /// pane.
    fn finishCreate(self: *Runner, result: std.json.ObjectMap, window_id: []const u8, fill: Fill) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const tab_id = readString(result, "tab_id") orelse return self.internal();
        const first = readString(result, "pane_id") orelse return self.internal();
        var revision = result.get("revision") orelse return self.internal();

        var panes: std.json.Array = .init(arena);
        panes.append(.{ .string = first }) catch return self.internal();
        if (fill.count > 1) {
            const reply = self.tool(arena, "davinci_pane", .{
                .op = "split",
                .pane = first,
                .count = fill.count - 1,
                .direction = fill.direction,
                .cwd = fill.cwd,
                .command = fill.command,
            }, .daemon_only) orelse return self.exit;
            const added = arrayFieldObject(reply, "pane_ids") orelse return self.internal();
            panes.appendSlice(added) catch return self.internal();
            if (reply.get("revision")) |value| revision = value;
        }
        if (fill.command) |command| {
            if (!self.typeLine(first, command)) return self.exit;
        }
        const last = panes.items[panes.items.len - 1];
        if (last != .string) return self.internal();
        if (fill.sync) self.syncApp(.{ .window = window_id, .id = last.string });

        if (self.json) {
            var object: std.json.ObjectMap = .empty;
            object.put(arena, "window_id", .{ .string = window_id }) catch return self.internal();
            object.put(arena, "tab_id", .{ .string = tab_id }) catch return self.internal();
            object.put(arena, "pane_id", .{ .string = first }) catch return self.internal();
            object.put(arena, "pane_ids", .{ .array = panes }) catch return self.internal();
            object.put(arena, "revision", revision) catch return self.internal();
            self.emitResultJson(object);
            return exit_ok;
        }
        self.emitf("window {s} tab {s} pane {s}\n", .{ window_id, tab_id, first });
        self.emitPanes(panes.items[1..]);
        return exit_ok;
    }

    /// Several panes, a directory or a command go through the tool agents
    /// split with, so both get the same grid.
    fn splitMany(self: *Runner, target: Resolved, options: args.SplitOptions) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();

        const reply = self.tool(arena_state.allocator(), "davinci_pane", .{
            .op = "split",
            .pane = @as([]const u8, &target.id),
            .count = options.count orelse 1,
            .direction = @as(?args.Direction, if (options.grid) null else options.direction),
            .cwd = options.cwd,
            .command = options.command,
        }, .daemon_only) orelse return self.exit;
        const panes = arrayFieldObject(reply, "pane_ids") orelse return self.internal();
        if (panes.len == 0 or panes[panes.len - 1] != .string) return self.internal();
        self.syncApp(.{ .window = &target.window, .id = panes[panes.len - 1].string });

        if (self.json) self.emitResultJson(reply) else self.emitPanes(panes);
        return exit_ok;
    }

    fn emitPanes(self: *Runner, panes: []const std.json.Value) void {
        for (panes) |pane| {
            if (pane == .string) self.emitf("new pane {s}\n", .{pane.string});
        }
    }

    /// Types a line into a pane. Enter is a key event of its own, because a
    /// newline inside the text would only be pasted at a shell prompt.
    fn typeLine(self: *Runner, pane_id: []const u8, text: []const u8) bool {
        const enter = key_mod.parse("Enter") catch {
            _ = self.internal();
            return false;
        };
        for ([_]scripting.Send{ .{ .text = text }, .{ .key = enter } }) |value| {
            const params = scripting.sendParams(self.allocator, pane_id, value) catch {
                _ = self.internal();
                return false;
            };
            defer self.allocator.free(params);
            var response = self.request(.@"pane.send", params) orelse return false;
            response.deinit();
        }
        return true;
    }

    fn runTab(self: *Runner, command: args.TabCommand) u8 {
        switch (command) {
            .list => return self.listTabs(),
            .new => |options| return self.createTab(options),
            .close => |target| return self.closeTab(target),
            .move => |value| return self.moveTab(value.target, value.index, value.window),
            .select => |target| {
                const id = self.appTab(target) orelse return self.exit;
                return self.appCommand("davinci_tab", .{
                    .op = "select",
                    .tab_id = @as([]const u8, &id),
                }, "selected tab", &id, null);
            },
            .rename => |value| {
                const id = self.appTab(value.target) orelse return self.exit;
                return self.appCommand("davinci_tab", .{
                    .op = "rename",
                    .tab_id = @as([]const u8, &id),
                    .name = value.name,
                }, "renamed tab", &id, "name");
            },
        }
    }

    fn runWindow(self: *Runner, command: args.WindowCommand) u8 {
        switch (command) {
            .list => return self.listWindows(),
            .new => return self.newAppWindow(),
            .close, .select => |prefix| {
                const closing = command == .close;
                const id = self.appId(prefix, .window) orelse return self.exit;
                return self.appCommand("davinci_window", .{
                    .op = if (closing) @as([]const u8, "close") else "select",
                    .window_id = @as([]const u8, &id),
                }, if (closing) "closed window" else "selected window", &id, null);
            },
            .rename => |value| {
                const id = self.appId(value.window, .window) orelse return self.exit;
                return self.appCommand("davinci_window", .{
                    .op = "rename",
                    .window_id = @as([]const u8, &id),
                    .title = value.title,
                }, "renamed window", &id, "title");
            },
        }
    }

    fn createTab(self: *Runner, options: args.TabNewOptions) u8 {
        const window_id = self.tabWindow(options) orelse return self.exit;
        const Params = struct {
            window_id: []const u8,
            index: ?u32,
            title: ?[]const u8,
            pane: ?struct { cwd: []const u8 },
        };
        const params = std.json.Stringify.valueAlloc(self.allocator, Params{
            .window_id = &window_id,
            .index = options.index,
            .title = options.title,
            .pane = if (options.cwd) |cwd| .{ .cwd = cwd } else null,
        }, .{ .emit_null_optional_fields = false }) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"tab.create", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();
        return self.finishCreate(result, &window_id, .{
            .count = options.count,
            .direction = options.direction,
            .cwd = options.cwd,
            .command = options.command,
            .sync = true,
        });
    }

    fn closeTab(self: *Runner, target: args.TabTarget) u8 {
        const found = switch (target) {
            .pane => self.resolveTab(target) orelse return self.exit,
            .tab => |prefix| self.find(prefix, .tab) catch |failure| {
                // A tab the daemon doesn't have can still be one the app shows
                // from another machine, and then the app closes it there.
                if (failure == error.Missing and isFullId(prefix) and
                    agent_commands.appRuns(self.allocator, self.toolOptions(.with_app)))
                {
                    const id = lowerId(prefix);
                    return self.appCommand("davinci_tab", .{
                        .op = "close",
                        .tab_id = @as([]const u8, &id),
                    }, "closed tab", &id, null);
                }
                self.reportLookup(failure);
                return self.exit;
            },
        };
        return self.closeResolved(found, .tab);
    }

    /// The window a new tab goes to: the one named, else the one this command
    /// runs in, else the first one.
    fn tabWindow(self: *Runner, options: args.TabNewOptions) ?IdText {
        if (options.window) |prefix| {
            const found = self.resolve(prefix, .window) orelse return null;
            return found.id;
        }
        const here = if (self.open_pane) |pane| (if (isFullId(pane)) pane else null) else null;
        if (options.pane orelse here) |prefix| {
            const found = self.resolve(prefix, .pane) orelse return null;
            return found.window;
        }

        var response = self.request(.@"window.list", "{}") orelse return null;
        defer response.deinit();
        const result = resultObject(response) orelse {
            _ = self.internal();
            return null;
        };
        const windows = arrayFieldObject(result, "windows") orelse &.{};
        if (windows.len != 0) {
            if (objectOf(windows[0])) |window| {
                const text = readString(window, "window_id") orelse "";
                if (isFullId(text)) return text[0..32].*;
            }
        }
        self.exit = exit_not_found;
        self.emitError("no window to add a tab to; 'davinci new' creates one");
        return null;
    }

    fn moveTab(self: *Runner, target: args.TabTarget, index: u32, window: ?[]const u8) u8 {
        // The tab is resolved last, so its revision covers both lookups.
        const destination: ?Resolved = if (window) |prefix|
            self.resolve(prefix, .window) orelse return self.exit
        else
            null;
        const found = self.resolveTab(target) orelse return self.exit;
        const window_id = if (destination) |value| value.id else found.window;

        const params = std.fmt.allocPrint(
            self.allocator,
            "{{\"tab_id\":\"{s}\",\"window_id\":\"{s}\",\"index\":{d},\"expected_revision\":{d}}}",
            .{ found.id, window_id, index, found.revision },
        ) catch return self.internal();
        defer self.allocator.free(params);
        var response = self.request(.@"tab.move", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();
        // The app follows a tab that leaves its window, but not a new order. A
        // sync after a tab left can make that window report an error instead.
        if (std.mem.eql(u8, &window_id, &found.window)) self.syncApp(null);

        if (self.json) self.emitResultJson(result) else self.emitf("moved tab {s}\n", .{found.id});
        return exit_ok;
    }

    fn listTabs(self: *Runner) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const reply = self.tool(arena_state.allocator(), "davinci_tab", .{ .op = "list" }, .with_app) orelse
            return self.exit;
        const tabs = arrayFieldObject(reply, "tabs") orelse return self.internal();
        if (self.json) {
            self.emitResultJson(reply);
            return exit_ok;
        }
        for (tabs) |tab| {
            const object = objectOf(tab) orelse return self.internal();
            const tab_id = readString(object, "tab_id") orelse return self.internal();
            const window_id = readString(object, "window_id") orelse return self.internal();
            const panes = arrayFieldObject(object, "pane_ids") orelse return self.internal();
            self.emitf("tab {s} window {s} panes {d} {s}\n", .{
                short(tab_id), short(window_id), panes.len, readString(object, "title") orelse "",
            });
        }
        return exit_ok;
    }

    fn listWindows(self: *Runner) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const reply = self.tool(arena_state.allocator(), "davinci_window", .{ .op = "list" }, .with_app) orelse
            return self.exit;
        const windows = arrayFieldObject(reply, "windows") orelse return self.internal();
        if (self.json) {
            self.emitResultJson(reply);
            return exit_ok;
        }
        for (windows) |window| {
            const object = objectOf(window) orelse return self.internal();
            const window_id = readString(object, "window_id") orelse return self.internal();
            const tabs = arrayFieldObject(object, "tabs") orelse return self.internal();
            self.emitf("window {s} tabs {d} {s}\n", .{
                short(window_id), tabs.len, readString(object, "title") orelse "",
            });
        }
        return exit_ok;
    }

    fn newAppWindow(self: *Runner) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const reply = self.tool(arena_state.allocator(), "davinci_window", .{ .op = "new" }, .with_app) orelse
            return self.exit;
        if (self.json) {
            self.emitResultJson(reply);
            return exit_ok;
        }
        self.emitf("window {s} tab {s} pane {s}\n", .{
            readString(reply, "window_id") orelse return self.internal(),
            readString(reply, "tab_id") orelse return self.internal(),
            readString(reply, "pane_id") orelse return self.internal(),
        });
        return exit_ok;
    }

    /// Runs a tool that acts on one tab or window in the app and prints
    /// `<done> <id>`, with the stored name when `name_field` is set.
    fn appCommand(self: *Runner, name: []const u8, arguments: anytype, done: []const u8, id: []const u8, name_field: ?[]const u8) u8 {
        var arena_state = std.heap.ArenaAllocator.init(self.allocator);
        defer arena_state.deinit();
        const reply = self.tool(arena_state.allocator(), name, arguments, .with_app) orelse return self.exit;
        if (self.json) {
            self.emitResultJson(reply);
        } else if (name_field) |field| {
            self.emitf("{s} {s} {s}\n", .{ done, id, readString(reply, field) orelse return self.internal() });
        } else {
            self.emitf("{s} {s}\n", .{ done, id });
        }
        return exit_ok;
    }

    fn resolveTab(self: *Runner, target: args.TabTarget) ?Resolved {
        switch (target) {
            .tab => |prefix| return self.resolve(prefix, .tab),
            .pane => |prefix| {
                var found = self.resolve(prefix, .pane) orelse return null;
                found.id = found.tab;
                return found;
            },
        }
    }

    fn appTab(self: *Runner, target: args.TabTarget) ?IdText {
        switch (target) {
            .tab => |prefix| return self.appId(prefix, .tab),
            .pane => {
                const found = self.resolveTab(target) orelse return null;
                return found.id;
            },
        }
    }

    /// The app also shows tabs and windows of other machines, which this
    /// daemon doesn't list, so a full ID goes to the app as it is.
    fn appId(self: *Runner, prefix: []const u8, kind: Kind) ?IdText {
        if (isFullId(prefix)) return lowerId(prefix);
        const found = self.resolve(prefix, kind) orelse return null;
        return found.id;
    }

    /// `daemon_only` keeps the tool from waiting for the app to show the new
    /// panes; `syncApp` does that once, and only for a window the app has.
    const ToolReach = enum { with_app, daemon_only };

    fn tool(self: *Runner, arena: std.mem.Allocator, name: []const u8, arguments: anytype, reach: ToolReach) ?std.json.ObjectMap {
        const text = std.json.Stringify.valueAlloc(arena, arguments, .{ .emit_null_optional_fields = false }) catch {
            _ = self.internal();
            return null;
        };
        const json = switch (agent_commands.runTool(self.allocator, name, text, self.toolOptions(reach))) {
            .json => |json| json,
            .exit => |code| {
                self.exit = code;
                return null;
            },
        };
        defer self.allocator.free(json);
        // The strings must outlive `json`, so the arena gets its own copies.
        const value = std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{
            .parse_numbers = false,
            .allocate = .alloc_always,
        }) catch {
            _ = self.internal();
            return null;
        };
        return objectOf(value) orelse {
            _ = self.internal();
            return null;
        };
    }

    fn syncApp(self: *Runner, added: ?agent_commands.Added) void {
        agent_commands.syncApp(self.allocator, added, self.toolOptions(.with_app));
    }

    fn toolOptions(self: *Runner, reach: ToolReach) agent_commands.Options {
        return .{
            .io = std.Io.Threaded.global_single_threaded.io(),
            .out = self.out,
            .err = self.err,
            .app = if (reach == .with_app) self.app else null,
            .no_app = self.no_app or reach == .daemon_only,
            .connector = self.tool_connector,
        };
    }

    fn undo(self: *Runner, closed_id: ?[]const u8) u8 {
        const params = if (closed_id) |id|
            std.fmt.allocPrint(self.allocator, "{{\"closed_id\":\"{s}\"}}", .{id}) catch return self.internal()
        else
            self.allocator.dupe(u8, "{}") catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.undo", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            const restored = readString(result, "restored_id") orelse return self.internal();
            const kind = readString(result, "kind") orelse return self.internal();
            self.emitf("restored {s} {s}\n", .{ kind, restored });
        }
        return exit_ok;
    }

    fn status(self: *Runner) u8 {
        var response = self.request(.@"server.status", "{}") orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            const daemon_id = readString(result, "daemon_id") orelse return self.internal();
            const revision = readU64(result, "revision") orelse return self.internal();
            self.emitf("daemon {s} revision {d}\n", .{ daemon_id, revision });
        }
        return exit_ok;
    }

    fn stop(self: *Runner) u8 {
        var status_reply = self.request(.@"server.status", "{}") orelse return self.exit;
        const result = resultObject(status_reply) orelse {
            status_reply.deinit();
            return self.internal();
        };
        const daemon_id = readString(result, "daemon_id") orelse {
            status_reply.deinit();
            return self.internal();
        };
        const revision = readU64(result, "revision") orelse {
            status_reply.deinit();
            return self.internal();
        };
        const owned = self.allocator.dupe(u8, daemon_id) catch {
            status_reply.deinit();
            return self.internal();
        };
        defer self.allocator.free(owned);
        status_reply.deinit();

        const params = std.fmt.allocPrint(
            self.allocator,
            "{{\"daemon_id\":\"{s}\",\"expected_revision\":{d}}}",
            .{ owned, revision },
        ) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"server.stop", params) orelse return self.exit;
        defer response.deinit();
        const stop_result = resultObject(response) orelse return self.internal();
        if (self.json) {
            self.emitResultJson(stop_result);
        } else {
            self.emitf("stopped daemon {s}\n", .{owned});
        }
        return exit_ok;
    }

    fn send(self: *Runner, options: args.SendOptions) u8 {
        const target = self.resolve(options.pane, .pane) orelse return self.exit;

        const value: scripting.Send = if (options.key) |spec| blk: {
            const event = key_mod.parse(spec) catch {
                self.exit = exit_usage;
                self.emitError("invalid key spelling");
                return self.exit;
            };
            break :blk .{ .key = event };
        } else .{ .text = options.text.? };

        const params = scripting.sendParams(self.allocator, &target.id, value) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.send", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();
        if (self.json) self.emitResultJson(result);
        return exit_ok;
    }

    fn read(self: *Runner, options: args.ReadOptions) u8 {
        const target = self.resolve(options.pane, .pane) orelse return self.exit;
        const params = scripting.readParams(self.allocator, &target.id, .{
            .source = options.source,
            .limit_bytes = options.limit_bytes,
        }) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.read", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();
        const decoded = scripting.readResult(result) orelse return self.internal();

        if (self.json) {
            self.emitResultJson(result);
        } else {
            self.emit(decoded.text);
            if (decoded.truncated) self.emitError("the requested text was truncated");
        }
        return exit_ok;
    }

    fn wait(self: *Runner, options: args.WaitOptions) u8 {
        const target = self.resolve(options.pane, .pane) orelse return self.exit;
        const params = scripting.waitParams(self.allocator, &target.id, .{
            .kind = options.kind,
            .text = options.text,
            .timeout_ms = options.timeout_ms,
        }) catch return self.internal();
        defer self.allocator.free(params);

        var response = self.request(.@"pane.wait", params) orelse return self.exit;
        defer response.deinit();
        const result = resultObject(response) orelse return self.internal();
        const decoded = scripting.waitResult(result, options.kind) orelse return self.internal();

        if (self.json) self.emitResultJson(result);
        if (!decoded.matched) {
            self.exit = exit_timeout;
            if (!self.json) self.emitError("wait timed out");
            return self.exit;
        }

        if (!self.json) {
            switch (options.kind) {
                .exit => {
                    const exit_status = decoded.exit orelse return self.internal();
                    self.emitf("{s} {d}\n", .{ @tagName(exit_status.kind), exit_status.code });
                },
                .text => self.emit("matched\n"),
                .prompt => self.emit("prompt\n"),
            }
        }
        return exit_ok;
    }

    fn runHere(self: *Runner, options: args.RunOptions) u8 {
        var outcome = run_local.execute(
            self.allocator,
            self.client,
            options.command,
            options.timeout_ms,
        ) catch |failure| {
            self.reportTransport(failure);
            return self.exit;
        };
        defer outcome.deinit(self.allocator);

        if (self.json) {
            const Payload = struct {
                output: []const u8,
                diagnostic: ?[]const u8 = null,
                exit_code: u8,
                truncated: bool,
                timed_out: bool,
            };
            const text = std.json.Stringify.valueAlloc(self.allocator, Payload{
                .output = outcome.output,
                .diagnostic = outcome.diagnostic,
                .exit_code = outcome.exit_code,
                .truncated = outcome.truncated,
                .timed_out = outcome.timed_out,
            }, .{ .emit_null_optional_fields = false }) catch return self.internal();
            defer self.allocator.free(text);
            self.emit(text);
            self.emit("\n");
        } else {
            self.emit(outcome.output);
            if (outcome.output.len != 0 and outcome.output[outcome.output.len - 1] != '\n') {
                self.emit("\n");
            }
            if (outcome.truncated) self.emitError("output was truncated");
        }
        if (outcome.diagnostic) |text| {
            self.err.print("davinci: {s}\n", .{text}) catch {};
        }
        self.exit = outcome.exit_code;
        return self.exit;
    }

    const Kind = enum { pane, tab, window };

    /// `Failed` means the request itself failed and is already reported.
    const LookupError = error{ Failed, Missing, Ambiguous };

    fn resolve(self: *Runner, prefix: []const u8, kind: Kind) ?Resolved {
        return self.find(prefix, kind) catch |failure| {
            self.reportLookup(failure);
            return null;
        };
    }

    fn reportLookup(self: *Runner, failure: LookupError) void {
        switch (failure) {
            error.Failed => {},
            error.Ambiguous => {
                self.exit = exit_usage;
                self.emitError("the ID prefix matches more than one target");
            },
            error.Missing => {
                self.exit = exit_not_found;
                self.emitError("no matching target");
            },
        }
    }

    fn find(self: *Runner, prefix: []const u8, kind: Kind) LookupError!Resolved {
        var lower: [32]u8 = undefined;
        for (prefix, 0..) |byte, index| lower[index] = std.ascii.toLower(byte);
        const needle = lower[0..prefix.len];

        var offset: u32 = 0;
        var found: ?IdText = null;
        var ambiguous = false;
        var revision: u64 = 0;
        var tab_id: IdText = @splat('0');
        var window_id: IdText = @splat('0');

        while (true) {
            const params = self.offsetParams(offset) orelse return error.Failed;
            defer self.allocator.free(params);

            var response = self.request(.@"window.list", params) orelse return error.Failed;
            defer response.deinit();
            const result = resultObject(response) orelse return error.Failed;
            if (offset == 0) revision = readU64(result, "revision") orelse 0;

            const windows = arrayFieldObject(result, "windows") orelse return error.Failed;
            for (windows) |window| {
                const window_object = objectOf(window) orelse continue;
                const window_text = readString(window_object, "window_id");
                if (kind == .window and self.matchId(window_text, needle, &found, &ambiguous)) {
                    copyId(&window_id, window_text);
                }
                for (arrayField(window, "tabs") orelse &.{}) |tab| {
                    const tab_object = objectOf(tab) orelse continue;
                    const tab_text = readString(tab_object, "tab_id");
                    if (kind == .tab and self.matchId(tab_text, needle, &found, &ambiguous)) {
                        copyId(&tab_id, tab_text);
                        copyId(&window_id, window_text);
                    }
                    for (arrayField(tab, "panes") orelse &.{}) |pane| {
                        if (kind == .pane) {
                            const pane_object = objectOf(pane) orelse continue;
                            if (self.matchId(readString(pane_object, "pane_id"), needle, &found, &ambiguous)) {
                                copyId(&tab_id, tab_text);
                                copyId(&window_id, window_text);
                            }
                        }
                    }
                }
            }

            const next = result.get("next_offset") orelse break;
            offset = readU32(next) orelse break;
        }

        if (ambiguous) return error.Ambiguous;
        const id = found orelse return error.Missing;
        return .{ .id = id, .tab = tab_id, .window = window_id, .revision = revision };
    }

    /// Returns true when `candidate` is the first match.
    fn matchId(self: *Runner, candidate: ?[]const u8, needle: []const u8, found: *?IdText, ambiguous: *bool) bool {
        _ = self;
        const text = candidate orelse return false;
        if (text.len != 32 or needle.len > text.len) return false;
        for (needle, text[0..needle.len]) |want, have| {
            if (std.ascii.toLower(have) != want) return false;
        }
        if (found.*) |existing| {
            if (!std.mem.eql(u8, &existing, text)) ambiguous.* = true;
            return false;
        }
        var id: IdText = undefined;
        @memcpy(&id, text[0..32]);
        found.* = id;
        return true;
    }

    fn newParams(self: *Runner, options: args.NewOptions, url: ?[]const u8) ?[]u8 {
        const Params = struct {
            title: ?[]const u8 = null,
            tab_title: ?[]const u8 = null,
            pane: ?Pane = null,

            const Pane = struct {
                kind: ?[]const u8 = null,
                cwd: ?[]const u8 = null,
                url: ?[]const u8 = null,
            };
        };

        const pane: ?Params.Pane = if (url) |value|
            .{ .kind = "browser", .url = value }
        else if (options.cwd) |cwd|
            .{ .cwd = cwd }
        else
            null;

        return std.json.Stringify.valueAlloc(self.allocator, Params{
            .title = options.title,
            .tab_title = if (url == null) options.tab_title else null,
            .pane = pane,
        }, .{ .emit_null_optional_fields = false }) catch {
            self.exit = exit_error;
            self.emitError("out of memory");
            return null;
        };
    }

    fn offsetParams(self: *Runner, offset: u32) ?[]u8 {
        if (offset == 0) return self.allocator.dupe(u8, "{}") catch {
            self.exit = exit_error;
            self.emitError("out of memory");
            return null;
        };
        return std.fmt.allocPrint(self.allocator, "{{\"offset\":{d}}}", .{offset}) catch {
            self.exit = exit_error;
            self.emitError("out of memory");
            return null;
        };
    }

    fn request(self: *Runner, method: protocol.control.Method, params: []const u8) ?protocol.control.Response {
        var response = self.client.call(method, params) catch |failure| {
            self.reportTransport(failure);
            return null;
        };
        switch (response.outcome) {
            .result => return response,
            .failure => |failure| {
                const code = failure.code;
                const message = failure.message;
                self.exit = exitForCode(code);
                if (message.len == 0) {
                    self.emitError(@tagName(code orelse .internal));
                } else {
                    self.err.print("davinci: {s}: {s}\n", .{ @tagName(code orelse .internal), message }) catch {};
                }
                response.deinit();
                return null;
            },
        }
    }

    fn reportTransport(self: *Runner, failure: connection.Error) void {
        self.exit = transportExit(failure);
        self.err.print("davinci: {s}\n", .{transportMessage(failure)}) catch {};
    }

    fn internal(self: *Runner) u8 {
        self.exit = exit_error;
        self.emitError("the daemon returned an incomplete result");
        return exit_error;
    }

    fn writeFailed(self: *Runner) u8 {
        self.exit = exit_error;
        return exit_error;
    }

    fn emit(self: *Runner, bytes: []const u8) void {
        self.out.writeAll(bytes) catch {};
    }

    fn emitf(self: *Runner, comptime format: []const u8, values: anytype) void {
        self.out.print(format, values) catch {};
    }

    fn emitError(self: *Runner, text: []const u8) void {
        self.err.print("davinci: {s}\n", .{text}) catch {};
    }

    fn emitResultJson(self: *Runner, result: std.json.ObjectMap) void {
        const text = std.json.Stringify.valueAlloc(self.allocator, std.json.Value{ .object = result }, .{}) catch return;
        defer self.allocator.free(text);
        self.emit(text);
        self.emit("\n");
    }

    fn writeWindow(self: *Runner, window: std.json.Value) !void {
        const window_object = objectOf(window) orelse return error.Incomplete;
        const window_id = readString(window_object, "window_id") orelse return error.Incomplete;
        const title = readString(window_object, "title") orelse "";
        try self.out.print("{s} {s}\n", .{ short(window_id), title });
        for (arrayField(window, "tabs") orelse &.{}) |tab| {
            const tab_object = objectOf(tab) orelse return error.Incomplete;
            const tab_id = readString(tab_object, "tab_id") orelse return error.Incomplete;
            try self.out.print("  {s}\n", .{short(tab_id)});
            for (arrayField(tab, "panes") orelse &.{}) |pane| {
                const pane_object = objectOf(pane) orelse return error.Incomplete;
                const pane_id = readString(pane_object, "pane_id") orelse return error.Incomplete;
                const kind = readString(pane_object, "kind") orelse "terminal";
                try self.out.print("    {s} {s}\n", .{ short(pane_id), kind });
            }
        }
    }
};

/// `text` must be a full ID.
fn lowerId(text: []const u8) IdText {
    var id: IdText = undefined;
    _ = std.ascii.lowerString(&id, text);
    return id;
}

fn copyId(target: *IdText, text: ?[]const u8) void {
    const value = text orelse return;
    if (value.len == target.len) @memcpy(target, value);
}

fn resultObject(response: protocol.control.Response) ?std.json.ObjectMap {
    return switch (response.outcome) {
        .result => |object| object,
        .failure => null,
    };
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn readString(object: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const value = object.get(key) orelse return null;
    if (value != .string) return null;
    return value.string;
}

fn readU64(object: std.json.ObjectMap, key: []const u8) ?u64 {
    return readUnsigned(u64, object.get(key) orelse return null);
}

fn readU32(value: std.json.Value) ?u32 {
    return readUnsigned(u32, value);
}

fn readUnsigned(comptime T: type, value: std.json.Value) ?T {
    if (value != .number_string) return null;
    const token = value.number_string;
    if (token.len == 0) return null;
    for (token) |byte| {
        if (byte < '0' or byte > '9') return null;
    }
    return std.fmt.parseInt(T, token, 10) catch null;
}

fn arrayFieldObject(object: std.json.ObjectMap, key: []const u8) ?[]const std.json.Value {
    const value = object.get(key) orelse return null;
    if (value != .array) return null;
    return value.array.items;
}

fn arrayField(object: std.json.Value, key: []const u8) ?[]const std.json.Value {
    if (object != .object) return null;
    const value = object.object.get(key) orelse return null;
    if (value != .array) return null;
    return value.array.items;
}

fn exitForCode(code: ?protocol.control.ErrorCode) u8 {
    const known = code orelse return exit_error;
    return switch (known) {
        .not_found => exit_not_found,
        .invalid_request, .invalid_params, .unknown_method => exit_usage,
        else => exit_error,
    };
}

/// Run one of the new agent commands before any daemon connection. Each task
/// fills its own file; until then the stub returns `error.NotImplemented` and
/// the command prints a clear message and exits with the error code.
pub fn runStub(
    allocator: std.mem.Allocator,
    command: args.Command,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    io: std.Io,
) u8 {
    // Process-spawning commands (git, a harness CLI) need the main I/O.
    agent_commands.setRuntimeIo(io);
    agents.setRuntimeIo(io);
    const result: anyerror!void = switch (command) {
        .state => |rest| agent_commands.runState(allocator, rest, out),
        .actions => |rest| agent_commands.runActions(allocator, rest, out),
        .action => |rest| agent_commands.runAction(allocator, rest, out),
        .config => |rest| agent_commands.runConfig(allocator, rest, out),
        .machine => |rest| agent_commands.runMachine(allocator, rest, out),
        .mcp => |rest| mcp.run(allocator, rest, out),
        .agent => |rest| agents.runCommand(allocator, rest, out),
        .worktree => |rest| worktree.runCommand(allocator, rest, out),
        .setup => |rest| setup.run(allocator, rest, out),
        else => return exit_ok,
    };
    const name = switch (command) {
        .state => "state",
        .actions => "actions",
        .action => "action",
        .config => "config",
        .machine => "machine",
        .mcp => "mcp",
        .agent => "agent",
        .worktree => "worktree",
        .setup => "setup",
        else => "command",
    };
    result catch |failure| {
        if (failure == error.CommandFailed) {
            return switch (command) {
                .state, .actions, .action, .config, .machine => agent_commands.lastExitCode(),
                .agent => agents.lastExitCode(),
                .worktree => worktree.lastExitCode(),
                .setup => setup.lastExitCode(),
                else => exit_error,
            };
        }
        switch (failure) {
            error.NotImplemented => err.print("davinci: {s} is not implemented yet\n", .{name}) catch {},
            else => err.print("davinci: {s}: {s}\n", .{ name, @errorName(failure) }) catch {},
        }
        return exit_error;
    };
    return exit_ok;
}

pub fn transportExit(failure: connection.Error) u8 {
    return switch (failure) {
        error.Timeout => exit_timeout,
        else => exit_error,
    };
}

pub fn transportMessage(failure: connection.Error) []const u8 {
    return switch (failure) {
        error.Timeout => "timed out waiting for the daemon",
        error.EndOfStream => "the daemon closed the connection",
        error.Connect => "could not connect to the daemon",
        error.Spawn => "could not start the daemon",
        error.Handshake => "the daemon rejected the handshake",
        error.Protocol => "the daemon sent an invalid reply",
        error.Read => "could not read from the daemon",
        error.Write => "could not write to the daemon",
        error.OutOfMemory => "out of memory",
    };
}

fn short(id: []const u8) []const u8 {
    return id[0..@min(id.len, 8)];
}

fn isFullId(text: []const u8) bool {
    if (text.len != 32) return false;
    for (text) |byte| if (!std.ascii.isHex(byte)) return false;
    return true;
}

const testing = std.testing;
const Fake = @import("test-server.zig");
const FakeApp = app_endpoint.FakeApp;

const window_1 = "11111111111111111111111111111111";
const tab_2 = "22222222222222222222222222222222";
const pane_3 = "33333333333333333333333333333333";
const window_5 = "55555555555555555555555555555555";
const tab_6 = "66666666666666666666666666666666";
const pane_7 = "77777777777777777777777777777777";
const tab_8 = "88888888888888888888888888888888";
const pane_9 = "99999999999999999999999999999999";
const pane_a = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const pane_b = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";

const layout = "{\"revision\":7,\"windows\":[" ++
    "{\"window_id\":\"" ++ window_1 ++ "\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"" ++ tab_2 ++
    "\",\"panes\":[{\"pane_id\":\"" ++ pane_3 ++ "\",\"kind\":\"terminal\"}]}]}," ++
    "{\"window_id\":\"" ++ window_5 ++ "\",\"title\":\"docs\",\"tabs\":[{\"tab_id\":\"" ++ tab_6 ++
    "\",\"panes\":[{\"pane_id\":\"" ++ pane_7 ++ "\",\"kind\":\"terminal\"}]}]}]}";
const layout_reply: Fake.Step = .{ .method = .@"window.list", .reply = .{ .result = layout } };
const tab_created: Fake.Step = .{ .method = .@"tab.create", .reply = .{
    .result = "{\"tab_id\":\"" ++ tab_8 ++ "\",\"pane_id\":\"" ++ pane_9 ++ "\",\"revision\":8}",
} };
const sent_ok: Fake.Step = .{ .method = .@"pane.send", .reply = .{ .result = "{}" } };
const synced: FakeApp.Step = .{ .method = "app.sync", .reply = .{ .result = "{\"synced\":1}" } };

fn splitReply(comptime pane: []const u8, comptime revision: []const u8) Fake.Step {
    return .{ .method = .@"pane.split", .reply = .{
        .result = "{\"pane_id\":\"" ++ pane ++ "\",\"revision\":" ++ revision ++ "}",
    } };
}

/// What each end answers. Every scripted reply must be used.
const Script = struct {
    daemon: []const Fake.Step = &.{},
    /// The shared tools open their own daemon connection.
    tools: []const Fake.Step = &.{},
    /// Null means the app is not running.
    app: ?[]const FakeApp.Step = null,
    /// The app takes the call and its answer never arrives.
    app_silent: bool = false,
    open_pane: ?[]const u8 = null,
};

const Outcome = struct {
    code: u8,
    out: []u8,
    err: []u8,
    /// The control bytes sent to the daemon, on the CLI's own connection.
    sent: []u8,
    /// The same for the connection the shared tools open.
    tools_sent: []u8,
    /// The parameters of each app call, one per line.
    app_sent: []u8,

    fn deinit(self: Outcome) void {
        for ([_][]u8{ self.out, self.err, self.sent, self.tools_sent, self.app_sent }) |text| testing.allocator.free(text);
    }

    fn expectOut(self: Outcome, expected: []const u8) !void {
        try testing.expectEqualStrings("", self.err);
        try testing.expectEqualStrings(expected, self.out);
        try testing.expectEqual(exit_ok, self.code);
    }
};

/// Keeps a copy of what is written, since the fake daemon records methods only.
const Recorder = struct {
    inner: connection.Stream,
    sent: std.Io.Writer.Allocating,

    fn connector(self: *Recorder) connection.Connector {
        return .{ .ctx = self, .connectFn = connect };
    }

    fn connect(context: *anyopaque, _: std.mem.Allocator, _: u64) connection.Error!connection.Stream {
        const self: *Recorder = @ptrCast(@alignCast(context));
        return self.stream();
    }

    fn stream(self: *Recorder) connection.Stream {
        return .{ .ctx = self, .readFn = read, .writeAllFn = writeAll, .closeFn = close };
    }

    fn read(context: *anyopaque, buffer: []u8, timeout_ms: u64) connection.Error!usize {
        const self: *Recorder = @ptrCast(@alignCast(context));
        return self.inner.read(buffer, timeout_ms);
    }

    fn writeAll(context: *anyopaque, bytes: []const u8, timeout_ms: u64) connection.Error!void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.sent.writer.writeAll(bytes) catch return error.OutOfMemory;
        return self.inner.writeAll(bytes, timeout_ms);
    }

    fn close(context: *anyopaque) void {
        const self: *Recorder = @ptrCast(@alignCast(context));
        self.inner.close();
    }
};

fn neverReads(_: *anyopaque, _: []u8, _: u64) connection.Error!usize {
    return error.Timeout;
}

fn runScript(argv: []const []const u8, script: Script) !Outcome {
    const allocator = testing.allocator;
    const parsed = try args.parse(argv);

    var daemon_script: Fake.Script = .{ .steps = script.daemon };
    defer daemon_script.deinit(allocator);
    var daemon = Fake.Fake.init(allocator, &daemon_script);
    defer daemon.deinit();
    var recorder: Recorder = .{ .inner = daemon.stream(), .sent = .init(allocator) };
    defer recorder.sent.deinit();
    var control = connection.Client.init(allocator, recorder.stream(), connection.default_timeout_ms);
    defer control.deinit();
    try control.handshake();

    var tool_script: Fake.Script = .{ .steps = script.tools };
    defer tool_script.deinit(allocator);
    var tool_daemon = Fake.Fake.init(allocator, &tool_script);
    defer tool_daemon.deinit();
    var tool_recorder: Recorder = .{ .inner = tool_daemon.stream(), .sent = .init(allocator) };
    defer tool_recorder.sent.deinit();

    var fake_app = FakeApp.init(allocator, script.app orelse &.{});
    defer fake_app.deinit();
    var app = try app_endpoint.init(allocator, fake_app.stream(), .cli, null, null);
    defer app.deinit();
    if (script.app_silent) app.stream.readFn = neverReads;

    var out: std.Io.Writer.Allocating = .init(allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(allocator);
    defer err.deinit();
    var runner: Runner = .{
        .allocator = allocator,
        .client = &control,
        .out = &out.writer,
        .err = &err.writer,
        .json = parsed.json,
        .open_pane = script.open_pane,
        .tool_connector = tool_recorder.connector(),
        .app = if (script.app != null) &app else null,
        .no_app = script.app == null,
    };
    const code = runner.execute(parsed.command);

    try testing.expectEqual(script.daemon.len, daemon_script.calls.items.len);
    try testing.expectEqual(script.tools.len, tool_script.calls.items.len);
    try testing.expectEqual(if (script.app) |steps| steps.len else 0, fake_app.calls.items.len);
    return .{
        .code = code,
        .out = try allocator.dupe(u8, out.written()),
        .err = try allocator.dupe(u8, err.written()),
        .sent = try allocator.dupe(u8, recorder.sent.written()),
        .tools_sent = try allocator.dupe(u8, tool_recorder.sent.written()),
        .app_sent = try std.mem.join(allocator, "\n", fake_app.params.items),
    };
}

fn appState(comptime state: []const u8) FakeApp.Step {
    return .{ .method = "app.state", .reply = .{
        .result = "{\"windows\":[\"" ++ state ++ "\"]}",
    } };
}

/// The text goes first, then Enter as a key and not as part of the text.
fn expectTyped(sent: []const u8, comptime pane: []const u8, comptime text: []const u8) !void {
    const typed = "{\"pane_id\":\"" ++ pane ++ "\",\"text\":\"" ++ text ++ "\"}";
    try expectContains(sent, typed);
    const enter = try scripting.sendParams(testing.allocator, pane, .{ .key = try key_mod.parse("Enter") });
    defer testing.allocator.free(enter);
    try expectContains(sent[std.mem.indexOf(u8, sent, typed).? + typed.len ..], enter);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    std.debug.print("missing {s}\nin {s}\n", .{ needle, haystack });
    return error.TestExpectedContains;
}

test "tab new sends the directory, title and position to the daemon" {
    const result = try runScript(&.{
        "davinci", "tab", "new", "--window", "5", "--index", "1", "--title", "api", "--cwd", "/src",
    }, .{ .daemon = &.{ layout_reply, tab_created } });
    defer result.deinit();
    try result.expectOut("window " ++ window_5 ++ " tab " ++ tab_8 ++ " pane " ++ pane_9 ++ "\n");
    try expectContains(
        result.sent,
        "{\"window_id\":\"" ++ window_5 ++ "\",\"index\":1,\"title\":\"api\",\"pane\":{\"cwd\":\"/src\"}}",
    );
}

test "tab new picks the named pane's window, then the caller's, then the first" {
    const Case = struct { argv: []const []const u8, open_pane: ?[]const u8, window: []const u8 };
    for ([_]Case{
        .{ .argv = &.{ "davinci", "tab", "new" }, .open_pane = null, .window = window_1 },
        .{ .argv = &.{ "davinci", "tab", "new" }, .open_pane = pane_7, .window = window_5 },
        .{ .argv = &.{ "davinci", "tab", "new", "--pane", "3" }, .open_pane = pane_7, .window = window_1 },
        .{ .argv = &.{ "davinci", "tab", "new" }, .open_pane = "not an id", .window = window_1 },
    }) |case| {
        const result = try runScript(case.argv, .{
            .daemon = &.{ layout_reply, tab_created },
            .open_pane = case.open_pane,
        });
        defer result.deinit();
        try testing.expectEqual(exit_ok, result.code);
        try expectContains(result.out, case.window);
    }
}

test "tab new fills the tab, types the command everywhere and refreshes the app" {
    const result = try runScript(&.{
        "davinci", "tab", "new", "--count", "3", "--command", "make test", "--json",
    }, .{
        .daemon = &.{ layout_reply, tab_created, sent_ok, sent_ok },
        .tools = &.{
            // The tool finds the first pane, splits it twice, then types.
            .{ .method = .@"window.list", .reply = .{ .result = "{\"revision\":8,\"windows\":[{\"window_id\":\"" ++
                window_1 ++ "\",\"title\":\"\",\"tabs\":[{\"tab_id\":\"" ++ tab_8 ++
                "\",\"panes\":[{\"pane_id\":\"" ++ pane_9 ++ "\",\"kind\":\"terminal\"}]}]}]}" } },
            splitReply(pane_a, "9"),
            splitReply(pane_b, "10"),
            sent_ok,
            sent_ok,
            sent_ok,
            sent_ok,
        },
        // The app first shows the tab without its last pane.
        .app = &.{ synced, appState(window_1 ++ tab_8 ++ pane_a), appState(window_1 ++ tab_8 ++ pane_b) },
    });
    defer result.deinit();
    try result.expectOut("{\"window_id\":\"" ++ window_1 ++ "\",\"tab_id\":\"" ++ tab_8 ++
        "\",\"pane_id\":\"" ++ pane_9 ++ "\",\"pane_ids\":[\"" ++ pane_9 ++ "\",\"" ++ pane_a ++
        "\",\"" ++ pane_b ++ "\"],\"revision\":10}\n");
    try expectTyped(result.sent, pane_9, "make test");
    try expectTyped(result.tools_sent, pane_a, "make test");
    try expectTyped(result.tools_sent, pane_b, "make test");
}

test "tab new does not wait for a window the app does not show" {
    const result = try runScript(&.{ "davinci", "tab", "new" }, .{
        .daemon = &.{ layout_reply, tab_created },
        .app = &.{ synced, appState("") },
    });
    defer result.deinit();
    try testing.expectEqual(exit_ok, result.code);
}

test "tab close and move work on the daemon with the revision they looked up" {
    const closed = try runScript(&.{ "davinci", "tab", "close", "--pane", "7" }, .{
        .daemon = &.{ layout_reply, .{ .method = .@"tab.close", .reply = .{ .result = "{\"revision\":8}" } } },
    });
    defer closed.deinit();
    try closed.expectOut("closed tab " ++ tab_6 ++ "\n");
    try expectContains(closed.sent, "{\"tab_id\":\"" ++ tab_6 ++ "\",\"expected_revision\":7}");

    const moved_ok: Fake.Step = .{ .method = .@"tab.move", .reply = .{ .result = "{\"revision\":8}" } };
    const within = try runScript(&.{ "davinci", "tab", "move", "6", "0" }, .{
        .daemon = &.{ layout_reply, moved_ok },
    });
    defer within.deinit();
    try within.expectOut("moved tab " ++ tab_6 ++ "\n");
    try expectContains(within.sent, "\"window_id\":\"" ++ window_5 ++ "\",\"index\":0,\"expected_revision\":7}");

    const across = try runScript(&.{ "davinci", "session", "move", "6", "1", "--window", "1" }, .{
        .daemon = &.{ layout_reply, layout_reply, moved_ok },
    });
    defer across.deinit();
    try testing.expectEqual(exit_ok, across.code);
    try expectContains(across.sent, "\"window_id\":\"" ++ window_1 ++ "\",\"index\":1");
}

test "the app is refreshed for new panes and a new tab order only" {
    const moved_ok: Fake.Step = .{ .method = .@"tab.move", .reply = .{ .result = "{\"revision\":8}" } };
    const Case = struct { argv: []const []const u8, script: Script };
    for ([_]Case{
        .{
            // The app first shows the window without the new pane.
            .argv = &.{ "davinci", "split", "3", "--count", "1" },
            .script = .{
                .daemon = &.{layout_reply},
                .tools = &.{ layout_reply, splitReply(pane_a, "8") },
                .app = &.{ synced, appState(window_1), appState(window_1 ++ pane_a) },
            },
        },
        .{
            .argv = &.{ "davinci", "tab", "move", "6", "0" },
            .script = .{ .daemon = &.{ layout_reply, moved_ok }, .app = &.{synced} },
        },
        .{
            .argv = &.{ "davinci", "tab", "move", "6", "0", "--window", "1" },
            .script = .{ .daemon = &.{ layout_reply, layout_reply, moved_ok }, .app = &.{} },
        },
        .{
            .argv = &.{ "davinci", "tab", "close", "6" },
            .script = .{
                .daemon = &.{ layout_reply, .{ .method = .@"tab.close", .reply = .{ .result = "{\"revision\":8}" } } },
                .app = &.{},
            },
        },
    }) |case| {
        // runScript fails unless exactly these app calls are made.
        const result = try runScript(case.argv, case.script);
        defer result.deinit();
        try testing.expectEqual(exit_ok, result.code);
    }
}

test "tab and window commands the app owns" {
    const state = "{\"windows\":[{\"window_id\":\"" ++ window_1 ++ "\",\"title\":\"work\",\"tabs\":[{\"tab_id\":\"" ++
        tab_2 ++ "\",\"title\":\"orion\",\"panes\":[{\"pane_id\":\"" ++ pane_3 ++ "\"}]}]}]}";
    const Case = struct {
        argv: []const []const u8,
        daemon: []const Fake.Step = &.{},
        method: []const u8,
        reply: []const u8 = "{}",
        params: []const u8 = "{}",
        out: []const u8,
    };
    for ([_]Case{
        .{
            .argv = &.{ "davinci", "tab", "list" },
            .method = "app.state",
            .reply = state,
            .out = "tab 22222222 window 11111111 panes 1 orion\n",
        },
        .{
            .argv = &.{ "davinci", "session", "list", "--json" },
            .method = "app.state",
            .reply = state,
            .out = "{\"tabs\":[{\"window_id\":\"" ++ window_1 ++ "\",\"tab_id\":\"" ++ tab_2 ++
                "\",\"title\":\"orion\",\"pane_ids\":[\"" ++ pane_3 ++ "\"]}]}\n",
        },
        .{
            .argv = &.{ "davinci", "tab", "select", "--pane", "3" },
            .daemon = &.{layout_reply},
            .method = "session.select",
            .params = "{\"tab_id\":\"" ++ tab_2 ++ "\"}",
            .out = "selected tab " ++ tab_2 ++ "\n",
        },
        .{
            .argv = &.{ "davinci", "tab", "rename", "2", "build" },
            .daemon = &.{layout_reply},
            .method = "session.rename",
            .reply = "{\"tab_id\":\"" ++ tab_2 ++ "\",\"name\":\"build\"}",
            .params = "{\"tab_id\":\"" ++ tab_2 ++ "\",\"name\":\"build\"}",
            .out = "renamed tab " ++ tab_2 ++ " build\n",
        },
        .{
            .argv = &.{ "davinci", "window", "list" },
            .method = "app.state",
            .reply = state,
            .out = "window 11111111 tabs 1 work\n",
        },
        .{
            .argv = &.{ "davinci", "window", "new" },
            .method = "window.new",
            .reply = "{\"window_id\":\"" ++ window_5 ++ "\",\"tab_id\":\"" ++ tab_6 ++ "\",\"pane_id\":\"" ++ pane_7 ++ "\"}",
            .out = "window " ++ window_5 ++ " tab " ++ tab_6 ++ " pane " ++ pane_7 ++ "\n",
        },
        .{
            .argv = &.{ "davinci", "window", "select", "5" },
            .daemon = &.{layout_reply},
            .method = "window.select",
            .params = "{\"window_id\":\"" ++ window_5 ++ "\"}",
            .out = "selected window " ++ window_5 ++ "\n",
        },
        .{
            .argv = &.{ "davinci", "window", "close", "5" },
            .daemon = &.{layout_reply},
            .method = "window.close",
            .params = "{\"window_id\":\"" ++ window_5 ++ "\"}",
            .out = "closed window " ++ window_5 ++ "\n",
        },
        .{
            .argv = &.{ "davinci", "window", "rename", "5", "docs" },
            .daemon = &.{layout_reply},
            .method = "window.rename",
            .reply = "{\"window_id\":\"" ++ window_5 ++ "\",\"title\":\"docs\"}",
            .params = "{\"window_id\":\"" ++ window_5 ++ "\",\"title\":\"docs\"}",
            .out = "renamed window " ++ window_5 ++ " docs\n",
        },
        .{
            // A tab on another machine: this daemon has no such ID to look up.
            .argv = &.{ "davinci", "tab", "select", "ABCDEFABCDEFABCDEFABCDEFABCDEFAB" },
            .method = "session.select",
            .params = "{\"tab_id\":\"abcdefabcdefabcdefabcdefabcdefab\"}",
            .out = "selected tab abcdefabcdefabcdefabcdefabcdefab\n",
        },
        .{
            .argv = &.{ "davinci", "tab", "close", "ABCDEFABCDEFABCDEFABCDEFABCDEFAB" },
            .daemon = &.{layout_reply},
            .method = "tab.close",
            .params = "{\"tab_id\":\"abcdefabcdefabcdefabcdefabcdefab\"}",
            .out = "closed tab abcdefabcdefabcdefabcdefabcdefab\n",
        },
        .{
            .argv = &.{ "davinci", "--json", "window", "select", window_5 },
            .method = "window.select",
            .reply = "{\"window_id\":\"" ++ window_5 ++ "\",\"focused_pane\":\"" ++ pane_7 ++ "\"}",
            .params = "{\"window_id\":\"" ++ window_5 ++ "\"}",
            .out = "{\"window_id\":\"" ++ window_5 ++ "\",\"focused_pane\":\"" ++ pane_7 ++ "\"}\n",
        },
        .{
            .argv = &.{ "davinci", "window", "list", "--json" },
            .method = "app.state",
            .reply = state,
            .out = state ++ "\n",
        },
    }) |case| {
        const result = try runScript(case.argv, .{
            .daemon = case.daemon,
            .app = &.{.{ .method = case.method, .reply = .{ .result = case.reply } }},
        });
        defer result.deinit();
        try result.expectOut(case.out);
        try testing.expectEqualStrings(case.params, result.app_sent);
    }
}

test "tab list works without the app" {
    const result = try runScript(&.{ "davinci", "tab", "list" }, .{ .tools = &.{layout_reply} });
    defer result.deinit();
    try result.expectOut("tab 22222222 window 11111111 panes 1 \ntab 66666666 window 55555555 panes 1 \n");
}

test "new and split create several panes and run a command" {
    const window_created: Fake.Step = .{ .method = .@"window.create", .reply = .{
        .result = "{\"window_id\":\"" ++ window_5 ++ "\",\"tab_id\":\"" ++ tab_6 ++
            "\",\"pane_id\":\"" ++ pane_7 ++ "\",\"revision\":8}",
    } };
    const several = try runScript(&.{ "davinci", "new", "--count", "2", "--direction", "down", "--cwd", "/src" }, .{
        .daemon = &.{window_created},
        .tools = &.{ layout_reply, splitReply(pane_a, "9") },
    });
    defer several.deinit();
    try several.expectOut("window " ++ window_5 ++ " tab " ++ tab_6 ++ " pane " ++ pane_7 ++
        "\nnew pane " ++ pane_a ++ "\n");
    try expectContains(several.tools_sent, "\"pane_id\":\"" ++ pane_7 ++ "\",\"direction\":\"down\"");
    try expectContains(several.tools_sent, "\"cwd\":\"/src\"");

    // One pane asked for by number still lists its IDs.
    const one = try runScript(&.{ "davinci", "new", "--count", "1", "--json" }, .{ .daemon = &.{window_created} });
    defer one.deinit();
    try one.expectOut("{\"window_id\":\"" ++ window_5 ++ "\",\"tab_id\":\"" ++ tab_6 ++ "\",\"pane_id\":\"" ++
        pane_7 ++ "\",\"pane_ids\":[\"" ++ pane_7 ++ "\"],\"revision\":8}\n");

    const command = try runScript(&.{ "davinci", "new", "--command", "top" }, .{
        .daemon = &.{ window_created, sent_ok, sent_ok },
    });
    defer command.deinit();
    try command.expectOut("window " ++ window_5 ++ " tab " ++ tab_6 ++ " pane " ++ pane_7 ++ "\n");
    try expectTyped(command.sent, pane_7, "top");

    // Three panes as a grid go two ways, and in one direction only that way.
    const Case = struct { argv: []const []const u8, right: usize, down: usize };
    for ([_]Case{
        .{ .argv = &.{ "davinci", "split", "3", "--count", "2" }, .right = 1, .down = 1 },
        .{ .argv = &.{ "davinci", "split", "3", "down", "--count", "2" }, .right = 0, .down = 2 },
    }) |case| {
        const result = try runScript(case.argv, .{
            .daemon = &.{layout_reply},
            .tools = &.{ layout_reply, splitReply(pane_a, "8"), splitReply(pane_b, "9") },
        });
        defer result.deinit();
        try result.expectOut("new pane " ++ pane_a ++ "\nnew pane " ++ pane_b ++ "\n");
        try testing.expectEqual(case.right, std.mem.count(u8, result.tools_sent, "\"direction\":\"right\""));
        try testing.expectEqual(case.down, std.mem.count(u8, result.tools_sent, "\"direction\":\"down\""));
    }
}

test "tab, window and pane creation failures map to exit codes" {
    const no_windows: Fake.Step = .{ .method = .@"window.list", .reply = .{ .result = "{\"revision\":1,\"windows\":[]}" } };
    const conflict: Fake.Reply = .{ .failure = .{ .code = "revision_conflict", .message = "The layout changed." } };
    const Case = struct { argv: []const []const u8, script: Script, code: u8, err: []const u8 };
    for ([_]Case{
        .{
            .argv = &.{ "davinci", "tab", "new" },
            .script = .{ .daemon = &.{no_windows} },
            .code = exit_not_found,
            .err = "no window to add a tab to",
        },
        .{
            .argv = &.{ "davinci", "tab", "new", "--window", "9" },
            .script = .{ .daemon = &.{layout_reply} },
            .code = exit_not_found,
            .err = "no matching target",
        },
        .{
            .argv = &.{ "davinci", "tab", "new", "--index", "9" },
            .script = .{ .daemon = &.{ layout_reply, .{ .method = .@"tab.create", .reply = .{
                .failure = .{ .code = "invalid_params", .message = "The index is invalid." },
            } } } },
            .code = exit_usage,
            .err = "invalid_params",
        },
        .{
            .argv = &.{ "davinci", "tab", "new", "--count", "2" },
            .script = .{
                .daemon = &.{ layout_reply, tab_created },
                .tools = &.{.{ .method = .@"window.list", .reply = .{
                    .failure = .{ .code = "internal", .message = "gone" },
                } }},
            },
            .code = exit_error,
            .err = "could not resolve the pane",
        },
        .{
            .argv = &.{ "davinci", "tab", "close", "6" },
            .script = .{ .daemon = &.{ layout_reply, .{ .method = .@"tab.close", .reply = conflict } } },
            .code = exit_error,
            .err = "revision_conflict",
        },
        .{
            // No other machine to ask when the app isn't there.
            .argv = &.{ "davinci", "tab", "close", pane_a },
            .script = .{ .daemon = &.{layout_reply} },
            .code = exit_not_found,
            .err = "no matching target",
        },
        .{
            .argv = &.{ "davinci", "tab", "move", "6", "4" },
            .script = .{ .daemon = &.{ layout_reply, .{ .method = .@"tab.move", .reply = conflict } } },
            .code = exit_error,
            .err = "revision_conflict",
        },
        .{
            .argv = &.{ "davinci", "tab", "move", "6", "4", "--window", "9" },
            .script = .{ .daemon = &.{layout_reply} },
            .code = exit_not_found,
            .err = "no matching target",
        },
        .{
            .argv = &.{ "davinci", "tab", "list" },
            .script = .{ .tools = &.{.{ .method = .@"window.list", .reply = .{
                .failure = .{ .code = "internal", .message = "gone" },
            } }} },
            .code = exit_error,
            .err = "gone",
        },
        .{
            .argv = &.{ "davinci", "tab", "select", "6" },
            .script = .{ .daemon = &.{layout_reply} },
            .code = exit_not_found,
            .err = "the app is not running",
        },
        .{
            .argv = &.{ "davinci", "tab", "rename", "6", "Two Words" },
            .script = .{ .daemon = &.{layout_reply}, .app = &.{.{ .method = "session.rename", .reply = .{
                .failure = .{ .code = "invalid_params", .message = "Use one word with no spaces." },
            } }} },
            .code = exit_usage,
            .err = "Use one word with no spaces.",
        },
        .{
            .argv = &.{ "davinci", "window", "list" },
            .script = .{},
            .code = exit_not_found,
            .err = "the app is not running",
        },
        .{
            .argv = &.{ "davinci", "window", "new" },
            .script = .{ .app = &.{.{ .method = "window.new", .reply = .{
                .failure = .{ .code = "timeout", .message = "the window did not open" },
            } }} },
            .code = exit_timeout,
            .err = "the window did not open",
        },
        .{
            .argv = &.{ "davinci", "window", "select", window_5 },
            .script = .{
                .app = &.{.{ .method = "window.select", .reply = .{ .result = "{}" } }},
                .app_silent = true,
            },
            .code = exit_timeout,
            .err = "Timeout",
        },
        .{
            .argv = &.{ "davinci", "window", "close", window_5 },
            .script = .{ .app = &.{.{ .method = "window.close", .reply = .{
                .failure = .{ .code = "not_found", .message = "no such window" },
            } }} },
            .code = exit_not_found,
            .err = "no such window",
        },
        .{
            .argv = &.{ "davinci", "window", "select", "9" },
            .script = .{ .daemon = &.{layout_reply} },
            .code = exit_not_found,
            .err = "no matching target",
        },
        .{
            .argv = &.{ "davinci", "window", "rename", window_5, "docs" },
            .script = .{ .app = &.{.{ .method = "window.rename", .reply = .{
                .failure = .{ .code = "denied", .message = "needs_grant" },
            } }} },
            .code = exit_error,
            .err = "needs_grant",
        },
        .{
            .argv = &.{ "davinci", "split", "3", "--command", "top" },
            .script = .{
                .daemon = &.{layout_reply},
                .tools = &.{ layout_reply, .{ .method = .@"pane.split", .reply = .{
                    .failure = .{ .code = "limit_exceeded", .message = "too many panes" },
                } } },
            },
            .code = exit_error,
            .err = "too many panes",
        },
    }) |case| {
        const result = try runScript(case.argv, case.script);
        defer result.deinit();
        testing.expectEqual(case.code, result.code) catch |failure| {
            std.debug.print("{s} {s}: {s}\n", .{ case.argv[1], case.argv[2], result.err });
            return failure;
        };
        try testing.expectEqualStrings("", result.out);
        try expectContains(result.err, case.err);
    }
}

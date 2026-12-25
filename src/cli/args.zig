//! Command-line parsing for `davinci`. Pure: no I/O and no daemon access.

const std = @import("std");
const protocol = @import("protocol");
const key = @import("key.zig");
const scripting = @import("scripting.zig");

pub const Direction = enum {
    left,
    right,
    up,
    down,

    pub fn fromText(text: []const u8) ?Direction {
        return std.meta.stringToEnum(Direction, text);
    }
};

pub const Target = enum { pane, tab, window };

/// The most panes one command creates, the same limit as the agent tools.
pub const pane_count_max: u8 = 64;

pub const NewOptions = struct {
    title: ?[]const u8 = null,
    tab_title: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    /// Typed into every new pane, followed by Enter.
    command: ?[]const u8 = null,
    /// Null means one pane and the plain output.
    count: ?u8 = null,
    /// Where each further pane goes. Null lays them out as a grid.
    direction: ?Direction = null,
};

pub const SplitOptions = struct {
    pane: []const u8,
    direction: Direction = .right,
    /// Several panes and no direction given: lay them out as a grid.
    grid: bool = false,
    cwd: ?[]const u8 = null,
    command: ?[]const u8 = null,
    /// Null means one pane and the plain output.
    count: ?u8 = null,
};

/// A tab, named by its own ID or by a pane inside it.
pub const TabTarget = union(enum) {
    tab: []const u8,
    pane: []const u8,
};

pub const TabNewOptions = struct {
    /// The window to add to: this one, or the one that holds `pane`.
    window: ?[]const u8 = null,
    pane: ?[]const u8 = null,
    index: ?u32 = null,
    title: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    command: ?[]const u8 = null,
    count: u8 = 1,
    direction: ?Direction = null,
};

/// `davinci tab`, also spelled `davinci session`.
pub const TabCommand = union(enum) {
    list,
    new: TabNewOptions,
    close: TabTarget,
    select: TabTarget,
    rename: struct { target: TabTarget, name: []const u8 },
    move: struct { target: TabTarget, index: u32, window: ?[]const u8 = null },
};

pub const WindowCommand = union(enum) {
    list,
    new,
    close: []const u8,
    select: []const u8,
    rename: struct { window: []const u8, title: []const u8 },
};

pub const SendOptions = struct {
    pane: []const u8,
    text: ?[]const u8 = null,
    key: ?[]const u8 = null,
};

pub const ReadOptions = struct {
    pane: []const u8,
    source: scripting.Source = .screen,
    limit_bytes: ?u32 = null,
};

pub const WaitOptions = struct {
    pane: []const u8,
    kind: scripting.WaitKind,
    text: ?[]const u8 = null,
    timeout_ms: u32 = scripting.default_wait_timeout_ms,
};

pub const DoctorOptions = struct {
    /// App bundle to inspect. `--app` replaced the old overloading of
    /// `--bundle`, which now names the diagnostic archive.
    app: ?[]const u8 = null,
    diagnostic_bundle: bool = false,
    /// Null means the default `davinci-diagnostics-<seconds>.tar` in the
    /// working directory.
    bundle_path: ?[]const u8 = null,
};

pub const run_default_jobs: u8 = 4;
pub const run_max_targets: u8 = 64;
pub const run_default_timeout_ms: u32 = 10 * 60 * 1000;
pub const run_max_command_bytes: usize = 32 * 1024;

pub const RunOptions = struct {
    /// Comma-separated hosts after `--on`, or the one host from a leading
    /// `--on`. Null with `here` set means this Mac.
    hosts: ?[]const u8 = null,
    command: []const []const u8,
    here: bool = false,
    jobs: u8 = run_default_jobs,
    timeout_ms: u32 = run_default_timeout_ms,
};

pub const Command = union(enum) {
    help,
    help_agents,
    state: []const []const u8,
    actions: []const []const u8,
    action: []const []const u8,
    config: []const []const u8,
    mcp: []const []const u8,
    agent: []const []const u8,
    worktree: []const []const u8,
    setup: []const []const u8,
    machine: []const []const u8,
    new: NewOptions,
    ls,
    attach: struct { pane: []const u8 },
    split: SplitOptions,
    close: struct { id: []const u8, target: Target },
    undo: struct { closed_id: ?[]const u8 },
    tab: TabCommand,
    window: WindowCommand,
    open: struct { url: []const u8, title: ?[]const u8 = null },
    send: SendOptions,
    read: ReadOptions,
    wait: WaitOptions,
    status,
    stop,
    run: RunOptions,
    doctor: DoctorOptions,
    version,
};

pub const Parsed = struct {
    command: Command,
    json: bool = false,
    /// `--on <host>` runs the same command on a remote machine through the
    /// system SSH client. Nil means this Mac.
    on: ?[]const u8 = null,
};

pub const ParseError = error{
    UnknownCommand,
    UnknownOption,
    MissingValue,
    MissingArgument,
    UnexpectedArgument,
    InvalidDirection,
    InvalidId,
    InvalidUrl,
    InvalidValue,
    MissingWaitCondition,
    MissingTargets,
    MissingCommand,
    InvalidHost,
};

pub fn message(err: ParseError) []const u8 {
    return switch (err) {
        error.UnknownCommand => "unknown command",
        error.UnknownOption => "unknown option",
        error.MissingValue => "option needs a value",
        error.MissingArgument => "missing argument",
        error.UnexpectedArgument => "unexpected argument",
        error.InvalidDirection => "direction must be left, right, up or down",
        error.InvalidId => "an ID is 1 to 32 hexadecimal digits",
        error.InvalidUrl => "invalid URL",
        error.InvalidValue => "value is invalid for this option",
        error.MissingWaitCondition => "wait needs --exit, --text or --prompt",
        error.MissingTargets => "run needs --on <hosts> or --here",
        error.MissingCommand => "run needs -- followed by a command",
        error.InvalidHost => "host must be user@host without options, spaces or control characters",
    };
}

/// `args` includes argv[0].
pub fn parse(args: []const []const u8) ParseError!Parsed {
    var json = false;
    var on: ?[]const u8 = null;
    var index: usize = if (args.len == 0) 0 else 1;

    var name: ?[]const u8 = null;
    while (index < args.len) : (index += 1) {
        const token = args[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
            continue;
        }
        if (std.mem.eql(u8, token, "--on")) {
            if (on != null) return error.InvalidValue;
            if (index + 1 >= args.len) return error.MissingValue;
            index += 1;
            on = args[index];
            try validHost(on.?);
            continue;
        }
        if (std.mem.eql(u8, token, "--help") or std.mem.eql(u8, token, "-h") or std.mem.eql(u8, token, "help")) {
            if (std.mem.eql(u8, token, "help") and index + 1 < args.len and
                std.mem.eql(u8, args[index + 1], "agents"))
            {
                return .{ .command = .help_agents, .json = json, .on = on };
            }
            return .{ .command = .help, .json = json, .on = on };
        }
        if (std.mem.startsWith(u8, token, "-")) return error.UnknownOption;
        name = token;
        index += 1;
        break;
    }

    const command = name orelse return .{ .command = .help, .json = json, .on = on };
    var cursor: Cursor = .{ .args = args, .index = index };

    if (std.mem.eql(u8, command, "state")) {
        return .{ .command = .{ .state = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "actions")) {
        return .{ .command = .{ .actions = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "action")) {
        return .{ .command = .{ .action = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "config")) {
        return .{ .command = .{ .config = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "mcp")) {
        return .{ .command = .{ .mcp = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "agent")) {
        return .{ .command = .{ .agent = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "worktree")) {
        return .{ .command = .{ .worktree = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "setup")) {
        return .{ .command = .{ .setup = cursor.rest() }, .json = json, .on = on };
    }
    if (std.mem.eql(u8, command, "machine")) {
        return .{ .command = .{ .machine = cursor.rest() }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "new")) {
        var options: NewOptions = .{};
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--title")) {
                options.title = try cursor.value();
            } else if (std.mem.eql(u8, token, "--tab-title")) {
                options.tab_title = try cursor.value();
            } else if (std.mem.eql(u8, token, "--cwd")) {
                options.cwd = try cursor.value();
            } else if (std.mem.eql(u8, token, "--command")) {
                options.command = try commandValue(&cursor);
            } else if (std.mem.eql(u8, token, "--count")) {
                options.count = try countValue(&cursor);
            } else if (std.mem.eql(u8, token, "--direction")) {
                options.direction = try directionValue(&cursor);
            } else return error.UnknownOption;
        }
        if (options.direction != null) try validLine((options.count orelse 1) - 1);
        if (options.title) |title| try validText(title, protocol.limits.title_max);
        if (options.tab_title) |title| try validText(title, protocol.limits.title_max);
        if (options.cwd) |cwd| try validText(cwd, protocol.limits.path_max);
        return .{ .command = .{ .new = options }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "ls")) {
        try onlyJson(&cursor, &json);
        return .{ .command = .ls, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "status")) {
        try onlyJson(&cursor, &json);
        return .{ .command = .status, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "stop")) {
        try onlyJson(&cursor, &json);
        return .{ .command = .stop, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "run")) {
        var hosts: ?[]const u8 = null;
        var here = false;
        var jobs: u8 = run_default_jobs;
        var timeout: u32 = run_default_timeout_ms;
        var command_tokens: ?[]const []const u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--")) {
                command_tokens = cursor.rest();
                break;
            } else if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--here")) {
                if (here) return error.InvalidValue;
                here = true;
            } else if (std.mem.eql(u8, token, "--on")) {
                if (hosts != null) return error.InvalidValue;
                hosts = try cursor.value();
                try validHostList(hosts.?);
            } else if (std.mem.eql(u8, token, "--jobs")) {
                jobs = try parseU8(try cursor.value());
                if (jobs == 0 or jobs > run_max_targets) return error.InvalidValue;
            } else if (std.mem.eql(u8, token, "--timeout")) {
                timeout = try parseU32(try cursor.value());
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else return error.UnknownOption;
        }
        const tokens = command_tokens orelse return error.MissingCommand;
        if (tokens.len == 0) return error.MissingCommand;
        try validCommand(tokens);

        if (here and hosts != null) return error.InvalidValue;
        if (hosts != null and on != null) return error.InvalidValue;
        if (!here and hosts == null) {
            if (on) |global| {
                try validHostList(global);
                hosts = global;
            } else return error.MissingTargets;
        }
        return .{
            .command = .{ .run = .{
                .hosts = hosts,
                .command = tokens,
                .here = here,
                .jobs = jobs,
                .timeout_ms = timeout,
            } },
            .json = json,
            .on = null,
        };
    }

    if (std.mem.eql(u8, command, "doctor")) {
        var options: DoctorOptions = .{};
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--app")) {
                options.app = try cursor.value();
            } else if (std.mem.eql(u8, token, "--bundle")) {
                options.diagnostic_bundle = true;
                // The path is optional so `davinci doctor --bundle` alone
                // writes the default file. A following option is not a path.
                if (cursor.peek()) |next| {
                    if (next.len != 0 and next[0] != '-') options.bundle_path = cursor.next().?;
                }
            } else return error.UnknownOption;
        }
        if (options.app) |app| try validText(app, protocol.limits.path_max);
        if (options.bundle_path) |path| try validText(path, protocol.limits.path_max);
        return .{ .command = .{ .doctor = options }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "version")) {
        try onlyJson(&cursor, &json);
        return .{ .command = .version, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "attach")) {
        var pane: ?[]const u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (pane == null) {
                pane = token;
            } else return error.UnexpectedArgument;
        }
        const target = pane orelse return error.MissingArgument;
        try validIdPrefix(target);
        return .{ .command = .{ .attach = .{ .pane = target } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "split")) {
        var pane: ?[]const u8 = null;
        var direction: Direction = .right;
        var saw_direction = false;
        var cwd: ?[]const u8 = null;
        var command_text: ?[]const u8 = null;
        var count: ?u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--left")) {
                direction = .left;
                saw_direction = true;
            } else if (std.mem.eql(u8, token, "--right")) {
                direction = .right;
                saw_direction = true;
            } else if (std.mem.eql(u8, token, "--up")) {
                direction = .up;
                saw_direction = true;
            } else if (std.mem.eql(u8, token, "--down")) {
                direction = .down;
                saw_direction = true;
            } else if (std.mem.eql(u8, token, "--cwd")) {
                cwd = try cursor.value();
            } else if (std.mem.eql(u8, token, "--command")) {
                command_text = try commandValue(&cursor);
            } else if (std.mem.eql(u8, token, "--count")) {
                count = try countValue(&cursor);
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (pane == null) {
                pane = token;
            } else if (!saw_direction) {
                direction = Direction.fromText(token) orelse return error.InvalidDirection;
                saw_direction = true;
            } else return error.UnexpectedArgument;
        }
        const target = pane orelse return error.MissingArgument;
        try validIdPrefix(target);
        if (cwd) |path| try validText(path, protocol.limits.path_max);
        if (saw_direction) try validLine(count orelse 1);
        return .{ .command = .{ .split = .{
            .pane = target,
            .direction = direction,
            .grid = (count orelse 1) > 1 and !saw_direction,
            .cwd = cwd,
            .command = command_text,
            .count = count,
        } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "tab") or std.mem.eql(u8, command, "session")) {
        const tab = try parseTab(&cursor, &json);
        return .{ .command = .{ .tab = tab }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "window")) {
        const window = try parseWindow(&cursor, &json);
        return .{ .command = .{ .window = window }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "close")) {
        var id: ?[]const u8 = null;
        var target: Target = .pane;
        var saw_target = false;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--pane") or
                std.mem.eql(u8, token, "--tab") or
                std.mem.eql(u8, token, "--window"))
            {
                const next: Target = if (token[2] == 'p') .pane else if (token[2] == 't') .tab else .window;
                if (saw_target and target != next) return error.InvalidValue;
                target = next;
                saw_target = true;
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (id == null) {
                id = token;
            } else return error.UnexpectedArgument;
        }
        const value = id orelse return error.MissingArgument;
        try validIdPrefix(value);
        return .{ .command = .{ .close = .{ .id = value, .target = target } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "undo")) {
        var closed_id: ?[]const u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (closed_id == null) {
                closed_id = token;
            } else return error.UnexpectedArgument;
        }
        if (closed_id) |id| {
            if (id.len != 32) return error.InvalidId;
            try validIdPrefix(id);
        }
        return .{ .command = .{ .undo = .{ .closed_id = closed_id } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "open")) {
        var url: ?[]const u8 = null;
        var title: ?[]const u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--title")) {
                title = try cursor.value();
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (url == null) {
                url = token;
            } else return error.UnexpectedArgument;
        }
        const value = url orelse return error.MissingArgument;
        try validText(value, protocol.limits.url_max);
        if (value.len == 0 or std.mem.indexOf(u8, value, "://") == null and value[0] != '/')
            return error.InvalidUrl;
        if (title) |text| try validText(text, protocol.limits.title_max);
        return .{ .command = .{ .open = .{ .url = value, .title = title } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "send")) {
        var pane: ?[]const u8 = null;
        var text: ?[]const u8 = null;
        var key_spec: ?[]const u8 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--key")) {
                key_spec = try cursor.value();
            } else if (std.mem.eql(u8, token, "--text")) {
                text = try cursor.value();
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (pane == null) {
                pane = token;
            } else if (text == null and key_spec == null) {
                text = token;
            } else return error.UnexpectedArgument;
        }
        const target = pane orelse return error.MissingArgument;
        try validIdPrefix(target);
        if ((text == null) == (key_spec == null)) return error.InvalidValue;
        if (text) |value| try validText(value, protocol.limits.control_json_max);
        if (key_spec) |value| {
            _ = key.parse(value) catch return error.InvalidValue;
        }
        return .{ .command = .{ .send = .{ .pane = target, .text = text, .key = key_spec } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "read")) {
        var pane: ?[]const u8 = null;
        var source: scripting.Source = .screen;
        var saw_source = false;
        var limit: ?u32 = null;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--screen") or std.mem.eql(u8, token, "--history")) {
                const next: scripting.Source = if (std.mem.eql(u8, token, "--screen")) .screen else .history;
                if (saw_source and source != next) return error.InvalidValue;
                source = next;
                saw_source = true;
            } else if (std.mem.eql(u8, token, "--limit")) {
                limit = try parseU32(try cursor.value());
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (pane == null) {
                pane = token;
            } else return error.UnexpectedArgument;
        }
        const target = pane orelse return error.MissingArgument;
        try validIdPrefix(target);
        return .{ .command = .{ .read = .{
            .pane = target,
            .source = source,
            .limit_bytes = limit,
        } }, .json = json, .on = on };
    }

    if (std.mem.eql(u8, command, "wait")) {
        var pane: ?[]const u8 = null;
        var kind: ?scripting.WaitKind = null;
        var text: ?[]const u8 = null;
        var timeout: u32 = scripting.default_wait_timeout_ms;
        while (cursor.next()) |token| {
            if (std.mem.eql(u8, token, "--json")) {
                json = true;
            } else if (std.mem.eql(u8, token, "--exit") or std.mem.eql(u8, token, "--prompt")) {
                const next: scripting.WaitKind = if (std.mem.eql(u8, token, "--exit")) .exit else .prompt;
                if (kind != null and kind.? != next) return error.InvalidValue;
                kind = next;
            } else if (std.mem.eql(u8, token, "--text")) {
                if (kind != null and kind.? != .text) return error.InvalidValue;
                kind = .text;
                text = try cursor.value();
            } else if (std.mem.eql(u8, token, "--timeout")) {
                timeout = try parseU32(try cursor.value());
            } else if (std.mem.startsWith(u8, token, "-")) {
                return error.UnknownOption;
            } else if (pane == null) {
                pane = token;
            } else return error.UnexpectedArgument;
        }
        const target = pane orelse return error.MissingArgument;
        try validIdPrefix(target);
        const wait_kind = kind orelse return error.MissingWaitCondition;
        if (wait_kind == .text and (text == null or text.?.len == 0)) return error.InvalidValue;
        return .{ .command = .{ .wait = .{
            .pane = target,
            .kind = wait_kind,
            .text = text,
            .timeout_ms = timeout,
        } }, .json = json, .on = on };
    }

    return error.UnknownCommand;
}

const TabOp = enum { list, new, close, select, rename, move };
const WindowOp = enum { list, new, close, select, rename };

fn parseTab(cursor: *Cursor, json: *bool) ParseError!TabCommand {
    var buffer: [2][]const u8 = undefined;
    switch (try parseOp(TabOp, cursor, json)) {
        .list => {
            try onlyJson(cursor, json);
            return .list;
        },
        .new => return .{ .new = try parseTabNew(cursor, json) },
        .close => {
            const arguments = try tabArguments(cursor, json, buffer[0..1], null);
            return .{ .close = arguments.target };
        },
        .select => {
            const arguments = try tabArguments(cursor, json, buffer[0..1], null);
            return .{ .select = arguments.target };
        },
        .rename => {
            const arguments = try tabArguments(cursor, json, &buffer, null);
            const name = arguments.rest[0];
            try validName(name);
            return .{ .rename = .{ .target = arguments.target, .name = name } };
        },
        .move => {
            var window: ?[]const u8 = null;
            const arguments = try tabArguments(cursor, json, &buffer, &window);
            const index = try parseU32(arguments.rest[0]);
            if (window) |id| try validIdPrefix(id);
            return .{ .move = .{ .target = arguments.target, .index = index, .window = window } };
        },
    }
}

fn parseTabNew(cursor: *Cursor, json: *bool) ParseError!TabNewOptions {
    var options: TabNewOptions = .{};
    while (cursor.next()) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            json.* = true;
        } else if (std.mem.eql(u8, token, "--window")) {
            if (options.window != null) return error.InvalidValue;
            options.window = try cursor.value();
        } else if (std.mem.eql(u8, token, "--pane")) {
            if (options.pane != null) return error.InvalidValue;
            options.pane = try cursor.value();
        } else if (std.mem.eql(u8, token, "--index")) {
            options.index = try parseU32(try cursor.value());
        } else if (std.mem.eql(u8, token, "--title")) {
            options.title = try cursor.value();
        } else if (std.mem.eql(u8, token, "--cwd")) {
            options.cwd = try cursor.value();
        } else if (std.mem.eql(u8, token, "--command")) {
            options.command = try commandValue(cursor);
        } else if (std.mem.eql(u8, token, "--count")) {
            options.count = try countValue(cursor);
        } else if (std.mem.eql(u8, token, "--direction")) {
            options.direction = try directionValue(cursor);
        } else if (std.mem.startsWith(u8, token, "-")) {
            return error.UnknownOption;
        } else return error.UnexpectedArgument;
    }
    if (options.window != null and options.pane != null) return error.InvalidValue;
    if (options.window) |id| try validIdPrefix(id);
    if (options.pane) |id| try validIdPrefix(id);
    if (options.title) |title| try validText(title, protocol.limits.title_max);
    if (options.cwd) |cwd| try validText(cwd, protocol.limits.path_max);
    if (options.direction != null) try validLine(options.count - 1);
    return options;
}

fn parseWindow(cursor: *Cursor, json: *bool) ParseError!WindowCommand {
    var buffer: [2][]const u8 = undefined;
    switch (try parseOp(WindowOp, cursor, json)) {
        .list => {
            try onlyJson(cursor, json);
            return .list;
        },
        .new => {
            try onlyJson(cursor, json);
            return .new;
        },
        .close => {
            const given = try positionals(cursor, json, buffer[0..1], null, null);
            try validIdPrefix(given[0]);
            return .{ .close = given[0] };
        },
        .select => {
            const given = try positionals(cursor, json, buffer[0..1], null, null);
            try validIdPrefix(given[0]);
            return .{ .select = given[0] };
        },
        .rename => {
            const given = try positionals(cursor, json, &buffer, null, null);
            try validIdPrefix(given[0]);
            try validName(given[1]);
            return .{ .rename = .{ .window = given[0], .title = given[1] } };
        },
    }
}

fn parseOp(comptime Op: type, cursor: *Cursor, json: *bool) ParseError!Op {
    while (cursor.next()) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            json.* = true;
        } else if (std.mem.startsWith(u8, token, "-")) {
            return error.UnknownOption;
        } else return std.meta.stringToEnum(Op, token) orelse error.UnknownCommand;
    }
    return error.MissingArgument;
}

/// Fill `buffer` with the positionals of one op. `--pane` stands in for the
/// first of them. An option whose destination is null doesn't belong to the op.
fn positionals(
    cursor: *Cursor,
    json: *bool,
    buffer: [][]const u8,
    pane: ?*?[]const u8,
    window: ?*?[]const u8,
) ParseError![]const []const u8 {
    var len: usize = 0;
    var wanted = buffer.len;
    while (cursor.next()) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            json.* = true;
        } else if (pane != null and std.mem.eql(u8, token, "--pane")) {
            if (pane.?.* != null) return error.InvalidValue;
            pane.?.* = try cursor.value();
            wanted -= 1;
        } else if (window != null and std.mem.eql(u8, token, "--window")) {
            if (window.?.* != null) return error.InvalidValue;
            window.?.* = try cursor.value();
        } else if (std.mem.startsWith(u8, token, "-")) {
            return error.UnknownOption;
        } else if (len < buffer.len) {
            buffer[len] = token;
            len += 1;
        } else return error.UnexpectedArgument;
    }
    // `--pane` may come last, so the number is only known here.
    if (len < wanted) return error.MissingArgument;
    if (len > wanted) return error.UnexpectedArgument;
    return buffer[0..len];
}

const TabArguments = struct {
    target: TabTarget,
    /// The positionals after the tab's own ID.
    rest: []const []const u8,
};

fn tabArguments(cursor: *Cursor, json: *bool, buffer: [][]const u8, window: ?*?[]const u8) ParseError!TabArguments {
    var pane: ?[]const u8 = null;
    const given = try positionals(cursor, json, buffer, &pane, window);
    if (pane) |id| {
        try validIdPrefix(id);
        return .{ .target = .{ .pane = id }, .rest = given };
    }
    try validIdPrefix(given[0]);
    return .{ .target = .{ .tab = given[0] }, .rest = given[1..] };
}

fn commandValue(cursor: *Cursor) ParseError![]const u8 {
    const text = try cursor.value();
    if (text.len == 0) return error.InvalidValue;
    try validText(text, run_max_command_bytes);
    return text;
}

fn countValue(cursor: *Cursor) ParseError!u8 {
    const count = try parseU8(try cursor.value());
    if (count == 0 or count > pane_count_max) return error.InvalidValue;
    return count;
}

/// Splits in one direction nest, and the daemon limits how deep. Checked here
/// so that a line of panes doesn't stop halfway.
fn validLine(splits: u8) ParseError!void {
    if (splits > protocol.limits.split_depth_max) return error.InvalidValue;
}

fn directionValue(cursor: *Cursor) ParseError!Direction {
    return Direction.fromText(try cursor.value()) orelse error.InvalidDirection;
}

const Cursor = struct {
    args: []const []const u8,
    index: usize,

    fn peek(self: *Cursor) ?[]const u8 {
        if (self.index >= self.args.len) return null;
        return self.args[self.index];
    }

    fn next(self: *Cursor) ?[]const u8 {
        if (self.index >= self.args.len) return null;
        defer self.index += 1;
        return self.args[self.index];
    }

    fn value(self: *Cursor) ParseError![]const u8 {
        return self.next() orelse error.MissingValue;
    }

    /// Take every remaining token, leaving the cursor at the end.
    fn rest(self: *Cursor) []const []const u8 {
        const remaining = self.args[self.index..];
        self.index = self.args.len;
        return remaining;
    }
};

fn onlyJson(cursor: *Cursor, json: *bool) ParseError!void {
    while (cursor.next()) |token| {
        if (std.mem.eql(u8, token, "--json")) {
            json.* = true;
        } else if (std.mem.startsWith(u8, token, "-")) {
            return error.UnknownOption;
        } else return error.UnexpectedArgument;
    }
}

fn validHost(text: []const u8) ParseError!void {
    if (text.len == 0 or text.len > 255) return error.InvalidHost;
    if (text[0] == '-') return error.InvalidHost;
    if (std.mem.indexOfScalar(u8, text, '/') != null) return error.InvalidHost;
    for (text) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return error.InvalidHost;
    }
    const at = std.mem.lastIndexOfScalar(u8, text, '@');
    const address = if (at) |index| text[index + 1 ..] else text;
    if (address.len == 0) return error.InvalidHost;
    if (at) |index| {
        if (index == 0 or index + 1 == text.len) return error.InvalidHost;
    }
}

fn validHostList(text: []const u8) ParseError!void {
    var count: usize = 0;
    var start: usize = 0;
    while (true) {
        const comma = std.mem.indexOfScalarPos(u8, text, start, ',');
        const end = comma orelse text.len;
        const host = text[start..end];
        if (host.len == 0) return error.InvalidHost;
        try validHost(host);
        count += 1;
        if (count > run_max_targets) return error.InvalidValue;
        if (comma) |index| {
            start = index + 1;
        } else break;
    }
}

fn validCommand(tokens: []const []const u8) ParseError!void {
    var total: usize = 0;
    for (tokens) |token| {
        if (std.mem.indexOfScalar(u8, token, 0) != null) return error.InvalidValue;
        total += token.len;
        if (total > run_max_command_bytes) return error.InvalidValue;
    }
}

fn parseU8(text: []const u8) ParseError!u8 {
    if (text.len == 0) return error.InvalidValue;
    return std.fmt.parseInt(u8, text, 10) catch error.InvalidValue;
}

fn validText(text: []const u8, max: usize) ParseError!void {
    if (text.len > max or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidValue;
}

fn validName(text: []const u8) ParseError!void {
    if (text.len == 0) return error.InvalidValue;
    try validText(text, protocol.limits.title_max);
}

fn parseU32(text: []const u8) ParseError!u32 {
    if (text.len == 0) return error.InvalidValue;
    return std.fmt.parseInt(u32, text, 10) catch error.InvalidValue;
}

fn validIdPrefix(text: []const u8) ParseError!void {
    if (text.len == 0 or text.len > 32) return error.InvalidId;
    for (text) |byte| {
        if (!std.ascii.isHex(byte)) return error.InvalidId;
    }
}

const testing = std.testing;

fn parseArgs(comptime args: []const []const u8) ParseError!Parsed {
    return parse(args);
}

test "bare invocation and help" {
    try testing.expect((try parseArgs(&.{"davinci"})).command == .help);
    try testing.expect((try parseArgs(&.{ "davinci", "help" })).command == .help);
    try testing.expect((try parseArgs(&.{ "davinci", "--help" })).command == .help);
    try testing.expect((try parseArgs(&.{ "davinci", "-h" })).command == .help);
}

test "json is accepted before and after the command" {
    const before = try parseArgs(&.{ "davinci", "--json", "ls" });
    try testing.expect(before.json);
    const after = try parseArgs(&.{ "davinci", "ls", "--json" });
    try testing.expect(after.json);
    try testing.expect(after.command == .ls);
}

test "new parses optional values" {
    const parsed = try parseArgs(&.{ "davinci", "new", "--title", "work", "--tab-title", "shell", "--cwd", "/tmp", "--json" });
    try testing.expect(parsed.json);
    try testing.expectEqualStrings("work", parsed.command.new.title.?);
    try testing.expectEqualStrings("shell", parsed.command.new.tab_title.?);
    try testing.expectEqualStrings("/tmp", parsed.command.new.cwd.?);
}

test "split accepts a positional or flag direction" {
    const positional = try parseArgs(&.{ "davinci", "split", "abc", "down" });
    try testing.expectEqual(Direction.down, positional.command.split.direction);
    const flag = try parseArgs(&.{ "davinci", "split", "--up", "abc" });
    try testing.expectEqual(Direction.up, flag.command.split.direction);
    try testing.expectEqualStrings("abc", flag.command.split.pane);
    const default = try parseArgs(&.{ "davinci", "split", "abc" });
    try testing.expectEqual(Direction.right, default.command.split.direction);
}

test "close target defaults to pane and conflict is a usage error" {
    const pane = try parseArgs(&.{ "davinci", "close", "abc" });
    try testing.expectEqual(Target.pane, pane.command.close.target);
    const window = try parseArgs(&.{ "davinci", "close", "--window", "abc" });
    try testing.expectEqual(Target.window, window.command.close.target);
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "close", "--tab", "--window", "abc" }));
}

test "undo accepts no id or one full id" {
    const none = try parseArgs(&.{ "davinci", "undo" });
    try testing.expect(none.command.undo.closed_id == null);
    const full = "00000000000000000000000000000001";
    const one = try parseArgs(&.{ "davinci", "undo", full });
    try testing.expectEqualStrings(full, one.command.undo.closed_id.?);
    try testing.expectError(error.InvalidId, parseArgs(&.{ "davinci", "undo", "abc" }));
}

test "doctor selects an app and an optional diagnostic archive" {
    const default = try parseArgs(&.{ "davinci", "doctor" });
    try testing.expect(default.command.doctor.app == null);
    try testing.expect(!default.command.doctor.diagnostic_bundle);

    const app = try parseArgs(&.{ "davinci", "doctor", "--app", "/Applications/daVinci.app", "--json" });
    try testing.expectEqualStrings("/Applications/daVinci.app", app.command.doctor.app.?);
    try testing.expect(app.json);

    const bundle = try parseArgs(&.{ "davinci", "doctor", "--bundle", "--json" });
    try testing.expect(bundle.command.doctor.diagnostic_bundle);
    try testing.expect(bundle.command.doctor.bundle_path == null);
    try testing.expect(bundle.json);

    const path = try parseArgs(&.{ "davinci", "doctor", "--bundle", "/tmp/bundle.tar" });
    try testing.expectEqualStrings("/tmp/bundle.tar", path.command.doctor.bundle_path.?);
    try testing.expect(path.command.doctor.diagnostic_bundle);

    try testing.expectError(error.UnknownOption, parseArgs(&.{ "davinci", "doctor", "--wat" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{ "davinci", "doctor", "--app" }));
}

test "version accepts json and nothing else" {
    try testing.expect((try parseArgs(&.{ "davinci", "version" })).command == .version);
    try testing.expect((try parseArgs(&.{ "davinci", "version", "--json" })).json);
    try testing.expectError(error.UnexpectedArgument, parseArgs(&.{ "davinci", "version", "extra" }));
    try testing.expectError(error.UnknownOption, parseArgs(&.{ "davinci", "version", "--wat" }));
}

test "on selects a remote host before the command" {
    const remote = try parseArgs(&.{ "davinci", "--on", "you@mac.local", "ls", "--json" });
    try testing.expectEqualStrings("you@mac.local", remote.on.?);
    try testing.expect(remote.json);
    try testing.expect(remote.command == .ls);

    const beforeJson = try parseArgs(&.{ "davinci", "--json", "--on", "mac", "status" });
    try testing.expectEqualStrings("mac", beforeJson.on.?);
    try testing.expect(beforeJson.command == .status);

    const local = try parseArgs(&.{ "davinci", "ls" });
    try testing.expect(local.on == null);

    try testing.expectError(error.MissingValue, parseArgs(&.{ "davinci", "--on" }));
    try testing.expectError(error.InvalidHost, parseArgs(&.{ "davinci", "--on", "-oProxyCommand=x", "ls" }));
    try testing.expectError(error.InvalidHost, parseArgs(&.{ "davinci", "--on", "user@host name", "ls" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "--on", "a", "--on", "b", "ls" }));
}

test "usage failures" {
    try testing.expectError(error.UnknownCommand, parseArgs(&.{ "davinci", "wat" }));
    try testing.expectError(error.UnknownOption, parseArgs(&.{ "davinci", "ls", "--wat" }));
    try testing.expectError(error.MissingArgument, parseArgs(&.{ "davinci", "attach" }));
    try testing.expectError(error.MissingValue, parseArgs(&.{ "davinci", "new", "--title" }));
    try testing.expectError(error.UnexpectedArgument, parseArgs(&.{ "davinci", "status", "extra" }));
    try testing.expectError(error.InvalidId, parseArgs(&.{ "davinci", "attach", "zz" }));
    try testing.expectError(error.InvalidDirection, parseArgs(&.{ "davinci", "split", "abc", "sideways" }));
    try testing.expectError(error.InvalidUrl, parseArgs(&.{ "davinci", "open", "" }));
    try testing.expectError(error.MissingArgument, parseArgs(&.{ "davinci", "open" }));
}

test "send parses literal text or a key, never both" {
    const text = try parseArgs(&.{ "davinci", "send", "abcd", "echo hi", "--json" });
    try testing.expect(text.json);
    try testing.expectEqualStrings("abcd", text.command.send.pane);
    try testing.expectEqualStrings("echo hi", text.command.send.text.?);
    try testing.expect(text.command.send.key == null);

    const chord = try parseArgs(&.{ "davinci", "send", "--key", "C-c", "abcd" });
    try testing.expectEqualStrings("C-c", chord.command.send.key.?);
    try testing.expect(chord.command.send.text == null);

    const named = try parseArgs(&.{ "davinci", "send", "--text", "x", "abcd" });
    try testing.expectEqualStrings("x", named.command.send.text.?);

    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "send", "abcd" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "send", "abcd", "x", "--key", "Enter" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "send", "abcd", "--key", "NotAKey" }));
    try testing.expectError(error.MissingArgument, parseArgs(&.{ "davinci", "send", "--key", "Enter" }));
}

test "read selects a source and byte limit" {
    const screen = try parseArgs(&.{ "davinci", "read", "abcd" });
    try testing.expectEqual(scripting.Source.screen, screen.command.read.source);
    try testing.expect(screen.command.read.limit_bytes == null);

    const history = try parseArgs(&.{ "davinci", "read", "abcd", "--history", "--limit", "8" });
    try testing.expectEqual(scripting.Source.history, history.command.read.source);
    try testing.expectEqual(@as(u32, 8), history.command.read.limit_bytes.?);

    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "read", "abcd", "--screen", "--history" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "read", "abcd", "--limit", "x" }));
    try testing.expectError(error.MissingArgument, parseArgs(&.{ "davinci", "read", "--history" }));
}

test "wait needs exactly one condition and parses a timeout" {
    const exit = try parseArgs(&.{ "davinci", "wait", "abcd", "--exit", "--timeout", "250" });
    try testing.expectEqual(scripting.WaitKind.exit, exit.command.wait.kind);
    try testing.expectEqual(@as(u32, 250), exit.command.wait.timeout_ms);
    try testing.expect(exit.command.wait.text == null);

    const text = try parseArgs(&.{ "davinci", "wait", "abcd", "--text", "ready" });
    try testing.expectEqual(scripting.WaitKind.text, text.command.wait.kind);
    try testing.expectEqualStrings("ready", text.command.wait.text.?);

    const prompt = try parseArgs(&.{ "davinci", "wait", "--prompt", "abcd" });
    try testing.expectEqual(scripting.WaitKind.prompt, prompt.command.wait.kind);

    try testing.expectError(error.MissingWaitCondition, parseArgs(&.{ "davinci", "wait", "abcd" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "wait", "abcd", "--exit", "--prompt" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "wait", "abcd", "--text", "" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "wait", "abcd", "--timeout", "x", "--exit" }));
}

test "run needs explicit targets and a command after --" {
    const parsed = try parseArgs(&.{ "davinci", "run", "--on", "a,you@b,c", "--", "make", "test" });
    try testing.expectEqualStrings("a,you@b,c", parsed.command.run.hosts.?);
    try testing.expect(!parsed.command.run.here);
    try testing.expectEqual(@as(usize, 2), parsed.command.run.command.len);
    try testing.expectEqualStrings("make", parsed.command.run.command[0]);
    try testing.expectEqual(@as(u8, run_default_jobs), parsed.command.run.jobs);
    try testing.expectEqual(@as(u32, run_default_timeout_ms), parsed.command.run.timeout_ms);

    const here = try parseArgs(&.{ "davinci", "run", "--here", "--jobs", "2", "--timeout", "500", "--", "echo", "hi" });
    try testing.expect(here.command.run.here);
    try testing.expect(here.command.run.hosts == null);
    try testing.expectEqual(@as(u8, 2), here.command.run.jobs);
    try testing.expectEqual(@as(u32, 500), here.command.run.timeout_ms);

    const leading = try parseArgs(&.{ "davinci", "--on", "a,b", "run", "--", "true" });
    try testing.expectEqualStrings("a,b", leading.command.run.hosts.?);
    try testing.expect(leading.on == null);

    try testing.expectError(error.MissingTargets, parseArgs(&.{ "davinci", "run", "--", "true" }));
    try testing.expectError(error.MissingCommand, parseArgs(&.{ "davinci", "run", "--on", "a" }));
    try testing.expectError(error.MissingCommand, parseArgs(&.{ "davinci", "run", "--on", "a", "--" }));
    try testing.expectError(error.InvalidHost, parseArgs(&.{ "davinci", "run", "--on", "a,,b", "--", "true" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "run", "--on", "a", "--here", "--", "true" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "--on", "a", "run", "--on", "b", "--", "true" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "run", "--on", "a", "--jobs", "0", "--", "true" }));
    try testing.expectError(error.InvalidValue, parseArgs(&.{ "davinci", "run", "--on", "a", "--jobs", "65", "--", "true" }));
    try testing.expectError(error.UnknownOption, parseArgs(&.{ "davinci", "run", "--on", "a", "echo", "hi" }));
}

/// Parse `prefix` followed by `rest`, both without argv[0].
fn parseLine(prefix: []const []const u8, rest: []const []const u8) ParseError!Parsed {
    var args: [32][]const u8 = undefined;
    args[0] = "davinci";
    @memcpy(args[1..][0..prefix.len], prefix);
    @memcpy(args[1 + prefix.len ..][0..rest.len], rest);
    return parse(args[0 .. 1 + prefix.len + rest.len]);
}

fn printLine(prefix: []const []const u8, rest: []const []const u8) void {
    std.debug.print("line:", .{});
    for (prefix) |arg| std.debug.print(" '{s}'", .{arg[0..@min(arg.len, 40)]});
    for (rest) |arg| std.debug.print(" '{s}'", .{arg[0..@min(arg.len, 40)]});
    std.debug.print("\n", .{});
}

fn expectCommand(expected: Command, prefix: []const []const u8, rest: []const []const u8) !void {
    errdefer printLine(prefix, rest);
    const parsed = try parseLine(prefix, rest);
    try testing.expectEqualDeep(expected, parsed.command);
    try testing.expect(!parsed.json);
}

fn expectFailures(expected: ParseError, prefix: []const []const u8, lines: []const []const []const u8) !void {
    for (lines) |line| {
        errdefer printLine(prefix, line);
        try testing.expectError(expected, parseLine(prefix, line));
    }
}

test "new parses command, count and direction" {
    try expectCommand(.{ .new = .{} }, &.{"new"}, &.{});
    try expectCommand(
        .{ .new = .{ .title = "work", .command = "make test", .count = 3, .direction = .down } },
        &.{"new"},
        &.{ "--command", "make test", "--count", "3", "--title", "work", "--direction", "down" },
    );
}

test "split lays out several panes as a grid unless a direction is given" {
    const Case = struct { []const []const u8, SplitOptions };
    for ([_]Case{
        .{ &.{"abc"}, .{ .pane = "abc" } },
        .{ &.{ "abc", "--count", "1" }, .{ .pane = "abc", .count = 1 } },
        .{ &.{ "abc", "--count", "3" }, .{ .pane = "abc", .count = 3, .grid = true } },
        .{ &.{ "--count", "3", "abc", "right" }, .{ .pane = "abc", .count = 3 } },
        .{ &.{ "abc", "--count", "3", "up" }, .{ .pane = "abc", .count = 3, .direction = .up } },
        .{ &.{ "abc", "--count", "3", "--right" }, .{ .pane = "abc", .count = 3 } },
        .{ &.{ "--down", "abc", "--count", "3" }, .{ .pane = "abc", .count = 3, .direction = .down } },
        .{
            &.{ "--cwd", "/tmp", "abc", "--command", "ls", "left" },
            .{ .pane = "abc", .direction = .left, .cwd = "/tmp", .command = "ls" },
        },
    }) |case| try expectCommand(.{ .split = case[1] }, &.{"split"}, case[0]);
    try expectFailures(error.UnknownOption, &.{ "split", "abc" }, &.{ &.{ "--direction", "up" }, &.{ "--title", "t" } });
}

test "tab and session parse every op" {
    const Case = struct { []const []const u8, TabCommand };
    const cases = [_]Case{
        .{ &.{"list"}, .list },
        .{ &.{"new"}, .{ .new = .{} } },
        .{
            &.{ "new", "--window", "a1", "--index", "2", "--title", "t", "--cwd", "/tmp", "--command", "ls", "--count", "4", "--direction", "up" },
            .{ .new = .{ .window = "a1", .index = 2, .title = "t", .cwd = "/tmp", .command = "ls", .count = 4, .direction = .up } },
        },
        .{ &.{ "new", "--pane", "b2" }, .{ .new = .{ .pane = "b2" } } },
        .{ &.{ "close", "a1" }, .{ .close = .{ .tab = "a1" } } },
        .{ &.{ "close", "--pane", "b2" }, .{ .close = .{ .pane = "b2" } } },
        .{ &.{ "select", "a1" }, .{ .select = .{ .tab = "a1" } } },
        .{ &.{ "select", "--pane", "b2" }, .{ .select = .{ .pane = "b2" } } },
        .{ &.{ "rename", "a1", "my tab" }, .{ .rename = .{ .target = .{ .tab = "a1" }, .name = "my tab" } } },
        .{ &.{ "rename", "--pane", "b2", "n" }, .{ .rename = .{ .target = .{ .pane = "b2" }, .name = "n" } } },
        .{ &.{ "rename", "n", "--pane", "b2" }, .{ .rename = .{ .target = .{ .pane = "b2" }, .name = "n" } } },
        .{ &.{ "move", "a1", "0" }, .{ .move = .{ .target = .{ .tab = "a1" }, .index = 0 } } },
        .{ &.{ "move", "--window", "c3", "a1", "5" }, .{ .move = .{ .target = .{ .tab = "a1" }, .index = 5, .window = "c3" } } },
        .{ &.{ "move", "a1", "--window", "c3", "5" }, .{ .move = .{ .target = .{ .tab = "a1" }, .index = 5, .window = "c3" } } },
        .{ &.{ "move", "a1", "5", "--window", "c3" }, .{ .move = .{ .target = .{ .tab = "a1" }, .index = 5, .window = "c3" } } },
        .{ &.{ "move", "--pane", "b2", "5" }, .{ .move = .{ .target = .{ .pane = "b2" }, .index = 5 } } },
        .{ &.{ "move", "--window", "c3", "5", "--pane", "b2" }, .{ .move = .{ .target = .{ .pane = "b2" }, .index = 5, .window = "c3" } } },
    };
    for ([_][]const u8{ "tab", "session" }) |name| {
        for (cases) |case| try expectCommand(.{ .tab = case[1] }, &.{name}, case[0]);
    }
}

test "window parses every op" {
    const Case = struct { []const []const u8, WindowCommand };
    for ([_]Case{
        .{ &.{"list"}, .list },
        .{ &.{"new"}, .new },
        .{ &.{ "close", "a1" }, .{ .close = "a1" } },
        .{ &.{ "select", "a1" }, .{ .select = "a1" } },
        .{ &.{ "rename", "a1", "my window" }, .{ .rename = .{ .window = "a1", .title = "my window" } } },
    }) |case| try expectCommand(.{ .window = case[1] }, &.{"window"}, case[0]);
}

test "json is accepted in every position" {
    for ([_][]const []const u8{
        &.{"new"},
        &.{ "split", "a1", "up" },
        &.{ "tab", "list" },
        &.{ "tab", "new" },
        &.{ "tab", "close", "a1" },
        &.{ "tab", "select", "a1" },
        &.{ "tab", "rename", "a1", "n" },
        &.{ "session", "move", "a1", "2" },
        &.{ "window", "list" },
        &.{ "window", "new" },
        &.{ "window", "close", "a1" },
        &.{ "window", "select", "a1" },
        &.{ "window", "rename", "a1", "n" },
    }) |line| {
        const plain = try parseLine(line, &.{});
        for (0..line.len + 1) |at| {
            var args: [8][]const u8 = undefined;
            @memcpy(args[0..at], line[0..at]);
            args[at] = "--json";
            const parsed = try parseLine(args[0 .. at + 1], line[at..]);
            try testing.expect(parsed.json);
            try testing.expectEqualDeep(plain.command, parsed.command);
        }
    }
}

test "a remote host applies to tab and window" {
    for ([_][]const u8{ "tab", "session", "window" }) |name| {
        const parsed = try parseLine(&.{ "--on", "mac" }, &.{ name, "list" });
        try testing.expectEqualStrings("mac", parsed.on.?);
    }
}

test "new, split and tab new share the limits of count, command and cwd" {
    const path: [protocol.limits.path_max + 1]u8 = @splat('p');
    const text: [run_max_command_bytes + 1]u8 = @splat('c');
    for ([_][]const []const u8{ &.{"new"}, &.{ "split", "a1" }, &.{ "tab", "new" } }) |prefix| {
        for ([_][]const u8{ "1", "64" }) |count| _ = try parseLine(prefix, &.{ "--count", count });
        _ = try parseLine(prefix, &.{ "--cwd", path[1..], "--command", text[1..] });
        try expectFailures(error.InvalidValue, prefix, &.{
            &.{ "--count", "0" },
            &.{ "--count", "65" },
            &.{ "--count", "256" },
            &.{ "--count", "x" },
            &.{ "--count", "-1" },
            &.{ "--count", "" },
            &.{ "--cwd", &path },
            &.{ "--cwd", "a\x00b" },
            &.{ "--command", &text },
            &.{ "--command", "a\x00b" },
            &.{ "--command", "" },
        });
        try expectFailures(error.MissingValue, prefix, &.{ &.{"--count"}, &.{"--cwd"}, &.{"--command"} });
    }
    for ([_][]const []const u8{ &.{"new"}, &.{ "tab", "new" } }) |prefix| {
        try expectFailures(error.InvalidDirection, prefix, &.{ &.{ "--direction", "sideways" }, &.{ "--direction", "" } });
        try expectFailures(error.MissingValue, prefix, &.{&.{"--direction"}});
    }
}

test "a line of panes stops at the daemon's split depth" {
    // `split` nests every new pane, the others start from one that is there.
    try testing.expectEqual(32, protocol.limits.split_depth_max);
    const Case = struct { prefix: []const []const u8, most: []const u8, over: []const u8 };
    for ([_]Case{
        .{ .prefix = &.{ "new", "--direction", "up", "--count" }, .most = "33", .over = "34" },
        .{ .prefix = &.{ "tab", "new", "--direction", "up", "--count" }, .most = "33", .over = "34" },
        .{ .prefix = &.{ "split", "a1", "right", "--count" }, .most = "32", .over = "33" },
        .{ .prefix = &.{ "split", "a1", "--up", "--count" }, .most = "32", .over = "33" },
    }) |case| {
        _ = try parseLine(case.prefix, &.{case.most});
        try expectFailures(error.InvalidValue, case.prefix, &.{&.{case.over}});
    }
}

test "tab and window names are bounded text" {
    const long: [protocol.limits.title_max + 1]u8 = @splat('n');
    const title: []const []const u8 = &.{ "tab", "new", "--title" };
    _ = try parseLine(title, &.{long[1..]});
    _ = try parseLine(title, &.{""});
    try expectFailures(error.InvalidValue, title, &.{ &.{&long}, &.{"a\x00b"} });
    for ([_][]const []const u8{
        &.{ "tab", "rename", "a1" },
        &.{ "tab", "rename", "--pane", "b2" },
        &.{ "window", "rename", "a1" },
    }) |prefix| {
        _ = try parseLine(prefix, &.{long[1..]});
        try expectFailures(error.InvalidValue, prefix, &.{ &.{&long}, &.{"a\x00b"}, &.{""} });
    }
}

test "tab usage failures" {
    for ([_][]const u8{ "tab", "session" }) |name| {
        try expectFailures(error.MissingArgument, &.{name}, &.{
            &.{},
            &.{"--json"},
            &.{"close"},
            &.{"select"},
            &.{"rename"},
            &.{ "rename", "a1" },
            &.{ "rename", "--pane", "b2" },
            &.{"move"},
            &.{ "move", "a1" },
            &.{ "move", "--pane", "b2" },
        });
        try expectFailures(error.UnexpectedArgument, &.{name}, &.{
            &.{ "list", "x" },
            &.{ "new", "x" },
            &.{ "close", "a1", "x" },
            &.{ "close", "a1", "--pane", "b2" },
            &.{ "select", "a1", "x" },
            &.{ "select", "--pane", "b2", "a1" },
            &.{ "rename", "a1", "n", "x" },
            &.{ "rename", "a1", "n", "--pane", "b2" },
            &.{ "move", "a1", "1", "x" },
            &.{ "move", "--pane", "b2", "a1", "1" },
        });
        try expectFailures(error.UnknownCommand, &.{name}, &.{ &.{"wat"}, &.{""} });
        try expectFailures(error.InvalidId, &.{name}, &.{
            &.{ "new", "--window", "zz" },
            &.{ "new", "--pane", "zz" },
            &.{ "close", "" },
            &.{ "close", "--pane", "zz" },
            &.{ "select", "zz" },
            &.{ "select", "--pane", "zz" },
            &.{ "rename", "zz", "n" },
            &.{ "rename", "--pane", "zz", "n" },
            &.{ "move", "zz", "1" },
            &.{ "move", "--pane", "zz", "1" },
            &.{ "move", "a1", "1", "--window", "zz" },
        });
        try expectFailures(error.InvalidValue, &.{name}, &.{
            &.{ "new", "--window", "a1", "--pane", "b2" },
            &.{ "new", "--window", "a1", "--window", "c3" },
            &.{ "move", "a1", "1", "--window", "a1", "--window", "c3" },
            &.{ "new", "--pane", "b2", "--pane", "b2" },
            &.{ "close", "--pane", "b2", "--pane", "b2" },
            &.{ "select", "--pane", "b2", "--pane", "b2" },
            &.{ "rename", "--pane", "b2", "--pane", "b2", "n" },
            &.{ "move", "--pane", "b2", "--pane", "b2", "1" },
            &.{ "new", "--index", "x" },
            &.{ "new", "--index", "4294967296" },
            &.{ "move", "a1", "x" },
            &.{ "move", "a1", "" },
        });
        try expectFailures(error.MissingValue, &.{name}, &.{
            &.{ "new", "--window" },
            &.{ "new", "--pane" },
            &.{ "new", "--index" },
            &.{ "new", "--title" },
            &.{ "close", "--pane" },
            &.{ "select", "--pane" },
            &.{ "rename", "--pane" },
            &.{ "move", "--pane" },
            &.{ "move", "a1", "1", "--window" },
        });
    }
}

test "window usage failures" {
    try expectFailures(error.MissingArgument, &.{"window"}, &.{
        &.{},
        &.{"--json"},
        &.{"close"},
        &.{"select"},
        &.{"rename"},
        &.{ "rename", "a1" },
    });
    try expectFailures(error.UnexpectedArgument, &.{"window"}, &.{
        &.{ "list", "x" },
        &.{ "new", "x" },
        &.{ "close", "a1", "x" },
        &.{ "select", "a1", "x" },
        &.{ "rename", "a1", "n", "x" },
    });
    try expectFailures(error.UnknownCommand, &.{"window"}, &.{ &.{"wat"}, &.{"move"} });
    try expectFailures(error.InvalidId, &.{"window"}, &.{
        &.{ "close", "zz" },
        &.{ "select", "000000000000000000000000000000001" },
        &.{ "rename", "zz", "n" },
    });
}

test "an option of another op is unknown" {
    const Case = struct { line: []const []const u8, accepted: []const []const u8 = &.{} };
    const options = [_][]const u8{ "--wat", "--pane", "--window", "--index", "--title", "--cwd", "--command", "--count", "--direction" };
    for ([_]Case{
        .{ .line = &.{"tab"} },
        .{ .line = &.{"session"} },
        .{ .line = &.{"window"} },
        .{ .line = &.{ "tab", "list" } },
        .{ .line = &.{ "tab", "new" }, .accepted = options[1..] },
        .{ .line = &.{ "tab", "close", "a1" }, .accepted = &.{"--pane"} },
        .{ .line = &.{ "tab", "select", "a1" }, .accepted = &.{"--pane"} },
        .{ .line = &.{ "tab", "rename", "a1", "n" }, .accepted = &.{"--pane"} },
        .{ .line = &.{ "tab", "move", "a1", "1" }, .accepted = &.{ "--pane", "--window" } },
        .{ .line = &.{ "window", "list" } },
        .{ .line = &.{ "window", "new" } },
        .{ .line = &.{ "window", "close", "a1" } },
        .{ .line = &.{ "window", "select", "a1" } },
        .{ .line = &.{ "window", "rename", "a1", "n" } },
    }) |case| {
        for (options) |option| {
            const accepted = for (case.accepted) |name| {
                if (std.mem.eql(u8, name, option)) break true;
            } else false;
            if (!accepted) try expectFailures(error.UnknownOption, case.line, &.{&.{ option, "1" }});
        }
    }
}

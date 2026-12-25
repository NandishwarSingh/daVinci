//! `davinci setup`: add the MCP server and the daVinci skill to a harness
//! (Claude Code, Codex or opencode). Prints what it would do; `--apply` does it.
//!
//! The command is idempotent and re-points a daVinci entry whose CLI path
//! changed. Only the daVinci-owned entry in each harness config is replaced;
//! every other byte of the file stays as it was. The first change to a file
//! leaves a `<file>.bak` copy beside it. A config that is a symlink stays one:
//! the file it leads to is written, and the copy goes beside the link.

const std = @import("std");
const agents = @import("agents.zig");

pub const exit_ok: u8 = 0;
pub const exit_error: u8 = 1;
pub const exit_usage: u8 = 2;

pub const Options = struct {
    io: std.Io,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
    home: ?[]const u8 = null,
    executable: ?[]const u8 = null,
    skill_path: ?[]const u8 = null,
    apply: bool = false,
    force: bool = false,
    probe_commands: bool = true,
};

const Harness = enum { claude, codex, opencode };

var last_exit_code: u8 = exit_ok;
var temp_serial: u64 = 0;

pub fn lastExitCode() u8 {
    return last_exit_code;
}

pub fn run(allocator: std.mem.Allocator, args: []const []const u8, out: *std.Io.Writer) !void {
    const io = agents.configuredIo();
    var err_buffer: [4096]u8 = undefined;
    var err_writer = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    defer err_writer.interface.flush() catch {};
    const code = runWith(allocator, args, .{ .io = io, .out = out, .err = &err_writer.interface });
    last_exit_code = code;
    if (code != exit_ok) return error.CommandFailed;
}

pub fn runWith(allocator: std.mem.Allocator, argv: []const []const u8, base: Options) u8 {
    var options = base;
    var harness: ?Harness = null;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--apply")) {
            options.apply = true;
        } else if (std.mem.eql(u8, token, "--force")) {
            options.force = true;
        } else if (std.mem.eql(u8, token, "--help") or std.mem.eql(u8, token, "-h")) {
            options.out.writeAll("Usage: davinci setup claude|codex|opencode [--apply] [--force]\n") catch {};
            return exit_ok;
        } else if (std.mem.startsWith(u8, token, "-")) {
            options.err.print("davinci: unknown option {s}\n", .{token}) catch {};
            return exit_usage;
        } else if (harness == null) {
            harness = std.meta.stringToEnum(Harness, token) orelse {
                options.err.print("davinci: setup needs claude, codex or opencode\n", .{}) catch {};
                return exit_usage;
            };
        } else {
            options.err.writeAll("davinci: setup takes one harness\n") catch {};
            return exit_usage;
        }
    }
    const chosen = harness orelse {
        options.err.writeAll("davinci: setup needs claude, codex or opencode\n") catch {};
        return exit_usage;
    };
    return setupOne(allocator, chosen, options);
}

fn setupOne(allocator: std.mem.Allocator, harness: Harness, options: Options) u8 {
    const home = homeDir(allocator, options) catch {
        options.err.writeAll("davinci: cannot find the home directory\n") catch {};
        return exit_error;
    };
    defer allocator.free(home);
    const executable = executablePath(allocator, options) catch {
        options.err.writeAll("davinci: cannot find the davinci executable\n") catch {};
        return exit_error;
    };
    defer allocator.free(executable);
    const skill = locateSkill(allocator, options) catch {
        options.err.writeAll("davinci: cannot find skills/davinci/SKILL.md; set DAVINCI_SKILL or run from the repository\n") catch {};
        return exit_error;
    };
    defer allocator.free(skill);
    const skill_text = readFile(allocator, options.io, skill) catch null orelse {
        options.err.writeAll("davinci: cannot read the daVinci skill\n") catch {};
        return exit_error;
    };
    defer allocator.free(skill_text);

    const config_code = switch (harness) {
        .claude => setupClaude(allocator, options, home, executable),
        .codex => setupCodex(allocator, options, home, executable),
        .opencode => setupOpencode(allocator, options, home, executable),
    };
    if (config_code != exit_ok) return config_code;
    return installSkills(allocator, options, home, skill_text);
}

fn installSkills(allocator: std.mem.Allocator, options: Options, home: []const u8, text: []const u8) u8 {
    const destinations = [_][]const []const u8{
        &.{ ".claude", "skills", "davinci" },
        &.{ ".agents", "skills", "davinci" },
        &.{ ".config", "opencode", "skills", "davinci" },
    };
    for (destinations) |parts| {
        var path = allocator.dupe(u8, home) catch return exit_error;
        defer allocator.free(path);
        for (parts) |part| {
            const next = std.fs.path.join(allocator, &.{ path, part }) catch return exit_error;
            allocator.free(path);
            path = next;
        }
        if (!copySkill(allocator, options, path, text)) {
            options.err.print("davinci: could not write the skill to {s}\n", .{path}) catch {};
            return exit_error;
        }
    }
    return exit_ok;
}

fn homeDir(allocator: std.mem.Allocator, options: Options) ![]u8 {
    if (options.home) |home| return allocator.dupe(u8, home);
    if (std.c.getenv("HOME")) |value| return allocator.dupe(u8, std.mem.span(value));
    return error.NoHome;
}

fn executablePath(allocator: std.mem.Allocator, options: Options) ![]u8 {
    if (options.executable) |exe| return allocator.dupe(u8, exe);
    const path = try std.process.executablePathAlloc(options.io, allocator);
    defer allocator.free(path);
    return allocator.dupe(u8, path);
}

fn locateSkill(allocator: std.mem.Allocator, options: Options) ![]u8 {
    if (options.skill_path) |path| return allocator.dupe(u8, path);
    if (std.c.getenv("DAVINCI_SKILL")) |value| {
        const text = std.mem.span(value);
        if (text.len != 0) return allocator.dupe(u8, text);
    }
    const cwd_path = "skills/davinci/SKILL.md";
    if (std.Io.Dir.cwd().statFile(options.io, cwd_path, .{})) |_| {
        return allocator.dupe(u8, cwd_path);
    } else |_| {}
    if (std.process.executablePathAlloc(options.io, allocator)) |exe| {
        defer allocator.free(exe);
        const dir = std.fs.path.dirname(exe) orelse "";
        const candidates = [_][]const u8{
            try std.fmt.allocPrint(allocator, "{s}/../skills/davinci/SKILL.md", .{dir}),
            try std.fmt.allocPrint(allocator, "{s}/../../skills/davinci/SKILL.md", .{dir}),
            try std.fmt.allocPrint(allocator, "{s}/../Resources/skills/davinci/SKILL.md", .{dir}),
            try std.fmt.allocPrint(allocator, "{s}/../../Resources/skills/davinci/SKILL.md", .{dir}),
        };
        defer for (candidates) |candidate| allocator.free(candidate);
        for (candidates) |candidate| {
            if (std.Io.Dir.cwd().statFile(options.io, candidate, .{})) |_| {
                return allocator.dupe(u8, candidate);
            } else |_| {}
        }
    } else |_| {}
    return error.SkillNotFound;
}

fn readFile(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch |failure| switch (failure) {
        error.FileNotFound, error.NotDir => null,
        else => return failure,
    };
}

fn ensureParent(io: std.Io, path: []const u8) !void {
    if (std.fs.path.dirname(path)) |dir| {
        std.Io.Dir.cwd().createDirPath(io, dir) catch {};
    }
}

fn writeFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    bytes: []const u8,
    permissions: std.Io.File.Permissions,
) !void {
    temp_serial += 1;
    const temporary = try std.fmt.allocPrint(allocator, "{s}.davinci-tmp-{d}-{d}", .{ path, std.c.getpid(), temp_serial });
    defer allocator.free(temporary);
    var renamed = false;
    defer if (!renamed) std.Io.Dir.deleteFileAbsolute(io, temporary) catch {};
    const file = try std.Io.Dir.createFileAbsolute(io, temporary, .{
        .truncate = true,
        .permissions = permissions,
    });
    var closed = false;
    defer if (!closed) file.close(io);
    // The umask can take bits off the mode a file is created with.
    try file.setPermissions(io, permissions);
    var buffer: [4096]u8 = undefined;
    var writer = file.writerStreaming(io, &buffer);
    try writer.interface.writeAll(bytes);
    try writer.interface.flush();
    file.close(io);
    closed = true;
    try std.Io.Dir.renameAbsolute(temporary, path, io);
    renamed = true;
}

/// As many links as macOS itself follows in one path (MAXSYMLINKS).
const max_links = 32;
const private_file: std.Io.File.Permissions = .fromMode(0o600);

/// The file `path` leads to. Renaming over a symlink replaces the link itself,
/// so a config linked from a dotfiles folder has to be written at its target.
/// The target may not exist yet. Caller owns the result.
fn followLinks(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    var current = try allocator.dupe(u8, path);
    errdefer allocator.free(current);
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    for (0..max_links + 1) |_| {
        const length = std.Io.Dir.readLinkAbsolute(io, current, &buffer) catch |failure| switch (failure) {
            error.NotLink, error.FileNotFound => return current,
            else => return failure,
        };
        const link = buffer[0..length];
        // Joined, not resolved: only the filesystem knows where `..` leads
        // when the folder is a link too.
        const next = if (std.fs.path.isAbsolute(link))
            try allocator.dupe(u8, link)
        else
            try std.fs.path.join(allocator, &.{ std.fs.path.dirname(current) orelse "/", link });
        allocator.free(current);
        current = next;
    }
    return error.SymLinkLoop;
}

/// Leaves a `<path>.bak` copy the first time the file changes. An existing
/// backup is the person's original and is never overwritten.
fn backupOnce(allocator: std.mem.Allocator, options: Options, path: []const u8, original: []const u8) !void {
    const backup = try std.fmt.allocPrint(allocator, "{s}.bak", .{path});
    defer allocator.free(backup);
    if (try readFile(allocator, options.io, backup)) |existing| {
        allocator.free(existing);
        return;
    }
    try writeFile(allocator, options.io, backup, original, private_file);
}

fn copySkill(allocator: std.mem.Allocator, options: Options, dest_dir: []const u8, text: []const u8) bool {
    const dest = std.fs.path.join(allocator, &.{ dest_dir, "SKILL.md" }) catch return false;
    defer allocator.free(dest);
    const existing = readFile(allocator, options.io, dest) catch null;
    defer if (existing) |bytes| allocator.free(bytes);
    if (existing) |bytes| {
        if (std.mem.eql(u8, bytes, text)) {
            options.out.print("unchanged {s}\n", .{dest}) catch {};
            return true;
        }
    }
    if (!options.apply) {
        options.out.print("write {s}\n", .{dest}) catch {};
        return true;
    }
    if (existing) |bytes| backupOnce(allocator, options, dest, bytes) catch return false;
    // daVinci owns the whole skill file, so a link here is replaced. Following
    // it could overwrite the source in someone's checkout of this repository.
    ensureParent(options.io, dest) catch return false;
    writeFile(allocator, options.io, dest, text, private_file) catch return false;
    options.out.print("wrote {s}\n", .{dest}) catch {};
    return true;
}

/// Compares a computed config with the file. A match writes nothing, a dry run
/// prints the path and `--apply` backs up once and replaces the file atomically.
fn commitConfig(
    allocator: std.mem.Allocator,
    options: Options,
    path: []const u8,
    existing: ?[]const u8,
    next: []const u8,
) u8 {
    if (existing) |bytes| {
        if (std.mem.eql(u8, bytes, next)) {
            options.out.print("unchanged {s}\n", .{path}) catch {};
            return exit_ok;
        }
    }
    if (!options.apply) {
        options.out.print("write {s}\n", .{path}) catch {};
        return exit_ok;
    }
    if (existing) |bytes| {
        backupOnce(allocator, options, path, bytes) catch {
            options.err.print("davinci: could not write the backup of {s}\n", .{path}) catch {};
            return exit_error;
        };
    }
    const target = followLinks(allocator, options.io, path) catch {
        options.err.print("davinci: could not follow the link {s}\n", .{path}) catch {};
        return exit_error;
    };
    defer allocator.free(target);
    writeConfig(allocator, options.io, path, target, next) catch {
        options.err.print("davinci: could not write {s}\n", .{target}) catch {};
        return exit_error;
    };
    options.out.print("wrote {s}\n", .{path}) catch {};
    return exit_ok;
}

/// Writes the config at `path` to `target`, the file it leads to. Only the
/// folder of `path` is created: a link into a missing dotfiles folder fails,
/// because creating that folder would get in the way of cloning it.
fn writeConfig(allocator: std.mem.Allocator, io: std.Io, path: []const u8, target: []const u8, bytes: []const u8) !void {
    try ensureParent(io, path);
    const permissions = if (std.Io.Dir.cwd().statFile(io, target, .{})) |stat|
        stat.permissions
    else |failure| switch (failure) {
        error.FileNotFound => private_file,
        else => return failure,
    };
    try writeFile(allocator, io, target, bytes, permissions);
}

fn jsonString(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    return std.json.Stringify.valueAlloc(allocator, text, .{});
}

fn joinHome(allocator: std.mem.Allocator, home: []const u8, parts: []const []const u8) ![]u8 {
    var out = try allocator.dupe(u8, home);
    errdefer allocator.free(out);
    for (parts) |part| {
        const next = try std.fs.path.join(allocator, &.{ out, part });
        allocator.free(out);
        out = next;
    }
    return out;
}

fn setupClaude(allocator: std.mem.Allocator, options: Options, home: []const u8, executable: []const u8) u8 {
    const config_path = joinHome(allocator, home, &.{".claude.json"}) catch return exit_error;
    defer allocator.free(config_path);
    const existing_owned = readFile(allocator, options.io, config_path) catch {
        options.err.writeAll("davinci: could not read ~/.claude.json\n") catch {};
        return exit_error;
    };
    defer if (existing_owned) |bytes| allocator.free(bytes);
    const existing: []const u8 = existing_owned orelse "";
    const quoted = jsonString(allocator, executable) catch return exit_error;
    defer allocator.free(quoted);
    const entry = std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"stdio\",\"command\":{s},\"args\":[\"mcp\"]}}",
        .{quoted},
    ) catch return exit_error;
    defer allocator.free(entry);
    const patched = patchJSONObject(allocator, existing, "mcpServers", "davinci", entry) catch {
        options.err.writeAll("davinci: ~/.claude.json is not a JSON object\n") catch {};
        return exit_error;
    };
    defer allocator.free(patched);
    return commitConfig(allocator, options, config_path, existing_owned, patched);
}

fn setupOpencode(allocator: std.mem.Allocator, options: Options, home: []const u8, executable: []const u8) u8 {
    const config_path = joinHome(allocator, home, &.{ ".config", "opencode", "opencode.json" }) catch return exit_error;
    defer allocator.free(config_path);
    const existing_owned = readFile(allocator, options.io, config_path) catch {
        options.err.writeAll("davinci: could not read the opencode config\n") catch {};
        return exit_error;
    };
    defer if (existing_owned) |bytes| allocator.free(bytes);
    const existing: []const u8 = existing_owned orelse "";
    const quoted = jsonString(allocator, executable) catch return exit_error;
    defer allocator.free(quoted);
    const entry = std.fmt.allocPrint(
        allocator,
        "{{\"type\":\"local\",\"command\":[{s},\"mcp\"],\"enabled\":true}}",
        .{quoted},
    ) catch return exit_error;
    defer allocator.free(entry);
    const patched = patchJSONObject(allocator, existing, "mcp", "davinci", entry) catch {
        options.err.writeAll("davinci: opencode config is not a JSON object\n") catch {};
        return exit_error;
    };
    defer allocator.free(patched);
    return commitConfig(allocator, options, config_path, existing_owned, patched);
}

const codex_header = "[mcp_servers.davinci]";
const codex_env_vars = [_][]const u8{ "DAVINCI_PANE", "DAVINCI_SOCKET", "TERM_PROGRAM" };

fn tomlString(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '"');
    for (text) |byte| {
        switch (byte) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '"' => try out.appendSlice(allocator, "\\\""),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => try out.append(allocator, byte),
        }
    }
    try out.append(allocator, '"');
    return out.toOwnedSlice(allocator);
}

fn codexBlock(allocator: std.mem.Allocator, executable: []const u8) ![]u8 {
    const quoted = try tomlString(allocator, executable);
    defer allocator.free(quoted);
    var block: std.ArrayList(u8) = .empty;
    errdefer block.deinit(allocator);
    try block.appendSlice(allocator, codex_header ++ "\n");
    try block.appendSlice(allocator, "command = ");
    try block.appendSlice(allocator, quoted);
    try block.appendSlice(allocator, "\nargs = [\"mcp\"]\n");
    try block.appendSlice(allocator, "env_vars = [");
    for (codex_env_vars, 0..) |name, index| {
        if (index != 0) try block.appendSlice(allocator, ", ");
        try block.append(allocator, '"');
        try block.appendSlice(allocator, name);
        try block.append(allocator, '"');
    }
    try block.appendSlice(allocator, "]\n");
    return block.toOwnedSlice(allocator);
}

const TomlLine = struct {
    start: usize,
    content_end: usize,
    end: usize,
    trimmed: []const u8,
    header: ?[]const u8,
};

fn tomlLines(allocator: std.mem.Allocator, text: []const u8) ![]TomlLine {
    var lines: std.ArrayList(TomlLine) = .empty;
    errdefer lines.deinit(allocator);
    var start: usize = 0;
    while (start < text.len) {
        const newline = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const end = if (newline) |index| index + 1 else text.len;
        var content_end = if (newline) |index| index else text.len;
        if (content_end > start and text[content_end - 1] == '\r') content_end -= 1;
        const content = std.mem.trim(u8, text[start..content_end], " \t\r");
        var header: ?[]const u8 = null;
        const before_comment = if (std.mem.indexOfScalar(u8, content, '#')) |hash| content[0..hash] else content;
        const name = std.mem.trim(u8, before_comment, " \t\r");
        if (name.len >= 2 and name[0] == '[' and name[name.len - 1] == ']') header = name;
        try lines.append(allocator, .{
            .start = start,
            .content_end = content_end,
            .end = end,
            .trimmed = content,
            .header = header,
        });
        start = end;
    }
    return lines.toOwnedSlice(allocator);
}

/// Replaces only the `[mcp_servers.davinci]` section and appends it when it is
/// absent. Every other line of the file stays byte for byte.
fn patchCodexToml(allocator: std.mem.Allocator, text: []const u8, executable: []const u8) ![]u8 {
    const block = try codexBlock(allocator, executable);
    defer allocator.free(block);
    const lines = try tomlLines(allocator, text);
    defer allocator.free(lines);
    var found: ?usize = null;
    for (lines, 0..) |line, index| {
        if (line.header) |name| {
            if (std.mem.eql(u8, name, codex_header)) {
                found = index;
                break;
            }
        }
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    if (found) |start_line| {
        var end_line = lines.len;
        var next_line = start_line + 1;
        while (next_line < lines.len) : (next_line += 1) {
            if (lines[next_line].header != null) {
                end_line = next_line;
                break;
            }
        }
        // Keep blank lines that separated the old section from the next one.
        var keep_from = end_line;
        while (keep_from > start_line + 1 and lines[keep_from - 1].trimmed.len == 0) {
            keep_from -= 1;
        }
        const replace_start = lines[start_line].start;
        const replace_end = lines[keep_from - 1].end;
        try out.appendSlice(allocator, text[0..replace_start]);
        try out.appendSlice(allocator, block);
        try out.appendSlice(allocator, text[replace_end..]);
        return out.toOwnedSlice(allocator);
    }
    try out.appendSlice(allocator, text);
    if (out.items.len != 0) {
        if (out.items[out.items.len - 1] != '\n') try out.append(allocator, '\n');
        if (out.items.len == 1 or out.items[out.items.len - 2] != '\n') try out.append(allocator, '\n');
    }
    try out.appendSlice(allocator, block);
    return out.toOwnedSlice(allocator);
}

fn setupCodex(allocator: std.mem.Allocator, options: Options, home: []const u8, executable: []const u8) u8 {
    const config_path = joinHome(allocator, home, &.{ ".codex", "config.toml" }) catch return exit_error;
    defer allocator.free(config_path);
    const existing_owned = readFile(allocator, options.io, config_path) catch {
        options.err.writeAll("davinci: could not read ~/.codex/config.toml\n") catch {};
        return exit_error;
    };
    defer if (existing_owned) |bytes| allocator.free(bytes);
    const current: []const u8 = existing_owned orelse "";
    const patched = patchCodexToml(allocator, current, executable) catch return exit_error;
    defer allocator.free(patched);
    return commitConfig(allocator, options, config_path, existing_owned, patched);
}

// ---------------------------------------------------------------- JSON patch

const JsonSpan = struct { start: usize, end: usize };

const JsonScanner = struct {
    text: []const u8,
    pos: usize = 0,

    fn skipWhitespace(self: *JsonScanner) void {
        while (self.pos < self.text.len) {
            switch (self.text[self.pos]) {
                ' ', '\t', '\r', '\n' => self.pos += 1,
                else => break,
            }
        }
    }

    fn scanString(self: *JsonScanner) !void {
        if (self.pos >= self.text.len or self.text[self.pos] != '"') return error.InvalidJSON;
        self.pos += 1;
        while (self.pos < self.text.len) {
            const byte = self.text[self.pos];
            self.pos += 1;
            if (byte == '\\') {
                if (self.pos >= self.text.len) return error.InvalidJSON;
                self.pos += 1;
            } else if (byte == '"') {
                return;
            } else if (byte < 0x20) {
                return error.InvalidJSON;
            }
        }
        return error.InvalidJSON;
    }

    fn scanValue(self: *JsonScanner) !void {
        self.skipWhitespace();
        if (self.pos >= self.text.len) return error.InvalidJSON;
        switch (self.text[self.pos]) {
            '"' => try self.scanString(),
            '{' => {
                self.pos += 1;
                self.skipWhitespace();
                if (self.pos < self.text.len and self.text[self.pos] == '}') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    self.skipWhitespace();
                    try self.scanString();
                    self.skipWhitespace();
                    if (self.pos >= self.text.len or self.text[self.pos] != ':') return error.InvalidJSON;
                    self.pos += 1;
                    try self.scanValue();
                    self.skipWhitespace();
                    if (self.pos >= self.text.len) return error.InvalidJSON;
                    if (self.text[self.pos] == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.text[self.pos] == '}') {
                        self.pos += 1;
                        return;
                    }
                    return error.InvalidJSON;
                }
            },
            '[' => {
                self.pos += 1;
                self.skipWhitespace();
                if (self.pos < self.text.len and self.text[self.pos] == ']') {
                    self.pos += 1;
                    return;
                }
                while (true) {
                    try self.scanValue();
                    self.skipWhitespace();
                    if (self.pos >= self.text.len) return error.InvalidJSON;
                    if (self.text[self.pos] == ',') {
                        self.pos += 1;
                        continue;
                    }
                    if (self.text[self.pos] == ']') {
                        self.pos += 1;
                        return;
                    }
                    return error.InvalidJSON;
                }
            },
            else => {
                const start = self.pos;
                while (self.pos < self.text.len) {
                    switch (self.text[self.pos]) {
                        ' ', '\t', '\r', '\n', ',', '}', ']' => break,
                        else => self.pos += 1,
                    }
                }
                if (self.pos == start) return error.InvalidJSON;
            },
        }
    }
};

fn decodeJsonKey(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const parsed = try std.json.parseFromSlice(std.json.Value, allocator, raw, .{});
    defer parsed.deinit();
    if (parsed.value != .string) return error.InvalidJSON;
    return allocator.dupe(u8, parsed.value.string);
}

/// Finds the byte span of a top-level object's value.
fn findTopLevelValue(allocator: std.mem.Allocator, text: []const u8, key: []const u8) !?JsonSpan {
    var scanner: JsonScanner = .{ .text = text };
    scanner.skipWhitespace();
    if (scanner.pos >= text.len or text[scanner.pos] != '{') return error.InvalidJSON;
    scanner.pos += 1;
    while (true) {
        scanner.skipWhitespace();
        if (scanner.pos >= text.len) return error.InvalidJSON;
        if (text[scanner.pos] == '}') return null;
        const key_start = scanner.pos;
        try scanner.scanString();
        const raw_key = text[key_start..scanner.pos];
        const decoded = try decodeJsonKey(allocator, raw_key);
        defer allocator.free(decoded);
        scanner.skipWhitespace();
        if (scanner.pos >= text.len or text[scanner.pos] != ':') return error.InvalidJSON;
        scanner.pos += 1;
        scanner.skipWhitespace();
        const value_start = scanner.pos;
        try scanner.scanValue();
        const value_end = scanner.pos;
        if (std.mem.eql(u8, decoded, key)) return .{ .start = value_start, .end = value_end };
        scanner.skipWhitespace();
        if (scanner.pos >= text.len) return error.InvalidJSON;
        if (text[scanner.pos] == ',') {
            scanner.pos += 1;
            continue;
        }
        if (text[scanner.pos] == '}') return null;
        return error.InvalidJSON;
    }
}

const ObjectEntry = struct {
    span: JsonSpan,
    has_members: bool,
    open: usize,
    close: usize,
};

/// Finds one entry inside an object value and the object's braces.
fn findObjectEntry(allocator: std.mem.Allocator, text: []const u8, object: JsonSpan, key: []const u8) !ObjectEntry {
    var scanner: JsonScanner = .{ .text = text[object.start..object.end] };
    const base = object.start;
    scanner.pos = 0;
    scanner.skipWhitespace();
    if (scanner.pos >= scanner.text.len or scanner.text[scanner.pos] != '{') return error.InvalidJSON;
    const open = base + scanner.pos;
    scanner.pos += 1;
    var has_members = false;
    while (true) {
        scanner.skipWhitespace();
        if (scanner.pos >= scanner.text.len) return error.InvalidJSON;
        if (scanner.text[scanner.pos] == '}') {
            return .{ .span = .{ .start = 0, .end = 0 }, .has_members = has_members, .open = open, .close = base + scanner.pos };
        }
        has_members = true;
        const entry_start = scanner.pos;
        try scanner.scanString();
        const raw_key = scanner.text[entry_start..scanner.pos];
        const decoded = try decodeJsonKey(allocator, raw_key);
        defer allocator.free(decoded);
        scanner.skipWhitespace();
        if (scanner.pos >= scanner.text.len or scanner.text[scanner.pos] != ':') return error.InvalidJSON;
        scanner.pos += 1;
        try scanner.scanValue();
        const entry_end = scanner.pos;
        if (std.mem.eql(u8, decoded, key)) {
            return .{ .span = .{ .start = base + entry_start, .end = base + entry_end }, .has_members = true, .open = open, .close = 0 };
        }
        scanner.skipWhitespace();
        if (scanner.pos >= scanner.text.len) return error.InvalidJSON;
        if (scanner.text[scanner.pos] == ',') {
            scanner.pos += 1;
            continue;
        }
        if (scanner.text[scanner.pos] == '}') {
            return .{ .span = .{ .start = 0, .end = 0 }, .has_members = true, .open = open, .close = base + scanner.pos };
        }
        return error.InvalidJSON;
    }
}

/// Replaces only `<container>.<entry>` in a top-level JSON object and inserts
/// it when absent. Every other byte of the file is kept.
fn patchJSONObject(
    allocator: std.mem.Allocator,
    text: []const u8,
    container_key: []const u8,
    entry_key: []const u8,
    entry_json: []const u8,
) ![]u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    if (trimmed.len == 0) {
        return std.fmt.allocPrint(
            allocator,
            "{{\n  \"{s}\": {{\n    \"{s}\": {s}\n  }}\n}}\n",
            .{ container_key, entry_key, entry_json },
        );
    }
    // Validate the whole document before any span logic runs.
    {
        const parsed = std.json.parseFromSlice(std.json.Value, allocator, text, .{}) catch return error.InvalidJSON;
        defer parsed.deinit();
        if (parsed.value != .object) return error.InvalidJSON;
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    const container = try findTopLevelValue(allocator, text, container_key);
    if (container) |object_span| {
        const found = try findObjectEntry(allocator, text, object_span, entry_key);
        if (found.span.end != 0) {
            try out.appendSlice(allocator, text[0..found.span.start]);
            try out.append(allocator, '"');
            try out.appendSlice(allocator, entry_key);
            try out.appendSlice(allocator, "\": ");
            try out.appendSlice(allocator, entry_json);
            try out.appendSlice(allocator, text[found.span.end..]);
            return out.toOwnedSlice(allocator);
        }
        if (!found.has_members) {
            try out.appendSlice(allocator, text[0 .. found.open + 1]);
            try out.append(allocator, '"');
            try out.appendSlice(allocator, entry_key);
            try out.appendSlice(allocator, "\": ");
            try out.appendSlice(allocator, entry_json);
            try out.appendSlice(allocator, text[found.open + 1 ..]);
            return out.toOwnedSlice(allocator);
        }
        try out.appendSlice(allocator, text[0..found.close]);
        try out.appendSlice(allocator, ", \"");
        try out.appendSlice(allocator, entry_key);
        try out.appendSlice(allocator, "\": ");
        try out.appendSlice(allocator, entry_json);
        try out.appendSlice(allocator, text[found.close..]);
        return out.toOwnedSlice(allocator);
    }

    // No container: insert it into the top-level object.
    var scanner: JsonScanner = .{ .text = text };
    scanner.skipWhitespace();
    const open = scanner.pos;
    scanner.pos += 1;
    while (true) {
        scanner.skipWhitespace();
        if (scanner.pos >= text.len) return error.InvalidJSON;
        if (text[scanner.pos] == '}') {
            const close = scanner.pos;
            var has_members = false;
            var probe = open + 1;
            while (probe < close) : (probe += 1) {
                switch (text[probe]) {
                    ' ', '\t', '\r', '\n' => continue,
                    else => {
                        has_members = true;
                        break;
                    },
                }
            }
            try out.appendSlice(allocator, text[0..close]);
            if (has_members) {
                try out.appendSlice(allocator, ", \"");
            } else {
                try out.appendSlice(allocator, "\"");
            }
            try out.appendSlice(allocator, container_key);
            try out.appendSlice(allocator, "\": {\"");
            try out.appendSlice(allocator, entry_key);
            try out.appendSlice(allocator, "\": ");
            try out.appendSlice(allocator, entry_json);
            try out.append(allocator, '}');
            try out.appendSlice(allocator, text[close..]);
            return out.toOwnedSlice(allocator);
        }
        try scanner.scanString();
        scanner.skipWhitespace();
        if (scanner.pos >= text.len or text[scanner.pos] != ':') return error.InvalidJSON;
        scanner.pos += 1;
        try scanner.scanValue();
        scanner.skipWhitespace();
        if (scanner.pos >= text.len) return error.InvalidJSON;
        if (text[scanner.pos] == ',') {
            scanner.pos += 1;
            continue;
        }
        if (text[scanner.pos] == '}') {
            const close = scanner.pos;
            try out.appendSlice(allocator, text[0..close]);
            try out.appendSlice(allocator, ", \"");
            try out.appendSlice(allocator, container_key);
            try out.appendSlice(allocator, "\": {\"");
            try out.appendSlice(allocator, entry_key);
            try out.appendSlice(allocator, "\": ");
            try out.appendSlice(allocator, entry_json);
            try out.append(allocator, '}');
            try out.appendSlice(allocator, text[close..]);
            return out.toOwnedSlice(allocator);
        }
        return error.InvalidJSON;
    }
}

const testing = std.testing;

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

const TestEnv = struct {
    home: []u8,
    skill: []u8,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,

    fn init(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) !TestEnv {
        const home = try tmpDirPath(allocator, tmp);
        return .{
            .home = home,
            .skill = try std.fs.path.join(allocator, &.{ home, "source-skill.md" }),
            .out = .init(allocator),
            .err = .init(allocator),
        };
    }

    fn deinit(self: *TestEnv, allocator: std.mem.Allocator) void {
        allocator.free(self.home);
        allocator.free(self.skill);
        self.out.deinit();
        self.err.deinit();
    }

    fn options(self: *TestEnv, executable: []const u8) Options {
        return .{
            .io = testing.io,
            .out = &self.out.writer,
            .err = &self.err.writer,
            .home = self.home,
            .executable = executable,
            .skill_path = self.skill,
            .probe_commands = false,
        };
    }
};

fn writeTestSkill(env: *TestEnv) !void {
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = env.skill,
        .data = "---\nname: davinci\ndescription: test skill\n---\n",
    });
}

fn readOptional(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, allocator, .limited(1024 * 1024)) catch |failure| switch (failure) {
        error.FileNotFound, error.NotDir => null,
        else => return failure,
    };
}

test "setup first install writes every config, skill and codex env_vars in a temp home" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);

    const base = env.options("/Applications/daVinci.app/Contents/Resources/bin/davinci");
    var apply = base;
    apply.apply = true;
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "codex", "--apply" }, apply));
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "opencode", "--apply" }, apply));

    const claude_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude.json" });
    defer testing.allocator.free(claude_path);
    const claude = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude);
    try testing.expect(std.mem.indexOf(u8, claude, "\"davinci\"") != null);
    try testing.expect(std.mem.indexOf(u8, claude, "/Applications/daVinci.app/Contents/Resources/bin/davinci") != null);
    try testing.expect(std.mem.indexOf(u8, claude, "\"args\":[\"mcp\"]") != null);

    const codex_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".codex", "config.toml" });
    defer testing.allocator.free(codex_path);
    const codex = (try readOptional(testing.allocator, codex_path)).?;
    defer testing.allocator.free(codex);
    try testing.expect(std.mem.indexOf(u8, codex, "[mcp_servers.davinci]") != null);
    try testing.expect(std.mem.indexOf(u8, codex, "command = \"/Applications/daVinci.app/Contents/Resources/bin/davinci\"") != null);
    try testing.expect(std.mem.indexOf(u8, codex, "args = [\"mcp\"]") != null);
    try testing.expect(std.mem.indexOf(u8, codex, "env_vars = [\"DAVINCI_PANE\", \"DAVINCI_SOCKET\", \"TERM_PROGRAM\"]") != null);

    const opencode_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".config", "opencode", "opencode.json" });
    defer testing.allocator.free(opencode_path);
    const opencode = (try readOptional(testing.allocator, opencode_path)).?;
    defer testing.allocator.free(opencode);
    try testing.expect(std.mem.indexOf(u8, opencode, "\"davinci\"") != null);
    try testing.expect(std.mem.indexOf(u8, opencode, "/Applications/daVinci.app/Contents/Resources/bin/davinci") != null);

    for ([_][]const u8{
        ".claude/skills/davinci/SKILL.md",
        ".agents/skills/davinci/SKILL.md",
        ".config/opencode/skills/davinci/SKILL.md",
    }) |relative| {
        const path = try std.fs.path.join(testing.allocator, &.{ env.home, relative });
        defer testing.allocator.free(path);
        const text = (try readOptional(testing.allocator, path)).?;
        defer testing.allocator.free(text);
        try testing.expectEqualStrings("---\nname: davinci\ndescription: test skill\n---\n", text);
    }
    // No backup for a file that did not exist before.
    const backup = try std.fmt.allocPrint(testing.allocator, "{s}.bak", .{codex_path});
    defer testing.allocator.free(backup);
    try testing.expect((try readOptional(testing.allocator, backup)) == null);
}

test "setup re-run makes no change and keeps the first backup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const apply = env.options("/opt/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "codex", "--apply" }, apply));

    const codex_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".codex", "config.toml" });
    defer testing.allocator.free(codex_path);
    const first = (try readOptional(testing.allocator, codex_path)).?;
    defer testing.allocator.free(first);
    env.out.deinit();
    env.out = .init(testing.allocator);

    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "codex", "--apply" }, apply));
    const second = (try readOptional(testing.allocator, codex_path)).?;
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(first, second);
    try testing.expect(std.mem.indexOf(u8, env.out.written(), "unchanged") != null);
    const backup = try std.fmt.allocPrint(testing.allocator, "{s}.bak", .{codex_path});
    defer testing.allocator.free(backup);
    try testing.expect((try readOptional(testing.allocator, backup)) == null);

    // Claude and opencode are idempotent too.
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const claude_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude.json" });
    defer testing.allocator.free(claude_path);
    const claude_first = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude_first);
    env.out.deinit();
    env.out = .init(testing.allocator);
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const claude_second = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude_second);
    try testing.expectEqualStrings(claude_first, claude_second);
    try testing.expect(std.mem.indexOf(u8, env.out.written(), "unchanged") != null);
}

test "setup re-points a moved CLI and keeps the first backup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const codex_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".codex", "config.toml" });
    defer testing.allocator.free(codex_path);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(codex_path).?);
    const original = "# my settings\nmodel = \"x\"\n\n[mcp_servers.davinci]\ncommand = \"/old/app/Contents/Resources/bin/davinci\"\nargs = [\"mcp\"]\n\n[mcp_servers.other]\ncommand = \"other\"\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = codex_path, .data = original });

    const moved = env.options("/new/app/Contents/Resources/bin/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "codex", "--apply" }, moved));
    const updated = (try readOptional(testing.allocator, codex_path)).?;
    defer testing.allocator.free(updated);
    try testing.expect(std.mem.indexOf(u8, updated, "/new/app/Contents/Resources/bin/davinci") != null);
    try testing.expect(std.mem.indexOf(u8, updated, "/old/app") == null);
    try testing.expect(std.mem.indexOf(u8, updated, "env_vars = [\"DAVINCI_PANE\", \"DAVINCI_SOCKET\", \"TERM_PROGRAM\"]") != null);
    // Everything outside the davinci section is byte for byte.
    try testing.expect(std.mem.startsWith(u8, updated, "# my settings\nmodel = \"x\"\n\n"));
    try testing.expect(std.mem.endsWith(u8, updated, "\n\n[mcp_servers.other]\ncommand = \"other\"\n"));

    const backup = try std.fmt.allocPrint(testing.allocator, "{s}.bak", .{codex_path});
    defer testing.allocator.free(backup);
    const saved = (try readOptional(testing.allocator, backup)).?;
    defer testing.allocator.free(saved);
    try testing.expectEqualStrings(original, saved);

    // Move again: the backup is still the person's first original.
    const moved_again = env.options("/third/app/Contents/Resources/bin/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "codex", "--apply" }, moved_again));
    const saved_again = (try readOptional(testing.allocator, backup)).?;
    defer testing.allocator.free(saved_again);
    try testing.expectEqualStrings(original, saved_again);

    // Claude and opencode re-point the same way.
    const claude_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude.json" });
    defer testing.allocator.free(claude_path);
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, moved));
    const claude_first = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude_first);
    try testing.expect(std.mem.indexOf(u8, claude_first, "/new/app/Contents/Resources/bin/davinci") != null);
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, moved_again));
    const claude_after = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude_after);
    try testing.expect(std.mem.indexOf(u8, claude_after, "/third/app/Contents/Resources/bin/davinci") != null);
    try testing.expect(std.mem.indexOf(u8, claude_after, "/new/app") == null);
}

test "setup keeps foreign entries byte for byte in claude and opencode configs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);

    const claude_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude.json" });
    defer testing.allocator.free(claude_path);
    const claude_original =
        "{\n" ++
        "  \"theme\": \"dark\",\n" ++
        "  \"mcpServers\": {\n" ++
        "    \"other\": { \"command\": \"/usr/bin/other\", \"args\": [\"x\", \"y\"] },\n" ++
        "    \"davinci\": {\"type\":\"stdio\",\"command\":\"/old/davinci\",\"args\":[\"mcp\"]},\n" ++
        "    \"second\": {\"type\":\"stdio\",\"command\":\"/usr/bin/second\"}\n" ++
        "  },\n" ++
        "  \"big\": 1.50e3\n" ++
        "}\n";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = claude_path, .data = claude_original });

    const apply = env.options("/opt/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const claude_after = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(claude_after);
    const expected_claude =
        "{\n" ++
        "  \"theme\": \"dark\",\n" ++
        "  \"mcpServers\": {\n" ++
        "    \"other\": { \"command\": \"/usr/bin/other\", \"args\": [\"x\", \"y\"] },\n" ++
        "    \"davinci\": {\"type\":\"stdio\",\"command\":\"/opt/davinci\",\"args\":[\"mcp\"]},\n" ++
        "    \"second\": {\"type\":\"stdio\",\"command\":\"/usr/bin/second\"}\n" ++
        "  },\n" ++
        "  \"big\": 1.50e3\n" ++
        "}\n";
    try testing.expectEqualStrings(expected_claude, claude_after);

    // A config with no davinci entry keeps existing servers and inserts one.
    const claude_no_entry = "{\"theme\":\"light\",\"mcpServers\":{\"other\":{\"command\":\"/x\"}}}";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = claude_path, .data = claude_no_entry });
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const inserted = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(inserted);
    try testing.expect(std.mem.startsWith(u8, inserted, "{\"theme\":\"light\",\"mcpServers\":{\"other\":{\"command\":\"/x\"}, \"davinci\": "));
    try testing.expect(std.mem.endsWith(u8, inserted, "}}"));

    // A config without the container keeps all top-level keys.
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = claude_path, .data = "{\"theme\":\"light\"}" });
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const no_container = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(no_container);
    try testing.expect(std.mem.startsWith(u8, no_container, "{\"theme\":\"light\", \"mcpServers\": {\"davinci\": "));

    const opencode_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".config", "opencode", "opencode.json" });
    defer testing.allocator.free(opencode_path);
    try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(opencode_path).?);
    const opencode_valid =
        "{\"mcp\":{\"other\":{\"type\":\"local\",\"command\":[\"x\"]}},\"keybindings\":{\"a\":\"b\"}}";
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = opencode_path, .data = opencode_valid });
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "opencode", "--apply" }, apply));
    const opencode_after = (try readOptional(testing.allocator, opencode_path)).?;
    defer testing.allocator.free(opencode_after);
    try testing.expect(std.mem.startsWith(u8, opencode_after, "{\"mcp\":{\"other\":{\"type\":\"local\",\"command\":[\"x\"]}, \"davinci\": "));
    try testing.expect(std.mem.endsWith(u8, opencode_after, "},\"keybindings\":{\"a\":\"b\"}}"));
}

test "setup adds the container to a JSON config that has none" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const apply = env.options("/opt/davinci");
    const claude = "\"mcpServers\": {\"davinci\": {\"type\":\"stdio\",\"command\":\"/opt/davinci\",\"args\":[\"mcp\"]}}";
    const opencode = "\"mcp\": {\"davinci\": {\"type\":\"local\",\"command\":[\"/opt/davinci\",\"mcp\"],\"enabled\":true}}";
    const cases = [_]struct { harness: []const u8, file: []const u8, before: []const u8, after: []const u8 }{
        .{ .harness = "claude", .file = ".claude.json", .before = "{}", .after = "{" ++ claude ++ "}" },
        .{ .harness = "claude", .file = ".claude.json", .before = "{\"a\":{\"b\":[{}]}}\n", .after = "{\"a\":{\"b\":[{}]}, " ++ claude ++ "}\n" },
        .{ .harness = "opencode", .file = ".config/opencode/opencode.json", .before = "{ }", .after = "{ " ++ opencode ++ "}" },
        .{ .harness = "opencode", .file = ".config/opencode/opencode.json", .before = "{\"theme\":\"x\"}", .after = "{\"theme\":\"x\", " ++ opencode ++ "}" },
    };
    for (cases) |case| {
        const path = try std.fs.path.join(testing.allocator, &.{ env.home, case.file });
        defer testing.allocator.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, std.fs.path.dirname(path).?);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = case.before });
        // The second run reads what the first one wrote, so it fails on a file
        // that is no longer JSON.
        for (0..2) |_| {
            try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ case.harness, "--apply" }, apply));
            const written = (try readOptional(testing.allocator, path)).?;
            defer testing.allocator.free(written);
            try testing.expectEqualStrings(case.after, written);
        }
    }
}

test "setup dry run changes nothing and leaves the skill alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const options = env.options("/opt/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{"codex"}, options));
    const codex_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".codex", "config.toml" });
    defer testing.allocator.free(codex_path);
    try testing.expect((try readOptional(testing.allocator, codex_path)) == null);
    try testing.expect(std.mem.indexOf(u8, env.out.written(), "write ") != null);
}

test "setup replaces a changed skill and keeps the old one in a backup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const apply = env.options("/opt/davinci");
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const skill_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude", "skills", "davinci", "SKILL.md" });
    defer testing.allocator.free(skill_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = env.skill, .data = "---\nname: davinci\ndescription: new\n---\n" });
    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const updated = (try readOptional(testing.allocator, skill_path)).?;
    defer testing.allocator.free(updated);
    try testing.expect(std.mem.indexOf(u8, updated, "description: new") != null);
    const backup_path = try std.fmt.allocPrint(testing.allocator, "{s}.bak", .{skill_path});
    defer testing.allocator.free(backup_path);
    const backup = (try readOptional(testing.allocator, backup_path)).?;
    defer testing.allocator.free(backup);
    try testing.expect(std.mem.indexOf(u8, backup, "description: test skill") != null);
}

fn expectFile(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const bytes = try dir.readFileAlloc(testing.io, path, testing.allocator, .limited(64 * 1024));
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings(expected, bytes);
}

fn expectLink(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try dir.readLink(testing.io, path, &buffer);
    try testing.expectEqualStrings(expected, buffer[0..length]);
}

test "setup writes through a linked config and keeps the link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    var apply = env.options("/opt/davinci");
    apply.apply = true;

    const io = testing.io;
    const claude_original = "{\"theme\":\"dark\"}";
    const codex_original = "model = \"x\"\n";
    try tmp.dir.createDirPath(io, "dotfiles/shared");
    try tmp.dir.createDirPath(io, "dotfiles/codex");
    try tmp.dir.createDirPath(io, ".config/opencode");
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/shared/claude.json", .data = claude_original });
    try tmp.dir.writeFile(io, .{ .sub_path = "dotfiles/shared/codex.toml", .data = codex_original });
    try tmp.dir.setFilePermissions(io, "dotfiles/shared/codex.toml", .fromMode(0o664), .{});
    // A link to a link.
    try tmp.dir.symLink(io, "shared/claude.json", "dotfiles/claude.json", .{});
    try tmp.dir.symLink(io, "dotfiles/claude.json", ".claude.json", .{});
    // `..` in a linked folder starts from where the folder really is.
    try tmp.dir.symLink(io, "dotfiles/codex", ".codex", .{});
    try tmp.dir.symLink(io, "../shared/codex.toml", "dotfiles/codex/config.toml", .{});
    // An absolute link to a file that doesn't exist yet.
    const opencode_target = try joinHome(testing.allocator, env.home, &.{ "dotfiles", "opencode.json" });
    defer testing.allocator.free(opencode_target);
    try tmp.dir.symLink(io, opencode_target, ".config/opencode/opencode.json", .{});

    for ([_][]const u8{ "claude", "codex", "opencode" }) |harness| {
        try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ harness, "--apply" }, apply));
    }

    try expectLink(tmp.dir, ".claude.json", "dotfiles/claude.json");
    try expectLink(tmp.dir, "dotfiles/claude.json", "shared/claude.json");
    try expectLink(tmp.dir, ".codex/config.toml", "../shared/codex.toml");
    try expectLink(tmp.dir, ".config/opencode/opencode.json", opencode_target);
    for ([_][]const u8{ "dotfiles/shared/claude.json", "dotfiles/shared/codex.toml", "dotfiles/opencode.json" }) |path| {
        const bytes = try tmp.dir.readFileAlloc(io, path, testing.allocator, .limited(64 * 1024));
        defer testing.allocator.free(bytes);
        try testing.expect(std.mem.indexOf(u8, bytes, "/opt/davinci") != null);
    }
    const stat = try tmp.dir.statFile(io, "dotfiles/shared/codex.toml", .{});
    try testing.expectEqual(@as(std.posix.mode_t, 0o664), stat.permissions.toMode() & 0o777);
    // The backup sits beside the link and holds the original.
    try expectFile(tmp.dir, ".claude.json.bak", claude_original);
    try expectFile(tmp.dir, ".codex/config.toml.bak", codex_original);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "dotfiles/shared/claude.json.bak", .{}));
}

test "setup leaves a link it can't write through alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    var apply = env.options("/opt/davinci");
    apply.apply = true;
    const io = testing.io;

    // Into a dotfiles folder that isn't there yet: it must not be created.
    try tmp.dir.symLink(io, "dotfiles/claude.json", ".claude.json", .{});
    try testing.expectEqual(exit_error, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    try expectLink(tmp.dir, ".claude.json", "dotfiles/claude.json");
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "dotfiles", .{}));
    try testing.expect(std.mem.indexOf(u8, env.err.written(), "dotfiles/claude.json") != null);

    // Into a folder that can't be written, as Nix does with its store.
    try tmp.dir.createDirPath(io, "store");
    try tmp.dir.createDirPath(io, ".codex");
    try tmp.dir.writeFile(io, .{ .sub_path = "store/config.toml", .data = "model = \"x\"\n" });
    try tmp.dir.symLink(io, "../store/config.toml", ".codex/config.toml", .{});
    try tmp.dir.setFilePermissions(io, "store", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(io, "store", .fromMode(0o700), .{}) catch {};
    try testing.expectEqual(exit_error, runWith(testing.allocator, &.{ "codex", "--apply" }, apply));
    try expectLink(tmp.dir, ".codex/config.toml", "../store/config.toml");
    try expectFile(tmp.dir, "store/config.toml", "model = \"x\"\n");
}

test "setup replaces a linked skill file and leaves its source alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    var apply = env.options("/opt/davinci");
    apply.apply = true;
    const io = testing.io;
    try tmp.dir.createDirPath(io, ".claude/skills/davinci");
    try tmp.dir.writeFile(io, .{ .sub_path = "checkout.md", .data = "mine\n" });
    try tmp.dir.symLink(io, "../../../checkout.md", ".claude/skills/davinci/SKILL.md", .{});

    try testing.expectEqual(exit_ok, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    try expectFile(tmp.dir, "checkout.md", "mine\n");
    try expectFile(tmp.dir, ".claude/skills/davinci/SKILL.md", "---\nname: davinci\ndescription: test skill\n---\n");
}

test "followLinks follows as many links as macOS and stops at a loop" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(home);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "0", .data = "" });
    for (1..max_links + 1) |index| {
        var names: [2][8]u8 = undefined;
        const target = try std.fmt.bufPrint(&names[0], "{d}", .{index - 1});
        const link = try std.fmt.bufPrint(&names[1], "{d}", .{index});
        try tmp.dir.symLink(testing.io, target, link, .{});
    }
    const last = try std.fmt.allocPrint(testing.allocator, "{s}/{d}", .{ home, max_links });
    defer testing.allocator.free(last);
    const end = try joinHome(testing.allocator, home, &.{"0"});
    defer testing.allocator.free(end);
    const found = try followLinks(testing.allocator, testing.io, last);
    defer testing.allocator.free(found);
    try testing.expectEqualStrings(end, found);
    // The system opens the same chain, so the limit isn't stricter than it.
    try std.Io.Dir.accessAbsolute(testing.io, last, .{});

    try tmp.dir.symLink(testing.io, "b", "a", .{});
    try tmp.dir.symLink(testing.io, "a", "b", .{});
    const loop = try joinHome(testing.allocator, home, &.{"a"});
    defer testing.allocator.free(loop);
    try testing.expectError(error.SymLinkLoop, followLinks(testing.allocator, testing.io, loop));
}

fn followAndFree(allocator: std.mem.Allocator, path: []const u8) !void {
    allocator.free(try followLinks(allocator, testing.io, path));
}

test "followLinks frees everything when an allocation fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(home);
    try tmp.dir.symLink(testing.io, "b", "a", .{});
    try tmp.dir.symLink(testing.io, "c", "b", .{});
    const path = try joinHome(testing.allocator, home, &.{"a"});
    defer testing.allocator.free(path);
    try testing.checkAllAllocationFailures(testing.allocator, followAndFree, .{path});
}

test "setup rejects a config that is not a JSON object and touches nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try TestEnv.init(testing.allocator, &tmp);
    defer env.deinit(testing.allocator);
    try writeTestSkill(&env);
    const claude_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude.json" });
    defer testing.allocator.free(claude_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = claude_path, .data = "not json" });
    const apply = env.options("/opt/davinci");
    try testing.expectEqual(exit_error, runWith(testing.allocator, &.{ "claude", "--apply" }, apply));
    const after = (try readOptional(testing.allocator, claude_path)).?;
    defer testing.allocator.free(after);
    try testing.expectEqualStrings("not json", after);
    const skill_path = try std.fs.path.join(testing.allocator, &.{ env.home, ".claude", "skills", "davinci", "SKILL.md" });
    defer testing.allocator.free(skill_path);
    try testing.expect((try readOptional(testing.allocator, skill_path)) == null);
}

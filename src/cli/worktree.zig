//! Git worktrees for agents (P19.6).
//!
//! A worktree is created beside the repository, opened in a pane and never
//! removed while dirty without `--force`. Branches are never deleted.

const std = @import("std");
const agents = @import("agents.zig");

pub const WorktreeOptions = struct {
    branch: []const u8,
    base: ?[]const u8 = null,
    path: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    of: ?[]const u8 = null,
    open: ?[]const u8 = null,
    agent: ?[]const u8 = null,
    task: ?[]const u8 = null,
};

pub const WorktreeResult = struct {
    path: []u8,
    branch: []u8,

    pub fn deinit(self: *WorktreeResult, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        allocator.free(self.branch);
    }
};

pub const Worktree = struct {
    path: []u8,
    branch: ?[]u8 = null,
    head: ?[]u8 = null,

    pub fn deinit(self: *Worktree, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.branch) |branch| allocator.free(branch);
        if (self.head) |head| allocator.free(head);
    }
};

pub fn freeWorktrees(allocator: std.mem.Allocator, worktrees: []Worktree) void {
    for (worktrees) |*worktree| worktree.deinit(allocator);
    allocator.free(worktrees);
}

const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    success: bool,
};

fn runProcess(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !RunResult {
    const result = std.process.run(allocator, io, .{ .argv = argv }) catch |failure| {
        agents.setError(@errorName(failure), "could not run git");
        return error.GitFailed;
    };
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .success = success };
}

fn git(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    for (args) |arg| try argv.append(allocator, arg);
    return runProcess(allocator, io, argv.items);
}

fn gitOk(allocator: std.mem.Allocator, io: std.Io, args: []const []const u8) !bool {
    const result = try git(allocator, io, args);
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    return result.success;
}

fn currentDir(allocator: std.mem.Allocator, io: std.Io) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = std.Io.Dir.cwd().realPath(io, &buffer) catch |failure| {
        agents.setError(@errorName(failure), "could not read the current directory");
        return failure;
    };
    return allocator.dupe(u8, buffer[0..length]);
}

fn topLevel(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ![]u8 {
    const args = [_][]const u8{ "-C", dir, "rev-parse", "--show-toplevel" };
    const result = try git(allocator, io, &args);
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.success) {
        agents.setError("not_found", "not inside a git repository");
        return error.NotARepository;
    }
    const trimmed = std.mem.trim(u8, result.stdout, " \t\r\n");
    if (trimmed.len == 0) {
        agents.setError("not_found", "not inside a git repository");
        return error.NotARepository;
    }
    return allocator.dupe(u8, trimmed);
}

fn repoRoot(allocator: std.mem.Allocator, io: std.Io, explicit: ?[]const u8, of: ?[]const u8) ![]u8 {
    if (explicit) |repo| return topLevel(allocator, io, repo);
    if (try agents.paneCwdFor(allocator, of)) |cwd| {
        defer allocator.free(cwd);
        return topLevel(allocator, io, cwd);
    }
    const cwd = try currentDir(allocator, io);
    defer allocator.free(cwd);
    return topLevel(allocator, io, cwd);
}

fn branchSlug(allocator: std.mem.Allocator, branch: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, branch.len);
    for (branch, 0..) |byte, index| {
        out[index] = if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.') byte else '-';
    }
    return out;
}

fn defaultPath(allocator: std.mem.Allocator, repo: []const u8, branch: []const u8) ![]u8 {
    const slug = try branchSlug(allocator, branch);
    defer allocator.free(slug);
    const parent = std.fs.path.dirname(repo) orelse repo;
    const name = std.fs.path.basename(repo);
    return std.fmt.allocPrint(allocator, "{s}/{s}-worktrees/{s}", .{ parent, name, slug });
}

fn pathExists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn failFrom(result: RunResult, allocator: std.mem.Allocator, fallback: []const u8) void {
    _ = allocator;
    const trimmed = std.mem.trim(u8, result.stderr, " \t\r\n");
    if (trimmed.len != 0) {
        agents.setError("git", trimmed);
    } else {
        agents.setError("git", fallback);
    }
}

/// Creates a worktree for `branch`, refusing an existing path or branch.
pub fn worktreeAdd(allocator: std.mem.Allocator, options: WorktreeOptions) !WorktreeResult {
    const io = try agents.io();
    if (options.branch.len == 0 or options.branch[0] == '-') {
        agents.setError("invalid_params", "branch name is invalid");
        return error.InvalidBranch;
    }
    for (options.branch) |byte| {
        if (byte <= 0x20 or byte == 0x7f) {
            agents.setError("invalid_params", "branch name is invalid");
            return error.InvalidBranch;
        }
    }

    const repo = try repoRoot(allocator, io, options.repo, options.of);
    defer allocator.free(repo);

    const path = if (options.path) |given|
        try allocator.dupe(u8, given)
    else
        try defaultPath(allocator, repo, options.branch);
    errdefer allocator.free(path);

    if (pathExists(io, path)) {
        agents.setError("invalid_params", "the worktree path already exists");
        return error.PathExists;
    }

    const ref = try std.fmt.allocPrint(allocator, "refs/heads/{s}", .{options.branch});
    defer allocator.free(ref);
    if (try gitOk(allocator, io, &.{ "-C", repo, "show-ref", "--verify", "--quiet", ref })) {
        agents.setError("invalid_params", "the branch already exists");
        return error.BranchExists;
    }

    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "-C", repo, "worktree", "add", "-b", options.branch, path });
    if (options.base) |base| try args.append(allocator, base);

    const result = try git(allocator, io, args.items);
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.success) {
        failFrom(result, allocator, "git worktree add failed");
        return error.GitFailed;
    }
    return .{
        .path = path,
        .branch = try allocator.dupe(u8, options.branch),
    };
}

/// Lists the worktrees of `repo` (or the repository containing the current
/// directory when empty).
pub fn worktreeList(allocator: std.mem.Allocator, repo_arg: []const u8) ![]Worktree {
    const io = try agents.io();
    const repo = if (repo_arg.len == 0)
        try repoRoot(allocator, io, null, null)
    else
        try allocator.dupe(u8, repo_arg);
    defer allocator.free(repo);

    const result = try git(allocator, io, &.{ "-C", repo, "worktree", "list", "--porcelain" });
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.success) {
        failFrom(result, allocator, "git worktree list failed");
        return error.GitFailed;
    }

    var list: std.ArrayList(Worktree) = .empty;
    errdefer {
        for (list.items) |*item| item.deinit(allocator);
        list.deinit(allocator);
    }

    var path: ?[]u8 = null;
    var branch: ?[]u8 = null;
    var head: ?[]u8 = null;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) {
            if (path) |item_path| {
                try list.append(allocator, .{ .path = item_path, .branch = branch, .head = head });
                path = null;
                branch = null;
                head = null;
            }
            continue;
        }
        if (std.mem.startsWith(u8, line, "worktree ")) {
            if (path) |item_path| {
                try list.append(allocator, .{ .path = item_path, .branch = branch, .head = head });
                path = null;
                branch = null;
                head = null;
            }
            path = try allocator.dupe(u8, line["worktree ".len..]);
        } else if (std.mem.startsWith(u8, line, "branch refs/heads/")) {
            if (branch) |old| allocator.free(old);
            branch = try allocator.dupe(u8, line["branch refs/heads/".len..]);
        } else if (std.mem.startsWith(u8, line, "HEAD ")) {
            if (head) |old| allocator.free(old);
            head = try allocator.dupe(u8, line["HEAD ".len..]);
        }
    }
    if (path) |item_path| {
        try list.append(allocator, .{ .path = item_path, .branch = branch, .head = head });
    }
    return list.toOwnedSlice(allocator);
}

fn mainWorktree(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]u8 {
    const result = try git(allocator, io, &.{ "-C", path, "worktree", "list", "--porcelain" });
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.success) {
        agents.setError("git", "git worktree list failed");
        return error.GitFailed;
    }
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (std.mem.startsWith(u8, line, "worktree ")) {
            return allocator.dupe(u8, line["worktree ".len..]);
        }
    }
    agents.setError("not_found", "no worktree found");
    return error.NotAWorktree;
}

/// Removes the worktree at `path`. A dirty worktree is refused unless `force`
/// is set. The branch is never deleted.
pub fn worktreeRemove(allocator: std.mem.Allocator, path: []const u8, force: bool) !void {
    const io = try agents.io();
    if (!pathExists(io, path)) {
        agents.setError("not_found", "the worktree path does not exist");
        return error.NotFound;
    }

    const status = try git(allocator, io, &.{ "-C", path, "status", "--porcelain" });
    defer {
        allocator.free(status.stdout);
        allocator.free(status.stderr);
    }
    if (!status.success) {
        failFrom(status, allocator, "git status failed");
        return error.GitFailed;
    }
    const dirty = std.mem.trim(u8, status.stdout, " \t\r\n").len != 0;
    if (dirty and !force) {
        agents.setError("invalid_params", "the worktree has uncommitted changes; use --force to remove it");
        return error.DirtyWorktree;
    }

    const main = try mainWorktree(allocator, io, path);
    defer allocator.free(main);
    var args: std.ArrayList([]const u8) = .empty;
    defer args.deinit(allocator);
    try args.appendSlice(allocator, &.{ "-C", main, "worktree", "remove" });
    if (force) try args.append(allocator, "--force");
    try args.append(allocator, path);

    const result = try git(allocator, io, args.items);
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.success) {
        failFrom(result, allocator, "git worktree remove failed");
        return error.GitFailed;
    }
}

fn writeJson(writer: *std.Io.Writer, value: anytype) !void {
    var out: std.Io.Writer.Allocating = .init(std.heap.page_allocator);
    defer out.deinit();
    try std.json.Stringify.value(value, .{ .emit_null_optional_fields = false }, &out.writer);
    try writer.writeAll(out.written());
    try writer.writeAll("\n");
}

var last_exit_code: u8 = agents.exit_ok;

pub fn lastExitCode() u8 {
    return last_exit_code;
}

pub fn runCommand(allocator: std.mem.Allocator, argv: []const []const u8, out: *std.Io.Writer) !void {
    const io = agents.configuredIo();
    var err_buffer: [4096]u8 = undefined;
    var err_writer = std.Io.File.stderr().writerStreaming(io, &err_buffer);
    defer err_writer.interface.flush() catch {};
    const code = run(allocator, argv, .{ .io = io, .out = out, .err = &err_writer.interface });
    last_exit_code = code;
    if (code != agents.exit_ok) return error.CommandFailed;
}

/// CLI entry for `davinci worktree add|list|remove`.
pub fn run(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    agents.configure(options.io, options.connector);
    var args = argv;
    if (args.len != 0 and std.mem.eql(u8, args[0], "worktree")) args = args[1..];
    if (args.len == 0) {
        _ = agents.reportCurrentError(options.err);
        return agents.exit_usage;
    }
    const sub = args[0];
    const rest = args[1..];
    if (std.mem.eql(u8, sub, "add")) return runAdd(allocator, rest, options);
    if (std.mem.eql(u8, sub, "list")) return runList(allocator, rest, options);
    if (std.mem.eql(u8, sub, "remove")) return runRemove(allocator, rest, options);
    options.err.writeAll("davinci: worktree needs add, list or remove\n") catch {};
    return agents.exit_usage;
}

fn runAdd(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var branch: ?[]const u8 = null;
    var base: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var repo: ?[]const u8 = null;
    var of: ?[]const u8 = null;
    var open: ?[]const u8 = null;
    var agent: ?[]const u8 = null;
    var task: ?[]const u8 = null;
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--base")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--base needs a revision");
            base = argv[index];
        } else if (std.mem.eql(u8, token, "--path")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--path needs a path");
            path = argv[index];
        } else if (std.mem.eql(u8, token, "--repo")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--repo needs a path");
            repo = argv[index];
        } else if (std.mem.eql(u8, token, "--of")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--of needs a pane");
            of = argv[index];
        } else if (std.mem.eql(u8, token, "--open")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--open needs split, tab or window");
            open = argv[index];
        } else if (std.mem.eql(u8, token, "--agent")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--agent needs a name");
            agent = argv[index];
        } else if (std.mem.eql(u8, token, "--task")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--task needs a value");
            task = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            return usage(options.err, "unknown option for worktree add");
        } else if (branch == null) {
            branch = token;
        } else {
            return usage(options.err, "unexpected argument for worktree add");
        }
    }
    const branch_name = branch orelse return usage(options.err, "worktree add needs a branch");

    var added = worktreeAdd(allocator, .{
        .branch = branch_name,
        .base = base,
        .path = path,
        .repo = repo,
        .of = of,
    }) catch return agents.reportCurrentError(options.err);
    defer added.deinit(allocator);

    var pane_id: ?[]u8 = null;
    defer if (pane_id) |id| allocator.free(id);
    if (open != null or agent != null) {
        var spawn_options: agents.SpawnOptions = .{
            .cwd = added.path,
            .of = of,
            .agent = agent,
            .task = task,
        };
        if (open) |mode| {
            if (std.mem.eql(u8, mode, "tab")) {
                spawn_options.tab = true;
            } else if (std.mem.eql(u8, mode, "window")) {
                spawn_options.window = true;
            } else if (std.mem.eql(u8, mode, "split")) {
                spawn_options.direction = "right";
            } else {
                return usage(options.err, "--open must be split, tab or window");
            }
        }
        var opened = if (agent != null)
            agents.spawn(allocator, spawn_options) catch return agents.reportCurrentError(options.err)
        else
            agents.openPaneOnly(allocator, spawn_options) catch return agents.reportCurrentError(options.err);
        defer opened.deinit(allocator);
        pane_id = opened.pane_id;
        opened.pane_id = allocator.dupe(u8, "") catch return agents.exit_error;
    }

    if (json) {
        const Out = struct { path: []const u8, branch: []const u8, pane_id: ?[]const u8 = null };
        writeJson(options.out, Out{ .path = added.path, .branch = added.branch, .pane_id = pane_id }) catch return agents.exit_error;
    } else {
        options.out.print("worktree {s} branch {s}\n", .{ added.path, added.branch }) catch {};
        if (pane_id) |id| options.out.print("pane {s} cwd {s}\n", .{ id, added.path }) catch {};
    }
    return agents.exit_ok;
}

fn runList(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var repo: []const u8 = "";
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--repo")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--repo needs a path");
            repo = argv[index];
        } else {
            return usage(options.err, "unknown option for worktree list");
        }
    }
    const worktrees = worktreeList(allocator, repo) catch return agents.reportCurrentError(options.err);
    defer freeWorktrees(allocator, worktrees);
    if (json) {
        const Out = struct { worktrees: []const Worktree };
        writeJson(options.out, Out{ .worktrees = worktrees }) catch return agents.exit_error;
        return agents.exit_ok;
    }
    for (worktrees) |worktree| {
        options.out.print("{s}\t{s}\t{s}\n", .{
            worktree.path,
            worktree.branch orelse "",
            worktree.head orelse "",
        }) catch {};
    }
    return agents.exit_ok;
}

fn runRemove(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var target: ?[]const u8 = null;
    var repo: []const u8 = "";
    var force = false;
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, token, "--repo")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--repo needs a path");
            repo = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            return usage(options.err, "unknown option for worktree remove");
        } else if (target == null) {
            target = token;
        } else {
            return usage(options.err, "unexpected argument for worktree remove");
        }
    }
    const wanted = target orelse return usage(options.err, "worktree remove needs a path or branch");
    const io = agents.io() catch return agents.reportCurrentError(options.err);
    var path = allocator.dupe(u8, wanted) catch return agents.exit_error;
    defer allocator.free(path);
    if (std.Io.Dir.cwd().statFile(io, wanted, .{})) |_| {} else |_| {
        // A branch name is resolved through the worktree list.
        const worktrees = worktreeList(allocator, repo) catch return agents.reportCurrentError(options.err);
        defer freeWorktrees(allocator, worktrees);
        var matched: ?[]const u8 = null;
        for (worktrees) |worktree| {
            if (worktree.branch) |branch| {
                if (std.mem.eql(u8, branch, wanted)) matched = worktree.path;
            }
        }
        const found = matched orelse {
            agents.setError("not_found", "no worktree or branch with that name");
            return agents.reportCurrentError(options.err);
        };
        allocator.free(path);
        path = allocator.dupe(u8, found) catch return agents.exit_error;
    }

    worktreeRemove(allocator, path, force) catch return agents.reportCurrentError(options.err);
    if (json) {
        const Out = struct { removed: bool, path: []const u8 };
        writeJson(options.out, Out{ .removed = true, .path = path }) catch return agents.exit_error;
    } else {
        options.out.print("removed {s}\n", .{path}) catch {};
    }
    return agents.exit_ok;
}

fn usage(writer: *std.Io.Writer, message: []const u8) u8 {
    writer.print("davinci: {s}\n", .{message}) catch {};
    return agents.exit_usage;
}

const testing = std.testing;

fn runTestGit(allocator: std.mem.Allocator, args: []const []const u8) !void {
    const result = try std.process.run(allocator, testing.io, .{ .argv = args });
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    if (!result.term.success()) return error.GitFailed;
}

fn tmpDirPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const length = try tmp.dir.realPath(testing.io, &buffer);
    return allocator.dupe(u8, buffer[0..length]);
}

test "worktree add, list and dirty remove refusal in a temp repo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base);
    const repo = try std.fs.path.join(testing.allocator, &.{ base, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(testing.io, repo);
    try runTestGit(testing.allocator, &.{ "git", "init", "-q", repo });
    try runTestGit(testing.allocator, &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-q", "-m", "init" });

    agents.configure(testing.io, null);
    const path = try std.fs.path.join(testing.allocator, &.{ base, "wt" });
    defer testing.allocator.free(path);
    var added = try worktreeAdd(testing.allocator, .{
        .branch = "feat/demo",
        .path = path,
        .repo = repo,
    });
    defer added.deinit(testing.allocator);
    try testing.expectEqualStrings("feat/demo", added.branch);
    try testing.expect(std.mem.indexOf(u8, added.path, "wt") != null);

    const list = try worktreeList(testing.allocator, repo);
    defer freeWorktrees(testing.allocator, list);
    try testing.expectEqual(@as(usize, 2), list.len);

    // A dirty worktree is refused without --force.
    const dirty = try std.fs.path.join(testing.allocator, &.{ path, "file.txt" });
    defer testing.allocator.free(dirty);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = dirty, .data = "x" });
    try testing.expectError(error.DirtyWorktree, worktreeRemove(testing.allocator, path, false));

    try worktreeRemove(testing.allocator, path, true);
    const after = try worktreeList(testing.allocator, repo);
    defer freeWorktrees(testing.allocator, after);
    try testing.expectEqual(@as(usize, 1), after.len);

    // The branch was never deleted.
    try testing.expect(try gitOk(testing.allocator, testing.io, &.{ "-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/feat/demo" }));
}

test "worktree add refuses an existing branch or path and passes on git's error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base);
    const repo = try std.fs.path.join(testing.allocator, &.{ base, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(testing.io, repo);
    try runTestGit(testing.allocator, &.{ "git", "init", "-q", repo });
    try runTestGit(testing.allocator, &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-q", "-m", "init" });

    agents.configure(testing.io, null);
    const path = try std.fs.path.join(testing.allocator, &.{ base, "wt" });
    defer testing.allocator.free(path);
    var added = try worktreeAdd(testing.allocator, .{ .branch = "b1", .path = path, .repo = repo });
    added.deinit(testing.allocator);

    try testing.expectError(error.PathExists, worktreeAdd(testing.allocator, .{ .branch = "b2", .path = path, .repo = repo }));
    const other = try std.fs.path.join(testing.allocator, &.{ base, "wt2" });
    defer testing.allocator.free(other);
    try testing.expectError(error.BranchExists, worktreeAdd(testing.allocator, .{ .branch = "b1", .path = other, .repo = repo }));

    try testing.expectError(error.GitFailed, worktreeAdd(testing.allocator, .{ .branch = "b3", .base = "no-such-rev", .path = other, .repo = repo }));
    try testing.expect(std.mem.indexOf(u8, agents.lastErrorMessage(), "no-such-rev") != null);
}

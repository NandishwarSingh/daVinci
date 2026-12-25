//! Git worktrees for agents (P19.6).
//!
//! A worktree is created beside the repository, opened in a pane and never
//! removed while dirty without `--force`. Branches are never deleted.

const std = @import("std");
const agents = @import("agents.zig");
const scripting = @import("scripting.zig");
const key_mod = @import("key.zig");

pub const max_raw_diff_bytes: usize = 2 * 1024 * 1024;
pub const max_status_bytes: usize = 512 * 1024;
pub const max_control_stdout_bytes: usize = 512 * 1024;
pub const max_stderr_bytes: usize = 64 * 1024;
pub const max_config_bytes: usize = 16 * 1024;
pub const max_diff_files: usize = 200;
pub const max_hunks_per_file: usize = 200;
pub const max_lines_per_file: usize = 2_000;
pub const max_total_lines: usize = 10_000;
pub const max_line_bytes: usize = 4_096;
pub const max_untracked_file_bytes: usize = 256 * 1024;

pub const DiffLineKind = enum {
    context,
    add,
    delete,
};

pub const DiffLine = struct {
    kind: DiffLineKind,
    old_line: ?u32 = null,
    new_line: ?u32 = null,
    text: []u8,

    pub fn deinit(self: *DiffLine, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
    }
};

pub const DiffHunk = struct {
    header: []u8,
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
    lines: []DiffLine,

    pub fn deinit(self: *DiffHunk, allocator: std.mem.Allocator) void {
        allocator.free(self.header);
        for (self.lines) |*line| line.deinit(allocator);
        allocator.free(self.lines);
    }
};

pub const FileStatus = enum {
    added,
    modified,
    deleted,
    renamed,
    copied,
    untracked,
    type_changed,
};

pub const DiffFile = struct {
    path: []u8,
    old_path: ?[]u8 = null,
    status: FileStatus,
    is_binary: bool = false,
    additions: u32 = 0,
    deletions: u32 = 0,
    truncated: bool = false,
    hunks: []DiffHunk,

    pub fn deinit(self: *DiffFile, allocator: std.mem.Allocator) void {
        allocator.free(self.path);
        if (self.old_path) |old| allocator.free(old);
        for (self.hunks) |*hunk| hunk.deinit(allocator);
        allocator.free(self.hunks);
    }
};

pub const WorktreeDiff = struct {
    worktree: []u8,
    branch: ?[]u8 = null,
    base: []u8,
    head: ?[]u8 = null,
    files_total: u32,
    truncated: bool = false,
    files: []DiffFile,

    pub fn deinit(self: *WorktreeDiff, allocator: std.mem.Allocator) void {
        allocator.free(self.worktree);
        if (self.branch) |branch| allocator.free(branch);
        allocator.free(self.base);
        if (self.head) |head| allocator.free(head);
        for (self.files) |*file| file.deinit(allocator);
        allocator.free(self.files);
    }
};

pub const DiffOptions = struct {
    path: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    repo: ?[]const u8 = null,
    of: ?[]const u8 = null,
    base: ?[]const u8 = null,
    file: ?[]const u8 = null,
};

pub const CommentOptions = struct {
    pane: []const u8,
    file: []const u8,
    line: u32,
    removed: bool = false,
    comment: []const u8,
};

pub const CommentResult = struct {
    sent: bool,
    pane_id: []u8,
    file: []u8,
    line: u32,
    removed: bool,
    message: []u8,

    pub fn deinit(self: *CommentResult, allocator: std.mem.Allocator) void {
        allocator.free(self.pane_id);
        allocator.free(self.file);
        allocator.free(self.message);
    }
};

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

fn runProcessLimited(
    allocator: std.mem.Allocator,
    io: std.Io,
    argv: []const []const u8,
    stdout_limit: usize,
    stderr_limit: usize,
) !RunResult {
    const result = std.process.run(allocator, io, .{
        .argv = argv,
        .stdout_limit = .limited(stdout_limit),
        .stderr_limit = .limited(stderr_limit),
    }) catch |failure| switch (failure) {
        error.StreamTooLong => return error.StreamTooLong,
        else => {
            agents.setError(@errorName(failure), "could not run git");
            return error.GitFailed;
        },
    };
    const success = switch (result.term) {
        .exited => |code| code == 0,
        else => false,
    };
    return .{ .stdout = result.stdout, .stderr = result.stderr, .success = success };
}

fn runProcess(allocator: std.mem.Allocator, io: std.Io, argv: []const []const u8) !RunResult {
    return runProcessLimited(allocator, io, argv, max_control_stdout_bytes, max_stderr_bytes) catch |failure| switch (failure) {
        error.StreamTooLong => {
            agents.setError("limit_exceeded", "git output exceeded the safety limit");
            return error.GitFailed;
        },
        else => return failure,
    };
}

fn gitLimited(
    allocator: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    stdout_limit: usize,
    stderr_limit: usize,
) !RunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    for (args) |arg| try argv.append(allocator, arg);
    return runProcessLimited(allocator, io, argv.items, stdout_limit, stderr_limit);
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

/// `given` as an absolute path. A relative one starts at the current directory,
/// where the person typed it; git would start at the repository root.
fn absolutePath(allocator: std.mem.Allocator, io: std.Io, given: []const u8) ![]u8 {
    if (std.fs.path.isAbsolute(given)) return allocator.dupe(u8, given);
    const cwd = try currentDir(allocator, io);
    defer allocator.free(cwd);
    return std.fs.path.resolve(allocator, &.{ cwd, given });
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

pub fn isValidRef(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-') return false;
    if (std.mem.indexOf(u8, value, "..") != null) return false;
    for (value) |byte| {
        if (byte <= 0x20 or byte == 0x7f) return false;
    }
    return true;
}

pub fn isValidFilePath(value: []const u8) bool {
    if (value.len == 0 or value[0] == '-' or value[0] == '/') return false;
    for (value) |byte| {
        if (byte < 0x20 or byte == 0x7f or byte == '\\') return false;
    }
    var parts = std.mem.splitScalar(u8, value, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) {
            return false;
        }
    }
    return true;
}

/// Collapses control characters and whitespace runs into single spaces so a
/// review comment is strictly one terminal message with no embedded submits.
pub fn sanitizeSingleLine(allocator: std.mem.Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var pending_space = false;
    var index: usize = 0;
    while (index < text.len) {
        const byte = text[index];
        if (byte <= 0x20 or byte == 0x7f) {
            if (out.items.len != 0) pending_space = true;
            index += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            if (pending_space) {
                try out.append(allocator, ' ');
                pending_space = false;
            }
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            index += 1;
            continue;
        };
        if (index + seq_len > text.len) {
            if (pending_space) {
                try out.append(allocator, ' ');
                pending_space = false;
            }
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            index += 1;
            continue;
        }
        if (std.unicode.utf8Decode(text[index .. index + seq_len])) |_| {
            if (pending_space) {
                try out.append(allocator, ' ');
                pending_space = false;
            }
            try out.appendSlice(allocator, text[index .. index + seq_len]);
            index += seq_len;
        } else |_| {
            if (pending_space) {
                try out.append(allocator, ' ');
                pending_space = false;
            }
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            index += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Formats a single-line review comment bound to a file and 1-based line.
pub fn formatLineComment(
    allocator: std.mem.Allocator,
    file: []const u8,
    line: u32,
    removed: bool,
    comment: []const u8,
) ![]u8 {
    if (!isValidFilePath(file)) {
        agents.setError("invalid_params", "file path is invalid");
        return error.InvalidFile;
    }
    if (line == 0) {
        agents.setError("invalid_params", "line must be at least 1");
        return error.InvalidLine;
    }
    if (std.mem.indexOfScalar(u8, comment, 0) != null) {
        agents.setError("invalid_params", "comment contains an invalid byte");
        return error.InvalidComment;
    }
    const sanitized = try sanitizeSingleLine(allocator, comment);
    defer allocator.free(sanitized);
    if (sanitized.len == 0) {
        agents.setError("invalid_params", "comment must not be empty");
        return error.EmptyComment;
    }
    if (removed) {
        return std.fmt.allocPrint(allocator, "Review comment on {s}:{d} (removed): {s}", .{ file, line, sanitized });
    }
    return std.fmt.allocPrint(allocator, "Review comment on {s}:{d}: {s}", .{ file, line, sanitized });
}

fn dupeValidUtf8Bounded(allocator: std.mem.Allocator, raw: []const u8, limit: usize) !struct { text: []u8, truncated: bool } {
    var truncated = raw.len > limit;
    var slice = if (truncated) raw[0..limit] else raw;
    if (truncated) {
        while (slice.len > 0 and (slice[slice.len - 1] & 0xC0) == 0x80) {
            slice = slice[0 .. slice.len - 1];
        }
        if (slice.len > 0) {
            const last = slice[slice.len - 1];
            if (last >= 0xC0) {
                const expected = std.unicode.utf8ByteSequenceLength(last) catch 0;
                if (expected > 1) slice = slice[0 .. slice.len - 1];
            }
        }
    }
    if (std.unicode.utf8ValidateSlice(slice)) {
        return .{ .text = try allocator.dupe(u8, slice), .truncated = truncated };
    }
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var index: usize = 0;
    while (index < slice.len) {
        const byte = slice[index];
        if (byte < 0x80) {
            try out.append(allocator, byte);
            index += 1;
            continue;
        }
        const seq_len = std.unicode.utf8ByteSequenceLength(byte) catch {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            index += 1;
            continue;
        };
        if (index + seq_len > slice.len) {
            truncated = true;
            break;
        }
        if (std.unicode.utf8Decode(slice[index .. index + seq_len])) |_| {
            try out.appendSlice(allocator, slice[index .. index + seq_len]);
            index += seq_len;
        } else |_| {
            try out.appendSlice(allocator, "\xef\xbf\xbd");
            index += 1;
        }
    }
    return .{ .text = try out.toOwnedSlice(allocator), .truncated = truncated };
}

fn recordBranchBase(allocator: std.mem.Allocator, io: std.Io, wt_path: []const u8, branch: []const u8, base: ?[]const u8) !void {
    if (!isValidRef(branch)) return;
    const rev_expr = if (base) |explicit| blk: {
        if (!isValidRef(explicit)) return;
        break :blk try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{explicit});
    } else try allocator.dupe(u8, "HEAD^{commit}");
    defer allocator.free(rev_expr);

    const head_result = gitLimited(
        allocator,
        io,
        &.{ "-C", wt_path, "rev-parse", "--verify", "--end-of-options", rev_expr },
        max_config_bytes,
        max_stderr_bytes,
    ) catch return;
    defer {
        allocator.free(head_result.stdout);
        allocator.free(head_result.stderr);
    }
    if (!head_result.success) return;
    const trimmed = std.mem.trim(u8, head_result.stdout, " \t\r\n");
    if (!isValidRef(trimmed)) return;

    const key = try std.fmt.allocPrint(allocator, "branch.{s}.davinci-base", .{branch});
    defer allocator.free(key);
    const stored = git(allocator, io, &.{ "-C", wt_path, "config", "--local", key, trimmed }) catch return;
    allocator.free(stored.stdout);
    allocator.free(stored.stderr);
}

/// Creates a worktree for `branch`, refusing an existing path or branch.
pub fn worktreeAdd(allocator: std.mem.Allocator, options: WorktreeOptions) !WorktreeResult {
    const io = try agents.io();
    if (!isValidRef(options.branch)) {
        agents.setError("invalid_params", "branch name is invalid");
        return error.InvalidBranch;
    }
    if (options.base) |base| {
        if (!isValidRef(base)) {
            agents.setError("invalid_params", "base revision is invalid");
            return error.InvalidBase;
        }
    }
    if (options.path) |given| {
        if (given.len == 0) {
            agents.setError("invalid_params", "the worktree path is empty");
            return error.InvalidPath;
        }
    }

    const repo = try repoRoot(allocator, io, options.repo, options.of);
    defer allocator.free(repo);

    const path = if (options.path) |given|
        try absolutePath(allocator, io, given)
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
    try recordBranchBase(allocator, io, path, options.branch, options.base);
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

fn verifyCommit(allocator: std.mem.Allocator, io: std.Io, wt_path: []const u8, rev: []const u8) !bool {
    const rev_commit = try std.fmt.allocPrint(allocator, "{s}^{{commit}}", .{rev});
    defer allocator.free(rev_commit);
    const result = gitLimited(
        allocator,
        io,
        &.{ "-C", wt_path, "rev-parse", "--verify", "--quiet", "--end-of-options", rev_commit },
        max_config_bytes,
        max_stderr_bytes,
    ) catch return false;
    defer {
        allocator.free(result.stdout);
        allocator.free(result.stderr);
    }
    return result.success;
}

fn resolveBase(
    allocator: std.mem.Allocator,
    io: std.Io,
    wt_path: []const u8,
    branch: ?[]const u8,
    explicit_base: ?[]const u8,
) ![]u8 {
    if (explicit_base) |base| {
        if (!isValidRef(base)) {
            agents.setError("invalid_params", "base revision is invalid");
            return error.InvalidBase;
        }
        if (!(try verifyCommit(allocator, io, wt_path, base))) {
            agents.setError("invalid_params", "base revision was not found");
            return error.InvalidBase;
        }
        return allocator.dupe(u8, base);
    }

    if (branch) |name| {
        if (isValidRef(name)) {
            const key = try std.fmt.allocPrint(allocator, "branch.{s}.davinci-base", .{name});
            defer allocator.free(key);
            if (gitLimited(
                allocator,
                io,
                &.{ "-C", wt_path, "config", "--local", "--get", key },
                max_config_bytes,
                max_stderr_bytes,
            )) |stored| {
                defer {
                    allocator.free(stored.stdout);
                    allocator.free(stored.stderr);
                }
                if (stored.success) {
                    const trimmed = std.mem.trim(u8, stored.stdout, " \t\r\n");
                    if (isValidRef(trimmed) and (try verifyCommit(allocator, io, wt_path, trimmed))) {
                        return allocator.dupe(u8, trimmed);
                    }
                }
            } else |_| {}
        }
    }

    const candidates = [_][]const u8{ "@{upstream}", "origin/HEAD", "main", "master" };
    for (candidates) |candidate| {
        const result = gitLimited(
            allocator,
            io,
            &.{ "-C", wt_path, "merge-base", "HEAD", candidate },
            max_config_bytes,
            max_stderr_bytes,
        ) catch continue;
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }
        if (!result.success) continue;
        const sha = std.mem.trim(u8, result.stdout, " \t\r\n");
        if (isValidRef(sha)) return allocator.dupe(u8, sha);
    }

    agents.setError("invalid_params", "could not determine base revision; pass base");
    return error.MissingBase;
}

const HunkRange = struct {
    start: u32,
    count: u32,
};

fn parseHunkRange(token: []const u8, prefix: u8) ?HunkRange {
    if (token.len < 2 or token[0] != prefix) return null;
    const body = token[1..];
    if (std.mem.indexOfScalar(u8, body, ',')) |comma| {
        const start = std.fmt.parseInt(u32, body[0..comma], 10) catch return null;
        const count = std.fmt.parseInt(u32, body[comma + 1 ..], 10) catch return null;
        return .{ .start = start, .count = count };
    }
    const start = std.fmt.parseInt(u32, body, 10) catch return null;
    return .{ .start = start, .count = 1 };
}

const HunkHeader = struct {
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
};

fn parseHunkHeader(line: []const u8) ?HunkHeader {
    if (!std.mem.startsWith(u8, line, "@@ ")) return null;
    const rest = line[3..];
    const close = std.mem.indexOf(u8, rest, " @@") orelse return null;
    var iter = std.mem.splitScalar(u8, rest[0..close], ' ');
    const old_tok = iter.next() orelse return null;
    const new_tok = iter.next() orelse return null;
    const old_range = parseHunkRange(old_tok, '-') orelse return null;
    const new_range = parseHunkRange(new_tok, '+') orelse return null;
    return .{
        .old_start = old_range.start,
        .old_count = old_range.count,
        .new_start = new_range.start,
        .new_count = new_range.count,
    };
}

fn stripDiffPrefix(path: []const u8, prefix: []const u8) []const u8 {
    if (std.mem.startsWith(u8, path, prefix)) return path[prefix.len..];
    return path;
}

fn parseGitDiffPaths(line: []const u8) ?struct { old_path: []const u8, new_path: []const u8 } {
    const prefix = "diff --git a/";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const rest = line[prefix.len..];
    if (std.mem.indexOf(u8, rest, " b/")) |split| {
        return .{ .old_path = rest[0..split], .new_path = rest[split + 3 ..] };
    }
    return null;
}

const DiffParseResult = struct {
    files: []DiffFile,
    files_total: u32,
    total_lines: usize,
    truncated: bool,
};

const PendingHunk = struct {
    header: []u8,
    old_start: u32,
    old_count: u32,
    new_start: u32,
    new_count: u32,
    lines: std.ArrayList(DiffLine) = .empty,
    remaining_old: u32,
    remaining_new: u32,

    fn deinit(self: *PendingHunk, allocator: std.mem.Allocator) void {
        allocator.free(self.header);
        for (self.lines.items) |*line| line.deinit(allocator);
        self.lines.deinit(allocator);
    }

    fn finish(self: *PendingHunk, allocator: std.mem.Allocator) !DiffHunk {
        const owned_lines = try self.lines.toOwnedSlice(allocator);
        const header = self.header;
        self.header = &.{};
        return .{
            .header = header,
            .old_start = self.old_start,
            .old_count = self.old_count,
            .new_start = self.new_start,
            .new_count = self.new_count,
            .lines = owned_lines,
        };
    }
};

const PendingFile = struct {
    path: ?[]u8 = null,
    old_path: ?[]u8 = null,
    status: FileStatus = .modified,
    is_binary: bool = false,
    additions: u32 = 0,
    deletions: u32 = 0,
    truncated: bool = false,
    hunks: std.ArrayList(DiffHunk) = .empty,
    current_hunk: ?PendingHunk = null,
    line_count: usize = 0,

    fn deinit(self: *PendingFile, allocator: std.mem.Allocator) void {
        if (self.current_hunk) |*hunk| hunk.deinit(allocator);
        for (self.hunks.items) |*hunk| hunk.deinit(allocator);
        self.hunks.deinit(allocator);
        if (self.path) |p| allocator.free(p);
        if (self.old_path) |p| allocator.free(p);
    }

    fn flushHunk(self: *PendingFile, allocator: std.mem.Allocator) !void {
        if (self.current_hunk) |*hunk| {
            const finished = try hunk.finish(allocator);
            self.current_hunk = null;
            errdefer {
                var copy = finished;
                copy.deinit(allocator);
            }
            try self.hunks.append(allocator, finished);
        }
    }

    fn finish(self: *PendingFile, allocator: std.mem.Allocator) !DiffFile {
        try self.flushHunk(allocator);
        const owned_hunks = try self.hunks.toOwnedSlice(allocator);
        errdefer {
            for (owned_hunks) |*h| h.deinit(allocator);
            allocator.free(owned_hunks);
        }
        const path = self.path orelse try allocator.dupe(u8, "");
        self.path = null;
        const old_path = self.old_path;
        self.old_path = null;
        return .{
            .path = path,
            .old_path = old_path,
            .status = self.status,
            .is_binary = self.is_binary,
            .additions = self.additions,
            .deletions = self.deletions,
            .truncated = self.truncated,
            .hunks = owned_hunks,
        };
    }
};

fn parseUnifiedDiff(allocator: std.mem.Allocator, raw: []const u8) !DiffParseResult {
    var files: std.ArrayList(DiffFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }

    var current: ?PendingFile = null;
    defer if (current) |*pending| pending.deinit(allocator);

    var files_total: u32 = 0;
    var total_lines: usize = 0;
    var truncated = false;
    var cur_old: u32 = 0;
    var cur_new: u32 = 0;
    var saw_deleted_mode = false;
    var saw_new_mode = false;
    var saw_symlink_mode = false;

    var iter = std.mem.splitScalar(u8, raw, '\n');
    while (iter.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.startsWith(u8, line, "diff --git ")) {
            if (current) |*pending| {
                const finished = try pending.finish(allocator);
                current = null;
                errdefer {
                    var copy = finished;
                    copy.deinit(allocator);
                }
                try files.append(allocator, finished);
            }
            files_total += 1;
            saw_deleted_mode = false;
            saw_new_mode = false;
            saw_symlink_mode = false;
            if (files.items.len >= max_diff_files) {
                truncated = true;
                continue;
            }
            var pending: PendingFile = .{};
            errdefer pending.deinit(allocator);
            if (parseGitDiffPaths(line)) |paths| {
                const safe_new = try dupeValidUtf8Bounded(allocator, paths.new_path, max_line_bytes);
                pending.path = safe_new.text;
                if (safe_new.truncated) {
                    pending.truncated = true;
                    truncated = true;
                }
                if (!std.mem.eql(u8, paths.old_path, paths.new_path)) {
                    const safe_old = try dupeValidUtf8Bounded(allocator, paths.old_path, max_line_bytes);
                    pending.old_path = safe_old.text;
                    if (safe_old.truncated) {
                        pending.truncated = true;
                        truncated = true;
                    }
                }
            }
            current = pending;
            continue;
        }

        const pending = if (current) |*file| file else continue;

        if (pending.current_hunk) |*hunk| {
            if (hunk.remaining_old > 0 or hunk.remaining_new > 0) {
                if (std.mem.eql(u8, line, "\\ No newline at end of file")) {
                    continue;
                }
                if (line.len > 0 and (line[0] == ' ' or line[0] == '+' or line[0] == '-')) {
                    const kind: DiffLineKind = switch (line[0]) {
                        ' ' => .context,
                        '+' => .add,
                        '-' => .delete,
                        else => unreachable,
                    };
                    var old_line: ?u32 = null;
                    var new_line: ?u32 = null;
                    switch (kind) {
                        .context => {
                            old_line = cur_old;
                            new_line = cur_new;
                            cur_old += 1;
                            cur_new += 1;
                            if (hunk.remaining_old > 0) hunk.remaining_old -= 1;
                            if (hunk.remaining_new > 0) hunk.remaining_new -= 1;
                        },
                        .add => {
                            new_line = cur_new;
                            cur_new += 1;
                            pending.additions += 1;
                            if (hunk.remaining_new > 0) hunk.remaining_new -= 1;
                        },
                        .delete => {
                            old_line = cur_old;
                            cur_old += 1;
                            pending.deletions += 1;
                            if (hunk.remaining_old > 0) hunk.remaining_old -= 1;
                        },
                    }
                    if (pending.line_count >= max_lines_per_file or total_lines >= max_total_lines) {
                        pending.truncated = true;
                        truncated = true;
                        continue;
                    }
                    const cleaned = try dupeValidUtf8Bounded(allocator, line[1..], max_line_bytes);
                    errdefer allocator.free(cleaned.text);
                    if (cleaned.truncated) {
                        pending.truncated = true;
                        truncated = true;
                    }
                    try hunk.lines.append(allocator, .{
                        .kind = kind,
                        .old_line = old_line,
                        .new_line = new_line,
                        .text = cleaned.text,
                    });
                    pending.line_count += 1;
                    total_lines += 1;
                    continue;
                }
            }
            try pending.flushHunk(allocator);
        }

        if (std.mem.startsWith(u8, line, "@@ ")) {
            const parsed = parseHunkHeader(line) orelse continue;
            if (pending.hunks.items.len >= max_hunks_per_file or total_lines >= max_total_lines) {
                pending.truncated = true;
                truncated = true;
                continue;
            }
            const header_clean = try dupeValidUtf8Bounded(allocator, line, max_line_bytes);
            errdefer allocator.free(header_clean.text);
            if (header_clean.truncated) {
                pending.truncated = true;
                truncated = true;
            }
            pending.current_hunk = .{
                .header = header_clean.text,
                .old_start = parsed.old_start,
                .old_count = parsed.old_count,
                .new_start = parsed.new_start,
                .new_count = parsed.new_count,
                .remaining_old = parsed.old_count,
                .remaining_new = parsed.new_count,
            };
            cur_old = parsed.old_start;
            cur_new = parsed.new_start;
            continue;
        }

        if (std.mem.startsWith(u8, line, "new file mode ")) {
            saw_new_mode = true;
            if (std.mem.endsWith(u8, line, "120000")) saw_symlink_mode = true;
            pending.status = if (saw_deleted_mode and saw_symlink_mode) .type_changed else .added;
        } else if (std.mem.startsWith(u8, line, "deleted file mode ")) {
            saw_deleted_mode = true;
            if (std.mem.endsWith(u8, line, "120000")) saw_symlink_mode = true;
            pending.status = if (saw_new_mode and saw_symlink_mode) .type_changed else .deleted;
        } else if (std.mem.startsWith(u8, line, "old mode 120000") or std.mem.startsWith(u8, line, "new mode 120000")) {
            pending.status = .type_changed;
        } else if (std.mem.startsWith(u8, line, "rename from ")) {
            pending.status = .renamed;
            const clean = try dupeValidUtf8Bounded(allocator, line["rename from ".len..], max_line_bytes);
            if (pending.old_path) |old| allocator.free(old);
            pending.old_path = clean.text;
            if (clean.truncated) {
                pending.truncated = true;
                truncated = true;
            }
        } else if (std.mem.startsWith(u8, line, "rename to ")) {
            pending.status = .renamed;
            const clean = try dupeValidUtf8Bounded(allocator, line["rename to ".len..], max_line_bytes);
            if (pending.path) |old| allocator.free(old);
            pending.path = clean.text;
            if (clean.truncated) {
                pending.truncated = true;
                truncated = true;
            }
        } else if (std.mem.startsWith(u8, line, "copy from ")) {
            pending.status = .copied;
            const clean = try dupeValidUtf8Bounded(allocator, line["copy from ".len..], max_line_bytes);
            if (pending.old_path) |old| allocator.free(old);
            pending.old_path = clean.text;
            if (clean.truncated) {
                pending.truncated = true;
                truncated = true;
            }
        } else if (std.mem.startsWith(u8, line, "copy to ")) {
            pending.status = .copied;
            const clean = try dupeValidUtf8Bounded(allocator, line["copy to ".len..], max_line_bytes);
            if (pending.path) |old| allocator.free(old);
            pending.path = clean.text;
            if (clean.truncated) {
                pending.truncated = true;
                truncated = true;
            }
        } else if (std.mem.startsWith(u8, line, "--- ")) {
            const raw_path = line[4..];
            if (std.mem.eql(u8, raw_path, "/dev/null")) {
                if (pending.status == .modified) pending.status = .added;
            } else {
                const stripped = stripDiffPrefix(raw_path, "a/");
                if (pending.status == .renamed or pending.status == .copied) {
                    const clean = try dupeValidUtf8Bounded(allocator, stripped, max_line_bytes);
                    if (pending.old_path) |old| allocator.free(old);
                    pending.old_path = clean.text;
                } else if (pending.path == null) {
                    const clean = try dupeValidUtf8Bounded(allocator, stripped, max_line_bytes);
                    pending.path = clean.text;
                }
            }
        } else if (std.mem.startsWith(u8, line, "+++ ")) {
            const raw_path = line[4..];
            if (std.mem.eql(u8, raw_path, "/dev/null")) {
                if (pending.status == .modified) pending.status = .deleted;
            } else {
                const stripped = stripDiffPrefix(raw_path, "b/");
                const clean = try dupeValidUtf8Bounded(allocator, stripped, max_line_bytes);
                if (pending.path) |old| allocator.free(old);
                pending.path = clean.text;
            }
        } else if (std.mem.startsWith(u8, line, "Binary files ") or std.mem.eql(u8, line, "GIT binary patch")) {
            pending.is_binary = true;
        }
    }

    if (current) |*pending| {
        const finished = try pending.finish(allocator);
        current = null;
        errdefer {
            var copy = finished;
            copy.deinit(allocator);
        }
        try files.append(allocator, finished);
    }

    return .{
        .files = try files.toOwnedSlice(allocator),
        .files_total = files_total,
        .total_lines = total_lines,
        .truncated = truncated,
    };
}

fn parseNumstatZ(allocator: std.mem.Allocator, raw: []const u8) !DiffParseResult {
    var files: std.ArrayList(DiffFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    var files_total: u32 = 0;
    var truncated = true;

    var iter = std.mem.splitScalar(u8, raw, 0);
    while (iter.next()) |record| {
        if (record.len == 0) continue;
        const tab1 = std.mem.indexOfScalar(u8, record, '\t') orelse continue;
        const rest = record[tab1 + 1 ..];
        const tab2 = std.mem.indexOfScalar(u8, rest, '\t') orelse continue;
        const add_text = record[0..tab1];
        const del_text = rest[0..tab2];
        const path_part = rest[tab2 + 1 ..];

        const is_binary = std.mem.eql(u8, add_text, "-") and std.mem.eql(u8, del_text, "-");
        const additions = if (is_binary) 0 else (std.fmt.parseInt(u32, add_text, 10) catch 0);
        const deletions = if (is_binary) 0 else (std.fmt.parseInt(u32, del_text, 10) catch 0);

        var old_raw: ?[]const u8 = null;
        var new_raw: []const u8 = path_part;
        var status: FileStatus = .modified;
        if (path_part.len == 0) {
            old_raw = iter.next() orelse continue;
            new_raw = iter.next() orelse continue;
            status = .renamed;
        }

        files_total += 1;
        if (files.items.len >= max_diff_files) {
            truncated = true;
            continue;
        }
        const path_clean = try dupeValidUtf8Bounded(allocator, new_raw, max_line_bytes);
        errdefer allocator.free(path_clean.text);
        var old_path: ?[]u8 = null;
        errdefer if (old_path) |p| allocator.free(p);
        if (old_raw) |old| {
            const old_clean = try dupeValidUtf8Bounded(allocator, old, max_line_bytes);
            old_path = old_clean.text;
        }
        const empty_hunks = try allocator.alloc(DiffHunk, 0);
        errdefer allocator.free(empty_hunks);
        try files.append(allocator, .{
            .path = path_clean.text,
            .old_path = old_path,
            .status = status,
            .is_binary = is_binary,
            .additions = additions,
            .deletions = deletions,
            .truncated = true,
            .hunks = empty_hunks,
        });
    }

    return .{
        .files = try files.toOwnedSlice(allocator),
        .files_total = files_total,
        .total_lines = 0,
        .truncated = truncated,
    };
}

fn isPathInsideRoot(root_real: []const u8, file_real: []const u8) bool {
    if (root_real.len == 0 or file_real.len <= root_real.len) return false;
    if (!std.mem.startsWith(u8, file_real, root_real)) return false;
    if (root_real[root_real.len - 1] == std.fs.path.sep) return true;
    return file_real[root_real.len] == std.fs.path.sep;
}

fn buildUntrackedFile(
    allocator: std.mem.Allocator,
    io: std.Io,
    root_dir: std.Io.Dir,
    root_real: []const u8,
    rel_path: []const u8,
    remaining_lines: usize,
) !?struct { file: DiffFile, lines_added: usize, truncated: bool } {
    if (!isValidFilePath(rel_path)) return null;

    const meta = root_dir.statFile(io, rel_path, .{ .follow_symlinks = false }) catch return null;
    if (meta.kind != .file) return null;

    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real_len = root_dir.realPathFile(io, rel_path, &real_buf) catch return null;
    if (!isPathInsideRoot(root_real, real_buf[0..real_len])) return null;

    var file_handle = root_dir.openFile(io, rel_path, .{
        .follow_symlinks = false,
        .resolve_beneath = true,
    }) catch return null;
    defer file_handle.close(io);

    const handle_meta = file_handle.stat(io) catch return null;
    if (handle_meta.kind != .file) return null;

    const read_cap: u64 = max_untracked_file_bytes + 1;
    const to_alloc: usize = @intCast(@min(handle_meta.size +| 1, read_cap));
    const buffer = try allocator.alloc(u8, @max(to_alloc, 1));
    defer allocator.free(buffer);
    const bytes_read = file_handle.readPositionalAll(io, buffer, 0) catch return null;
    var truncated = bytes_read > max_untracked_file_bytes or handle_meta.size > max_untracked_file_bytes;
    const data = if (bytes_read > max_untracked_file_bytes) buffer[0..max_untracked_file_bytes] else buffer[0..bytes_read];

    const path_clean = try dupeValidUtf8Bounded(allocator, rel_path, max_line_bytes);
    errdefer allocator.free(path_clean.text);
    if (path_clean.truncated) truncated = true;

    if (std.mem.indexOfScalar(u8, data, 0) != null) {
        const empty_hunks = try allocator.alloc(DiffHunk, 0);
        return .{
            .file = .{
                .path = path_clean.text,
                .status = .untracked,
                .is_binary = true,
                .truncated = truncated,
                .hunks = empty_hunks,
            },
            .lines_added = 0,
            .truncated = truncated,
        };
    }

    if (data.len == 0) {
        const empty_hunks = try allocator.alloc(DiffHunk, 0);
        return .{
            .file = .{
                .path = path_clean.text,
                .status = .untracked,
                .truncated = truncated,
                .hunks = empty_hunks,
            },
            .lines_added = 0,
            .truncated = truncated,
        };
    }

    const line_cap = @min(max_lines_per_file, remaining_lines);
    var lines: std.ArrayList(DiffLine) = .empty;
    errdefer {
        for (lines.items) |*l| l.deinit(allocator);
        lines.deinit(allocator);
    }
    var iter = std.mem.splitScalar(u8, data, '\n');
    var new_line_num: u32 = 1;
    while (iter.next()) |raw_line| {
        if (raw_line.len == 0 and iter.index == null) break;
        if (lines.items.len >= line_cap) {
            truncated = true;
            break;
        }
        const stripped = std.mem.trimEnd(u8, raw_line, "\r");
        const clean = try dupeValidUtf8Bounded(allocator, stripped, max_line_bytes);
        errdefer allocator.free(clean.text);
        if (clean.truncated) truncated = true;
        try lines.append(allocator, .{
            .kind = .add,
            .old_line = null,
            .new_line = new_line_num,
            .text = clean.text,
        });
        new_line_num += 1;
    }

    const added_count: u32 = @intCast(lines.items.len);
    if (added_count == 0) {
        lines.deinit(allocator);
        const empty_hunks = try allocator.alloc(DiffHunk, 0);
        return .{
            .file = .{
                .path = path_clean.text,
                .status = .untracked,
                .truncated = truncated,
                .hunks = empty_hunks,
            },
            .lines_added = 0,
            .truncated = truncated,
        };
    }

    const owned_lines = try lines.toOwnedSlice(allocator);
    errdefer {
        for (owned_lines) |*l| l.deinit(allocator);
        allocator.free(owned_lines);
    }
    const header = try std.fmt.allocPrint(allocator, "@@ -0,0 +1,{d} @@", .{added_count});
    errdefer allocator.free(header);
    const hunks = try allocator.alloc(DiffHunk, 1);
    hunks[0] = .{
        .header = header,
        .old_start = 0,
        .old_count = 0,
        .new_start = 1,
        .new_count = added_count,
        .lines = owned_lines,
    };
    return .{
        .file = .{
            .path = path_clean.text,
            .status = .untracked,
            .additions = added_count,
            .truncated = truncated,
            .hunks = hunks,
        },
        .lines_added = owned_lines.len,
        .truncated = truncated,
    };
}

fn findWorktreeRoot(allocator: std.mem.Allocator, io: std.Io, options: DiffOptions) ![]u8 {
    if (options.path) |path| {
        return topLevel(allocator, io, path);
    }
    if (options.branch) |wanted| {
        if (!isValidRef(wanted)) {
            agents.setError("invalid_params", "branch name is invalid");
            return error.InvalidBranch;
        }
        const repo = try repoRoot(allocator, io, options.repo, options.of);
        defer allocator.free(repo);
        const list = try worktreeList(allocator, repo);
        defer freeWorktrees(allocator, list);
        for (list) |item| {
            if (item.branch) |item_branch| {
                if (std.mem.eql(u8, item_branch, wanted)) {
                    return allocator.dupe(u8, item.path);
                }
            }
        }
        agents.setError("not_found", "no worktree for that branch");
        return error.NotFound;
    }
    return repoRoot(allocator, io, options.repo, options.of);
}

/// Computes the structured diff of a worktree against its base revision,
/// including committed branch changes, staged/unstaged edits, and untracked files.
pub fn worktreeDiff(allocator: std.mem.Allocator, options: DiffOptions) !WorktreeDiff {
    const io = try agents.io();
    if (options.file) |file_filter| {
        if (!isValidFilePath(file_filter)) {
            agents.setError("invalid_params", "file path is invalid");
            return error.InvalidFile;
        }
    }

    const wt_path = try findWorktreeRoot(allocator, io, options);
    errdefer allocator.free(wt_path);

    var branch: ?[]u8 = null;
    errdefer if (branch) |b| allocator.free(b);
    var head: ?[]u8 = null;
    errdefer if (head) |h| allocator.free(h);

    if (worktreeList(allocator, wt_path)) |list| {
        defer freeWorktrees(allocator, list);
        for (list) |item| {
            if (std.mem.eql(u8, item.path, wt_path)) {
                if (item.branch) |item_branch| branch = try allocator.dupe(u8, item_branch);
                if (item.head) |item_head| head = try allocator.dupe(u8, item_head);
                break;
            }
        }
    } else |_| {}

    const base = try resolveBase(allocator, io, wt_path, branch, options.base);
    errdefer allocator.free(base);

    var diff_args: std.ArrayList([]const u8) = .empty;
    defer diff_args.deinit(allocator);
    try diff_args.appendSlice(allocator, &.{
        "-C",               wt_path,
        "-c",               "core.quotepath=false",
        "-c",               "color.ui=false",
        "diff",             "-M",
        "--no-ext-diff",    "--no-textconv",
        "--no-color",       "--unified=3",
        "--end-of-options", base,
    });
    if (options.file) |file_filter| {
        try diff_args.appendSlice(allocator, &.{ "--", file_filter });
    }

    var files: std.ArrayList(DiffFile) = .empty;
    errdefer {
        for (files.items) |*file| file.deinit(allocator);
        files.deinit(allocator);
    }
    var files_total: u32 = 0;
    var total_lines: usize = 0;
    var truncated = false;

    const parsed_tracked: DiffParseResult = blk: {
        const diff_res = gitLimited(allocator, io, diff_args.items, max_raw_diff_bytes, max_stderr_bytes) catch |failure| switch (failure) {
            error.StreamTooLong => {
                truncated = true;
                var numstat_args: std.ArrayList([]const u8) = .empty;
                defer numstat_args.deinit(allocator);
                try numstat_args.appendSlice(allocator, &.{
                    "-C",               wt_path,
                    "-c",               "core.quotepath=false",
                    "-c",               "color.ui=false",
                    "diff",             "-M",
                    "--no-ext-diff",    "--no-textconv",
                    "--numstat",        "-z",
                    "--end-of-options", base,
                });
                if (options.file) |file_filter| {
                    try numstat_args.appendSlice(allocator, &.{ "--", file_filter });
                }
                const stat_res = gitLimited(allocator, io, numstat_args.items, max_raw_diff_bytes, max_stderr_bytes) catch |stat_err| switch (stat_err) {
                    error.StreamTooLong => {
                        break :blk .{
                            .files = try allocator.alloc(DiffFile, 0),
                            .files_total = 0,
                            .total_lines = 0,
                            .truncated = true,
                        };
                    },
                    else => {
                        agents.setError("git", "git diff failed");
                        return error.GitFailed;
                    },
                };
                defer {
                    allocator.free(stat_res.stdout);
                    allocator.free(stat_res.stderr);
                }
                if (!stat_res.success) {
                    agents.setError("git", "git diff failed");
                    return error.GitFailed;
                }
                break :blk try parseNumstatZ(allocator, stat_res.stdout);
            },
            else => {
                agents.setError("git", "git diff failed");
                return error.GitFailed;
            },
        };
        defer {
            allocator.free(diff_res.stdout);
            allocator.free(diff_res.stderr);
        }
        if (!diff_res.success) {
            agents.setError("git", "git diff failed");
            return error.GitFailed;
        }
        break :blk try parseUnifiedDiff(allocator, diff_res.stdout);
    };
    defer allocator.free(parsed_tracked.files);
    files_total = parsed_tracked.files_total;
    total_lines = parsed_tracked.total_lines;
    truncated = truncated or parsed_tracked.truncated;
    var moved: usize = 0;
    errdefer {
        for (parsed_tracked.files[moved..]) |*item| item.deinit(allocator);
    }
    for (parsed_tracked.files) |item| {
        try files.append(allocator, item);
        moved += 1;
    }

    var status_args: std.ArrayList([]const u8) = .empty;
    defer status_args.deinit(allocator);
    try status_args.appendSlice(allocator, &.{
        "-C",     wt_path,
        "-c",     "core.quotepath=false",
        "-c",     "color.ui=false",
        "status", "--porcelain=v1",
        "-z",     "-uall",
    });
    if (options.file) |file_filter| {
        try status_args.appendSlice(allocator, &.{ "--", file_filter });
    }

    if (gitLimited(allocator, io, status_args.items, max_status_bytes, max_stderr_bytes)) |status_res| {
        defer {
            allocator.free(status_res.stdout);
            allocator.free(status_res.stderr);
        }
        if (status_res.success) {
            var root_dir = std.Io.Dir.cwd().openDir(io, wt_path, .{}) catch null;
            defer if (root_dir) |*dir| dir.close(io);
            var root_real_buf: [std.fs.max_path_bytes]u8 = undefined;
            const root_real: ?[]const u8 = if (root_dir) |dir| blk: {
                const len = dir.realPath(io, &root_real_buf) catch break :blk null;
                break :blk root_real_buf[0..len];
            } else null;

            var entries = std.mem.splitScalar(u8, status_res.stdout, 0);
            while (entries.next()) |entry| {
                if (!std.mem.startsWith(u8, entry, "?? ")) continue;
                const rel_path = entry[3..];
                if (rel_path.len == 0) continue;
                files_total += 1;
                if (files.items.len >= max_diff_files) {
                    truncated = true;
                    continue;
                }
                const dir = root_dir orelse continue;
                const real = root_real orelse continue;
                const remaining = if (total_lines < max_total_lines) max_total_lines - total_lines else 0;
                const built = (try buildUntrackedFile(allocator, io, dir, real, rel_path, remaining)) orelse continue;
                errdefer {
                    var copy = built.file;
                    copy.deinit(allocator);
                }
                try files.append(allocator, built.file);
                total_lines += built.lines_added;
                if (built.truncated) truncated = true;
            }
        }
    } else |err| switch (err) {
        error.StreamTooLong => truncated = true,
        else => {},
    }

    return .{
        .worktree = wt_path,
        .branch = branch,
        .base = base,
        .head = head,
        .files_total = files_total,
        .truncated = truncated,
        .files = try files.toOwnedSlice(allocator),
    };
}

/// Formats and types a single review comment message into an agent pane.
pub fn worktreeComment(allocator: std.mem.Allocator, options: CommentOptions) !CommentResult {
    const message = try formatLineComment(allocator, options.file, options.line, options.removed, options.comment);
    errdefer allocator.free(message);

    var client = try agents.connectDaemon(allocator);
    defer client.deinit();

    var found = agents.findPane(allocator, &client, options.pane) catch |failure| switch (failure) {
        error.NotFound => {
            agents.setError("not_found", "no matching pane");
            return failure;
        },
        error.AmbiguousId => {
            agents.setError("invalid_params", "the pane prefix matches more than one pane");
            return failure;
        },
        error.InvalidId => {
            agents.setError("invalid_params", "a pane ID is 1 to 32 hexadecimal digits");
            return failure;
        },
        else => return failure,
    };
    defer found.deinit(allocator);

    const text_params = try scripting.sendParams(allocator, found.pane_id, .{ .text = message });
    defer allocator.free(text_params);
    const text_reply = try agents.callJson(allocator, &client, .@"pane.send", text_params);
    allocator.free(text_reply);

    const enter = key_mod.parse("Enter") catch return error.InvalidKey;
    const enter_params = try scripting.sendParams(allocator, found.pane_id, .{ .key = enter });
    defer allocator.free(enter_params);
    const enter_reply = try agents.callJson(allocator, &client, .@"pane.send", enter_params);
    allocator.free(enter_reply);

    return .{
        .sent = true,
        .pane_id = try allocator.dupe(u8, found.pane_id),
        .file = try allocator.dupe(u8, options.file),
        .line = options.line,
        .removed = options.removed,
        .message = message,
    };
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

/// CLI entry for `davinci worktree add|list|remove|diff|comment`.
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
    if (std.mem.eql(u8, sub, "diff")) return runDiff(allocator, rest, options);
    if (std.mem.eql(u8, sub, "comment")) return runComment(allocator, rest, options);
    options.err.writeAll("davinci: worktree needs add, list, remove, diff or comment\n") catch {};
    return agents.exit_usage;
}

const OpenMode = enum { split, tab, window };

fn runAdd(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var branch: ?[]const u8 = null;
    var base: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var repo: ?[]const u8 = null;
    var of: ?[]const u8 = null;
    var open: ?OpenMode = null;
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
            open = std.meta.stringToEnum(OpenMode, argv[index]) orelse
                return usage(options.err, "--open must be split, tab or window");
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
        if (open) |mode| switch (mode) {
            .split => spawn_options.direction = "right",
            .tab => spawn_options.tab = true,
            .window => spawn_options.window = true,
        };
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

fn runDiff(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var diff_options: DiffOptions = .{};
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--path")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--path needs a path");
            diff_options.path = argv[index];
        } else if (std.mem.eql(u8, token, "--branch")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--branch needs a branch");
            diff_options.branch = argv[index];
        } else if (std.mem.eql(u8, token, "--repo")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--repo needs a path");
            diff_options.repo = argv[index];
        } else if (std.mem.eql(u8, token, "--of")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--of needs a pane");
            diff_options.of = argv[index];
        } else if (std.mem.eql(u8, token, "--base")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--base needs a revision");
            diff_options.base = argv[index];
        } else if (std.mem.eql(u8, token, "--file")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--file needs a path");
            diff_options.file = argv[index];
        } else {
            return usage(options.err, "unknown option for worktree diff");
        }
    }

    var diff = worktreeDiff(allocator, diff_options) catch return agents.reportCurrentError(options.err);
    defer diff.deinit(allocator);
    if (json) {
        writeJson(options.out, diff) catch return agents.exit_error;
        return agents.exit_ok;
    }
    options.out.print("worktree {s} base {s} files {d}{s}\n", .{
        diff.worktree,
        diff.base,
        diff.files_total,
        if (diff.truncated) " (truncated)" else "",
    }) catch {};
    for (diff.files) |file| {
        if (file.is_binary) {
            options.out.print("{s}\t{s}\t[binary]\n", .{ @tagName(file.status), file.path }) catch {};
            continue;
        }
        options.out.print("{s}\t{s}\t+{d} -{d}{s}\n", .{
            @tagName(file.status),
            file.path,
            file.additions,
            file.deletions,
            if (file.truncated) " (truncated)" else "",
        }) catch {};
        for (file.hunks) |hunk| {
            options.out.print("{s}\n", .{hunk.header}) catch {};
            for (hunk.lines) |line| {
                const marker: u8 = switch (line.kind) {
                    .context => ' ',
                    .add => '+',
                    .delete => '-',
                };
                options.out.print("{c}{s}\n", .{ marker, line.text }) catch {};
            }
        }
    }
    return agents.exit_ok;
}

fn runComment(allocator: std.mem.Allocator, argv: []const []const u8, options: agents.Options) u8 {
    var pane: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var line: ?u32 = null;
    var removed = false;
    var comment: ?[]const u8 = null;
    var json = options.json;
    var index: usize = 0;
    while (index < argv.len) : (index += 1) {
        const token = argv[index];
        if (std.mem.eql(u8, token, "--json")) {
            json = true;
        } else if (std.mem.eql(u8, token, "--removed")) {
            removed = true;
        } else if (std.mem.eql(u8, token, "--pane")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--pane needs a pane");
            pane = argv[index];
        } else if (std.mem.eql(u8, token, "--file")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--file needs a path");
            file = argv[index];
        } else if (std.mem.eql(u8, token, "--line")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--line needs a line number");
            line = std.fmt.parseInt(u32, argv[index], 10) catch return usage(options.err, "--line must be a positive integer");
        } else if (std.mem.eql(u8, token, "--comment")) {
            index += 1;
            if (index >= argv.len) return usage(options.err, "--comment needs text");
            comment = argv[index];
        } else if (std.mem.startsWith(u8, token, "-")) {
            return usage(options.err, "unknown option for worktree comment");
        } else if (comment == null) {
            comment = token;
        } else {
            return usage(options.err, "unexpected argument for worktree comment");
        }
    }
    const target_pane = pane orelse return usage(options.err, "worktree comment needs --pane");
    const target_file = file orelse return usage(options.err, "worktree comment needs --file");
    const target_line = line orelse return usage(options.err, "worktree comment needs --line");
    const comment_text = comment orelse return usage(options.err, "worktree comment needs comment text");

    var result = worktreeComment(allocator, .{
        .pane = target_pane,
        .file = target_file,
        .line = target_line,
        .removed = removed,
        .comment = comment_text,
    }) catch return agents.reportCurrentError(options.err);
    defer result.deinit(allocator);
    if (json) {
        writeJson(options.out, result) catch return agents.exit_error;
    } else {
        options.out.print("sent comment for {s}:{d} to {s}\n", .{ result.file, result.line, result.pane_id }) catch {};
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

fn initTestRepo(allocator: std.mem.Allocator, base: []const u8) ![]u8 {
    const repo = try std.fs.path.join(allocator, &.{ base, "repo" });
    errdefer allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(testing.io, repo);
    try runTestGit(allocator, &.{ "git", "init", "-q", repo });
    try runTestGit(allocator, &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "--allow-empty", "-q", "-m", "init" });
    return repo;
}

fn absolutePathOnce(allocator: std.mem.Allocator, given: []const u8) !void {
    allocator.free(try absolutePath(allocator, testing.io, given));
}

test "absolutePath keeps an absolute path byte for byte and frees everything on failure" {
    const path = try absolutePath(testing.allocator, testing.io, "/tmp//a/../wt/");
    defer testing.allocator.free(path);
    try testing.expectEqualStrings("/tmp//a/../wt/", path);
    agents.configure(testing.io, null);
    try testing.checkAllAllocationFailures(testing.allocator, absolutePathOnce, .{"../sibling"});
    try testing.checkAllAllocationFailures(testing.allocator, absolutePathOnce, .{"/tmp/wt"});
}

test "worktree add takes a relative path from the current directory, not the repository" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base);
    const repo = try initTestRepo(testing.allocator, base);
    defer testing.allocator.free(repo);

    const cwd = try currentDir(testing.allocator, testing.io);
    defer testing.allocator.free(cwd);
    const expected = try std.fs.path.join(testing.allocator, &.{ base, "wt" });
    defer testing.allocator.free(expected);
    const relative = try std.fs.path.relative(testing.allocator, cwd, null, cwd, expected);
    defer testing.allocator.free(relative);
    try testing.expect(!std.fs.path.isAbsolute(relative));

    agents.configure(testing.io, null);
    var added = try worktreeAdd(testing.allocator, .{ .branch = "feat/relative", .path = relative, .repo = repo });
    defer added.deinit(testing.allocator);
    try testing.expectEqualStrings(expected, added.path);

    const top = try topLevel(testing.allocator, testing.io, expected);
    defer testing.allocator.free(top);
    try testing.expectEqualStrings(expected, top);

    const head = try git(testing.allocator, testing.io, &.{ "-C", repo, "rev-parse", "HEAD" });
    defer {
        testing.allocator.free(head.stdout);
        testing.allocator.free(head.stderr);
    }
    const stored = try git(testing.allocator, testing.io, &.{ "-C", repo, "config", "--local", "--get", "branch.feat/relative.davinci-base" });
    defer {
        testing.allocator.free(stored.stdout);
        testing.allocator.free(stored.stderr);
    }
    try testing.expect(stored.success);
    try testing.expectEqualStrings(head.stdout, stored.stdout);
}

test "worktree add refuses an empty path and creates nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base);
    const repo = try initTestRepo(testing.allocator, base);
    defer testing.allocator.free(repo);

    agents.configure(testing.io, null);
    try testing.expectError(error.InvalidPath, worktreeAdd(testing.allocator, .{ .branch = "b1", .path = "", .repo = repo }));
    try testing.expectEqualStrings("invalid_params", agents.lastErrorCode());

    try testing.expect(!try gitOk(testing.allocator, testing.io, &.{ "-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/b1" }));
    const list = try worktreeList(testing.allocator, repo);
    defer freeWorktrees(testing.allocator, list);
    try testing.expectEqual(@as(usize, 1), list.len);
}

test "worktree add rejects a bad --open value before creating anything" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base);
    const repo = try initTestRepo(testing.allocator, base);
    defer testing.allocator.free(repo);

    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(testing.allocator);
    defer err.deinit();
    const code = run(testing.allocator, &.{ "worktree", "add", "b1", "--open", "sideways", "--repo", repo }, .{
        .io = testing.io,
        .out = &out.writer,
        .err = &err.writer,
    });
    try testing.expectEqual(agents.exit_usage, code);
    try testing.expectEqualStrings("davinci: --open must be split, tab or window\n", err.written());
    try testing.expectEqualStrings("", out.written());

    try testing.expect(!try gitOk(testing.allocator, testing.io, &.{ "-C", repo, "show-ref", "--verify", "--quiet", "refs/heads/b1" }));
    const worktrees = try std.fs.path.join(testing.allocator, &.{ base, "repo-worktrees" });
    defer testing.allocator.free(worktrees);
    try testing.expect(!pathExists(testing.io, worktrees));
}

test "formatLineComment sanitizes control chars and rejects invalid inputs" {
    const normal = try formatLineComment(testing.allocator, "src/main.zig", 42, false, "check\nthis\r\tvalue\x07now");
    defer testing.allocator.free(normal);
    try testing.expectEqualStrings("Review comment on src/main.zig:42: check this value now", normal);

    const removed = try formatLineComment(testing.allocator, "dir/my file.swift", 7, true, "why drop this?");
    defer testing.allocator.free(removed);
    try testing.expectEqualStrings("Review comment on dir/my file.swift:7 (removed): why drop this?", removed);

    try testing.expectError(error.InvalidFile, formatLineComment(testing.allocator, "-flag.zig", 1, false, "hi"));
    try testing.expectError(error.InvalidFile, formatLineComment(testing.allocator, "../escape.zig", 1, false, "hi"));
    try testing.expectError(error.InvalidFile, formatLineComment(testing.allocator, "/abs.zig", 1, false, "hi"));
    try testing.expectError(error.InvalidLine, formatLineComment(testing.allocator, "a.zig", 0, false, "hi"));
    try testing.expectError(error.EmptyComment, formatLineComment(testing.allocator, "a.zig", 1, false, " \r\n\t\x1b "));
    try testing.expectError(error.InvalidComment, formatLineComment(testing.allocator, "a.zig", 1, false, "bad\x00byte"));
}

test "worktree diff tracks base, edits, rename, delete, untracked and binary files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base_dir = try tmpDirPath(testing.allocator, &tmp);
    defer testing.allocator.free(base_dir);
    const repo = try std.fs.path.join(testing.allocator, &.{ base_dir, "repo" });
    defer testing.allocator.free(repo);
    try std.Io.Dir.cwd().createDirPath(testing.io, repo);
    try runTestGit(testing.allocator, &.{ "git", "init", "-q", "-b", "main", repo });

    const keep_path = try std.fs.path.join(testing.allocator, &.{ repo, "keep.txt" });
    defer testing.allocator.free(keep_path);
    const old_path = try std.fs.path.join(testing.allocator, &.{ repo, "old.txt" });
    defer testing.allocator.free(old_path);
    const drop_path = try std.fs.path.join(testing.allocator, &.{ repo, "drop.txt" });
    defer testing.allocator.free(drop_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = keep_path, .data = "one\ntwo\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = old_path, .data = "move me\n" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = drop_path, .data = "bye\n" });
    try runTestGit(testing.allocator, &.{ "git", "-C", repo, "add", "." });
    try runTestGit(testing.allocator, &.{ "git", "-C", repo, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "init" });

    agents.configure(testing.io, null);
    const wt = try std.fs.path.join(testing.allocator, &.{ base_dir, "wt" });
    defer testing.allocator.free(wt);
    var added = try worktreeAdd(testing.allocator, .{ .branch = "feat/review", .path = wt, .repo = repo });
    defer added.deinit(testing.allocator);

    var empty = try worktreeDiff(testing.allocator, .{ .path = wt });
    defer empty.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 0), empty.files_total);
    try testing.expectEqual(@as(usize, 0), empty.files.len);
    try testing.expect(!empty.truncated);

    // Committed modification on the branch.
    const wt_keep = try std.fs.path.join(testing.allocator, &.{ wt, "keep.txt" });
    defer testing.allocator.free(wt_keep);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wt_keep, .data = "one\ntwo\nthree\n" });
    try runTestGit(testing.allocator, &.{ "git", "-C", wt, "add", "keep.txt" });
    try runTestGit(testing.allocator, &.{ "git", "-C", wt, "-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-q", "-m", "edit keep" });

    // Staged rename, deleted file, untracked CRLF text and untracked binary.
    try runTestGit(testing.allocator, &.{ "git", "-C", wt, "mv", "old.txt", "new.txt" });
    try runTestGit(testing.allocator, &.{ "git", "-C", wt, "rm", "-q", "drop.txt" });
    const wt_notes = try std.fs.path.join(testing.allocator, &.{ wt, "notes.txt" });
    defer testing.allocator.free(wt_notes);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wt_notes, .data = "alpha\r\nbeta\r\n" });
    const wt_bin = try std.fs.path.join(testing.allocator, &.{ wt, "blob.bin" });
    defer testing.allocator.free(wt_bin);
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = wt_bin, .data = "abc\x00def" });

    var diff = try worktreeDiff(testing.allocator, .{ .branch = "feat/review", .repo = repo });
    defer diff.deinit(testing.allocator);
    try testing.expectEqual(@as(u32, 5), diff.files_total);
    try testing.expect(!diff.truncated);

    var saw_keep = false;
    var saw_rename = false;
    var saw_delete = false;
    var saw_untracked = false;
    var saw_binary = false;
    for (diff.files) |file| {
        if (std.mem.eql(u8, file.path, "keep.txt")) {
            saw_keep = file.status == .modified and file.additions == 1 and file.deletions == 0 and file.hunks.len == 1;
        } else if (std.mem.eql(u8, file.path, "new.txt")) {
            saw_rename = file.status == .renamed and file.old_path != null and std.mem.eql(u8, file.old_path.?, "old.txt");
        } else if (std.mem.eql(u8, file.path, "drop.txt")) {
            saw_delete = file.status == .deleted and file.deletions == 1;
        } else if (std.mem.eql(u8, file.path, "notes.txt")) {
            saw_untracked = file.status == .untracked and !file.is_binary and file.additions == 2 and file.hunks.len == 1 and file.hunks[0].lines[0].new_line == 1 and std.mem.eql(u8, file.hunks[0].lines[0].text, "alpha");
        } else if (std.mem.eql(u8, file.path, "blob.bin")) {
            saw_binary = file.status == .untracked and file.is_binary and file.hunks.len == 0;
        }
    }
    try testing.expect(saw_keep);
    try testing.expect(saw_rename);
    try testing.expect(saw_delete);
    try testing.expect(saw_untracked);
    try testing.expect(saw_binary);

    try testing.expectError(error.InvalidBase, worktreeDiff(testing.allocator, .{ .path = wt, .base = "--stat" }));
    try testing.expectError(error.InvalidFile, worktreeDiff(testing.allocator, .{ .path = wt, .file = "../secret" }));

    var filtered = try worktreeDiff(testing.allocator, .{ .path = wt, .file = "keep.txt" });
    defer filtered.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 1), filtered.files.len);
    try testing.expectEqualStrings("keep.txt", filtered.files[0].path);
}

test "parseUnifiedDiff ignores no-newline markers and caps line length" {
    const long_body: [max_line_bytes + 64]u8 = @splat('x');
    const sample = try std.fmt.allocPrint(
        testing.allocator,
        "diff --git a/a.txt b/a.txt\n" ++
            "--- a/a.txt\n" ++
            "+++ b/a.txt\n" ++
            "@@ -1 +1,2 @@\n" ++
            "-old\n" ++
            "\\ No newline at end of file\n" ++
            "+new\n" ++
            "+{s}\n",
        .{long_body},
    );
    defer testing.allocator.free(sample);
    const parsed = try parseUnifiedDiff(testing.allocator, sample);
    defer {
        for (parsed.files) |*file| file.deinit(testing.allocator);
        testing.allocator.free(parsed.files);
    }
    try testing.expectEqual(@as(u32, 1), parsed.files_total);
    try testing.expect(parsed.truncated);
    try testing.expect(parsed.files[0].truncated);
    try testing.expectEqual(@as(usize, 3), parsed.files[0].hunks[0].lines.len);
    try testing.expectEqual(@as(usize, max_line_bytes), parsed.files[0].hunks[0].lines[2].text.len);
}

test "parseNumstatZ summarizes oversized diffs including renames and binaries" {
    const raw = "10\t2\tsrc/a.zig\x00-\t-\timg.png\x004\t1\t\x00old.zig\x00new.zig\x00";
    const parsed = try parseNumstatZ(testing.allocator, raw);
    defer {
        for (parsed.files) |*file| file.deinit(testing.allocator);
        testing.allocator.free(parsed.files);
    }
    try testing.expect(parsed.truncated);
    try testing.expectEqual(@as(u32, 3), parsed.files_total);
    try testing.expectEqualStrings("src/a.zig", parsed.files[0].path);
    try testing.expectEqual(@as(u32, 10), parsed.files[0].additions);
    try testing.expect(parsed.files[1].is_binary);
    try testing.expectEqual(FileStatus.renamed, parsed.files[2].status);
    try testing.expectEqualStrings("old.zig", parsed.files[2].old_path.?);
    try testing.expectEqualStrings("new.zig", parsed.files[2].path);
}

test "worktreeComment sends one formatted message and Enter" {
    const FakeDaemon = @import("test-server.zig");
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
    agents.configure(testing.io, fake.connector());

    var result = try worktreeComment(testing.allocator, .{
        .pane = "11111111",
        .file = "src/cli/worktree.zig",
        .line = 12,
        .removed = false,
        .comment = "handle\nempty",
    });
    defer result.deinit(testing.allocator);
    try testing.expect(result.sent);
    try testing.expectEqualStrings("Review comment on src/cli/worktree.zig:12: handle empty", result.message);
    try testing.expectEqual(@as(usize, steps.len), script.index);
}

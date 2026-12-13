//! Prepares a login shell from the daemon's account and inherited environment.

const std = @import("std");
const c = std.c;
const spawn_mod = @import("spawn.zig");
const pty = @import("pty.zig");
const launcher = @import("launcher.zig");
const login_session = @import("login-session.zig");
const Allocator = std.mem.Allocator;

pub const Options = struct {
    /// Environment inherited by the daemon at startup. Never take this
    /// vector from a client request.
    inherited_env: []const [:0]const u8,
    pane: []const u8,
    socket: []const u8,
    /// Null starts in the account's home directory.
    cwd: ?[:0]const u8 = null,
    size: pty.Size,
};

const Account = struct {
    name: [:0]const u8,
    home: [:0]const u8,
    shell: [:0]const u8,
};

/// Resolve the daemon user's account and launch its login shell. On a
/// preparation error the PTY has yet to open and diag is untouched.
pub fn spawn(
    gpa: Allocator,
    options: Options,
    diag: ?*pty.Diagnostic,
) (spawn_mod.Error || error{ AccountLookup, AccountNotFound })!spawn_mod.Child {
    return spawnWithLauncher(gpa, null, options, diag);
}

/// Same as `spawn` with an explicit launcher image. Tests use the built
/// davincid binary; production resolves its own image.
pub fn spawnWithLauncher(
    gpa: Allocator,
    launcher_path: ?[*:0]const u8,
    options: Options,
    diag: ?*pty.Diagnostic,
) (spawn_mod.Error || error{ AccountLookup, AccountNotFound })!spawn_mod.Child {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const allocator = arena.allocator();
    const account = try lookupAccount(allocator, c.getuid());
    var prepared = if (loginAvailable())
        try prepare(allocator, account, options)
    else blk: {
        // No login record is possible, but a pane must still open.
        std.log.warn("pty: /usr/bin/login is unavailable; starting the shell directly", .{});
        break :blk try prepareDirect(allocator, account, options);
    };
    // The daemon publishes the shell's last output before it reports exit.
    prepared.hold_slave = true;
    if (launcher_path) |path| return spawn_mod.spawnWithLauncher(gpa, path, prepared, diag);
    return spawn_mod.spawn(gpa, prepared, diag);
}

fn loginAvailable() bool {
    return c.access(login_session.login_path, c.X_OK) == 0;
}

fn lookupAccount(
    allocator: Allocator,
    uid: c.uid_t,
) error{ AccountLookup, AccountNotFound, OutOfMemory }!Account {
    var initial_buffer: [4096]u8 = undefined;
    var buffer: []u8 = &initial_buffer;
    var record: c.passwd = undefined;
    var result: ?*c.passwd = null;

    // Directory Services records can be larger than the common case.
    while (true) {
        const rc = c.getpwuid_r(uid, &record, buffer.ptr, buffer.len, &result);
        if (rc == 0) break;
        if (rc != @backingInt(c.E.RANGE) or buffer.len == 64 * 1024)
            return error.AccountLookup;
        buffer = try allocator.alloc(u8, buffer.len * 2);
    }

    const account = result orelse return error.AccountNotFound;
    const name = account.name orelse return error.AccountLookup;
    const home = account.dir orelse return error.AccountLookup;
    return .{
        .name = try allocator.dupeSentinel(u8, std.mem.span(name), 0),
        .home = try allocator.dupeSentinel(u8, std.mem.span(home), 0),
        .shell = try accountShell(allocator, account.shell),
    };
}

/// passwd(5) assumes the Bourne shell when the record's shell field is empty,
/// so an account without one starts `/bin/sh` rather than a guessed shell.
fn accountShell(allocator: Allocator, shell: ?[*:0]const u8) Allocator.Error![:0]const u8 {
    const value = std.mem.span(shell orelse return "/bin/sh");
    if (value.len == 0) return "/bin/sh";
    return allocator.dupeSentinel(u8, value, 0);
}

/// Start the account shell through `login(1)` so macOS prints its login
/// record, keeps utmpx and reads `.hushlogin`. The launcher runs a supervisor
/// that starts `login` and reports the shell's status, because `login` always
/// exits zero.
///
/// `-l` keeps the requested working directory: `login` would otherwise chdir
/// to the account home. It also leaves argv[0] without a leading hyphen, so
/// the wrapper adds that itself when it starts the shell.
fn prepare(
    allocator: Allocator,
    account: Account,
    options: Options,
) (Allocator.Error || error{InvalidArgument})!spawn_mod.Options {
    var base = try prepareBase(allocator, account, options, .login);
    base.path = null;
    base.rerun_launcher = true;
    return base;
}

/// Start the account shell directly, as before, when `login` is missing.
fn prepareDirect(
    allocator: Allocator,
    account: Account,
    options: Options,
) (Allocator.Error || error{InvalidArgument})!spawn_mod.Options {
    return prepareBase(allocator, account, options, .direct);
}

const Mode = enum { login, direct };

/// All generated strings and vectors live in the caller's arena. Inherited
/// entries are borrowed until the existing launcher encodes the environment.
fn prepareBase(
    allocator: Allocator,
    account: Account,
    options: Options,
    mode: Mode,
) (Allocator.Error || error{InvalidArgument})!spawn_mod.Options {
    const shell_name = std.fs.path.basename(account.shell);
    if (account.shell.len == 0 or account.shell[0] != '/' or shell_name.len == 0 or
        account.home.len == 0 or account.home[0] != '/' or account.name.len == 0 or
        std.mem.indexOfScalar(u8, options.pane, 0) != null or
        std.mem.indexOfScalar(u8, options.socket, 0) != null)
        return error.InvalidArgument;

    const argv = try allocator.alloc([:0]const u8, switch (mode) {
        .direct => 1,
        .login => 5,
    });
    switch (mode) {
        .direct => argv[0] = try allocator.printSentinel("-{s}", .{shell_name}, 0),
        .login => {
            argv[0] = "davincid";
            argv[1] = launcher.argument;
            argv[2] = login_session.supervisor_marker;
            argv[3] = account.name;
            argv[4] = account.shell;
        },
    }

    var env: std.ArrayList([:0]const u8) = .empty;
    // The pane's terminal facts. TERM_PROGRAM_VERSION is omitted because the
    // daemon does not compile the release identity module.
    try env.appendSlice(allocator, &.{
        "TERM=xterm-256color",
        "COLORTERM=truecolor",
        "TERM_PROGRAM=daVinci",
        try envEntry(allocator, "DAVINCI_PANE", options.pane),
        try envEntry(allocator, "DAVINCI_SOCKET", options.socket),
    });
    // Identity comes from the account record, never from the daemon's
    // environment, so a program sees the account it actually runs as.
    try env.appendSlice(allocator, &.{
        try envEntry(allocator, "HOME", account.home),
        try envEntry(allocator, "USER", account.name),
        try envEntry(allocator, "LOGNAME", account.name),
        try envEntry(allocator, "SHELL", account.shell),
        "PATH=" ++ default_path,
    });

    // The user's locale, time zone, temporary directory and SSH agent socket
    // are the only facts a pane takes from the daemon's environment. Anything
    // else, including agent configuration, session ids, secrets and
    // nested-terminal markers, stays with the daemon. An allowlist needs no
    // list of bad names.
    var locale_from_inherited = false;
    for (options.inherited_env) |entry| {
        const end = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        if (end == 0) continue;
        const key = entry[0..end];
        const value = entry[end + 1 ..];
        if (!allowsInherited(key, value)) continue;
        if (localeFromInherited(key)) locale_from_inherited = true;
        try env.append(allocator, entry);
    }
    if (!locale_from_inherited) {
        // A UTF-8 locale is required for correct character width and input;
        // the C locale would miscount and misdecode non-ASCII text.
        try env.append(allocator, "LANG=en_US.UTF-8");
    }
    return .{
        .path = account.shell,
        .argv = argv,
        .env = env.items,
        .cwd = options.cwd orelse account.home,
        .size = options.size,
    };
}

/// launchd's default user path. The login shell's own startup (/etc/zprofile
/// runs path_helper, then the user's rc files) builds the rest, as it does for
/// every login shell on macOS. This is an invariant, not a preference: a
/// daemon started from a shell must not leak that shell's PATH.
pub const default_path = "/usr/bin:/bin:/usr/sbin:/sbin";

/// True when an inherited daemon variable may reach a pane unchanged. The
/// daemon's own auto-start uses the same rule, so its environment is already
/// clean before a pane copies the allowlisted values.
pub fn allowsInherited(key: []const u8, value: []const u8) bool {
    if (value.len == 0) return false;
    if (std.mem.eql(u8, key, "LANG") or std.mem.eql(u8, key, "LC_ALL") or
        std.mem.startsWith(u8, key, "LC_") or std.mem.eql(u8, key, "TZ")) return true;
    // A path that is not absolute cannot name a directory or a socket.
    if (std.mem.eql(u8, key, "TMPDIR") or std.mem.eql(u8, key, "SSH_AUTH_SOCK"))
        return value[0] == '/';
    return false;
}

/// True when the inherited variable already chooses the pane's locale, so the
/// UTF-8 fallback is not needed.
pub fn localeFromInherited(key: []const u8) bool {
    return std.mem.eql(u8, key, "LANG") or std.mem.eql(u8, key, "LC_ALL") or
        std.mem.eql(u8, key, "LC_CTYPE");
}

fn envEntry(allocator: Allocator, key: []const u8, value: []const u8) Allocator.Error![:0]const u8 {
    return allocator.printSentinel("{s}={s}", .{ key, value }, 0);
}

const testing = std.testing;
const test_options: Options = .{
    .inherited_env = &.{},
    .pane = "test-pane",
    .socket = "/tmp/davinci-test.sock",
    .size = .{ .cols = 80, .rows = 24 },
};
const test_account: Account = .{
    .name = "davinci-test",
    .home = "/tmp/davinci-test",
    .shell = "/bin/zsh",
};

test "login shell: start through login with the account and the requested cwd" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var options = test_options;
    options.cwd = "/tmp";
    const launch = try prepare(arena.allocator(), test_account, options);
    try testing.expect(launch.path == null);
    try testing.expect(launch.rerun_launcher);
    try testing.expectEqualStrings("/tmp", launch.cwd.?);
    try testing.expectEqual(@as(usize, 5), launch.argv.len);
    try testing.expectEqualStrings("davincid", launch.argv[0]);
    try testing.expectEqualStrings(launcher.argument, launch.argv[1]);
    try testing.expectEqualStrings(login_session.supervisor_marker, launch.argv[2]);
    try testing.expectEqualStrings("davinci-test", launch.argv[3]);
    try testing.expectEqualStrings("/bin/zsh", launch.argv[4]);

    // A default home keeps the account's directory instead of the process's.
    var no_cwd = test_options;
    no_cwd.cwd = null;
    const home_launch = try prepare(arena.allocator(), test_account, no_cwd);
    try testing.expectEqualStrings("/tmp/davinci-test", home_launch.cwd.?);
}

test "login shell: pass only the allowlisted environment to a pane" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var options = test_options;
    options.inherited_env = &.{
        "OPENCODE_CONFIG_CONTENT=x",
        "XAI_API_KEY=x",
        "TMUX=x",
        "NODE_OPTIONS=x",
        "DYLD_INSERT_LIBRARIES=x",
        "PATH=/tmp/evil:/usr/bin",
        "LANG=fr_FR.UTF-8",
        "LC_CTYPE=UTF-8",
        "TZ=Europe/Paris",
        "TMPDIR=relative",
        "SSH_AUTH_SOCK=/tmp/agent.sock",
        "HOME=/elsewhere",
        "USER=stale",
        "LOGNAME=stale",
        "SHELL=/bin/false",
        "TERM=dumb",
        "COLORTERM=stale",
        "TERM_PROGRAM=other",
        "TERM_PROGRAM_VERSION=stale",
        "DAVINCI_PROFILE=dev",
        "DAVINCI_PANE=stale",
        "DAVINCI_SOCKET=stale",
        "XPC_SERVICE_NAME=daemon",
        "__CF_USER_TEXT_ENCODING=internal",
        "LAUNCHD_SOCKET=internal",
        "LaunchInstanceID=internal",
        "SECURITYSESSIONID=internal",
    };
    const launch = try prepare(arena.allocator(), test_account, options);

    const expected = [_][]const u8{
        "TERM=xterm-256color",
        "COLORTERM=truecolor",
        "TERM_PROGRAM=daVinci",
        "DAVINCI_PANE=test-pane",
        "DAVINCI_SOCKET=/tmp/davinci-test.sock",
        "HOME=/tmp/davinci-test",
        "USER=davinci-test",
        "LOGNAME=davinci-test",
        "SHELL=/bin/zsh",
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG=fr_FR.UTF-8",
        "LC_CTYPE=UTF-8",
        "TZ=Europe/Paris",
        "SSH_AUTH_SOCK=/tmp/agent.sock",
    };
    try testing.expectEqual(expected.len, launch.env.len);
    for (expected, launch.env) |entry, actual| try testing.expectEqualStrings(entry, actual);
}

test "login shell: pass an absolute TMPDIR and drop a relative SSH agent socket" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var options = test_options;
    options.inherited_env = &.{
        "TMPDIR=/tmp/pane-tmp/",
        "SSH_AUTH_SOCK=agent.sock",
        "TZ=UTC",
    };
    const launch = try prepare(arena.allocator(), test_account, options);

    const expected = [_][]const u8{
        "TERM=xterm-256color",
        "COLORTERM=truecolor",
        "TERM_PROGRAM=daVinci",
        "DAVINCI_PANE=test-pane",
        "DAVINCI_SOCKET=/tmp/davinci-test.sock",
        "HOME=/tmp/davinci-test",
        "USER=davinci-test",
        "LOGNAME=davinci-test",
        "SHELL=/bin/zsh",
        "PATH=/usr/bin:/bin:/usr/sbin:/sbin",
        "TMPDIR=/tmp/pane-tmp/",
        "TZ=UTC",
        "LANG=en_US.UTF-8",
    };
    try testing.expectEqual(expected.len, launch.env.len);
    for (expected, launch.env) |entry, actual| try testing.expectEqualStrings(entry, actual);
}

test "login shell: fall back to a UTF-8 locale only when none arrived" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var empty = test_options;
    empty.inherited_env = &.{};
    const fallback = try prepare(arena.allocator(), test_account, empty);
    try testing.expect(hasEnv(fallback.env, "LANG=en_US.UTF-8"));

    // Any of the three locale variables already selects the locale.
    for ([_][:0]const u8{ "LANG=C.UTF-8", "LC_ALL=C.UTF-8", "LC_CTYPE=UTF-8" }) |entry| {
        var options = test_options;
        options.inherited_env = &.{entry};
        const launch = try prepare(arena.allocator(), test_account, options);
        try testing.expect(!hasEnv(launch.env, "LANG=en_US.UTF-8"));
        if (!std.mem.eql(u8, entry, "LANG=C.UTF-8")) {
            try testing.expect(hasEnv(launch.env, entry));
        }
    }

    // An empty value is not a locale and does not suppress the fallback.
    var blank = test_options;
    blank.inherited_env = &.{ "LANG=", "LC_ALL=", "LC_CTYPE=" };
    const launch = try prepare(arena.allocator(), test_account, blank);
    try testing.expect(hasEnv(launch.env, "LANG=en_US.UTF-8"));
    for (launch.env) |entry| {
        try testing.expect(!std.mem.eql(u8, entry, "LANG="));
        try testing.expect(!std.mem.eql(u8, entry, "LC_ALL="));
        try testing.expect(!std.mem.eql(u8, entry, "LC_CTYPE="));
    }
}

fn hasEnv(env: []const [:0]const u8, entry: []const u8) bool {
    for (env) |actual| {
        if (std.mem.eql(u8, actual, entry)) return true;
    }
    return false;
}

test "login shell: an account record without a shell starts /bin/sh" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    try testing.expectEqualStrings("/bin/sh", try accountShell(allocator, null));
    try testing.expectEqualStrings("/bin/sh", try accountShell(allocator, ""));
    try testing.expectEqualStrings("/bin/zsh", try accountShell(allocator, "/bin/zsh"));

    var account = test_account;
    account.shell = try accountShell(allocator, null);
    const launch = try prepare(allocator, account, test_options);
    try testing.expectEqualStrings("/bin/sh", launch.argv[4]);
    try testing.expect(hasEnv(launch.env, "SHELL=/bin/sh"));

    const direct = try prepareDirect(allocator, account, test_options);
    try testing.expectEqualStrings("/bin/sh", direct.path.?);
    try testing.expectEqualStrings("-sh", direct.argv[0]);
    try testing.expect(hasEnv(direct.env, "SHELL=/bin/sh"));
}

test "login shell: the account shell is copied out of the record" {
    var record = "/bin/zsh".*;
    const shell = try accountShell(testing.allocator, &record);
    defer testing.allocator.free(shell);
    record[5] = 'X';
    try testing.expectEqualStrings("/bin/zsh", shell);
}

test "login shell: the fallback starts the shell directly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const launch = try prepareDirect(arena.allocator(), test_account, test_options);
    try testing.expectEqualStrings("/bin/zsh", launch.path.?);
    try testing.expect(!launch.rerun_launcher);
    try testing.expectEqual(@as(usize, 1), launch.argv.len);
    try testing.expectEqualStrings("-zsh", launch.argv[0]);
    try testing.expectEqualStrings("/tmp/davinci-test", launch.cwd.?);
}

test "login shell: no quiet flag is ever passed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const launch = try prepare(arena.allocator(), test_account, test_options);
    for (launch.argv) |argument| try testing.expectEqual(std.mem.indexOf(u8, argument, "-q"), null);
}

test "login shell: reject invalid account paths and embedded terminators" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var account = test_account;
    account.shell = "zsh";
    try testing.expectError(error.InvalidArgument, prepare(arena.allocator(), account, test_options));
    try testing.expectError(error.InvalidArgument, prepareDirect(arena.allocator(), account, test_options));

    var options = test_options;
    options.socket = "/tmp/socket\x00suffix";
    try testing.expectError(error.InvalidArgument, prepare(arena.allocator(), test_account, options));
}

test "login shell: preparation frees allocations on failure" {
    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = try prepare(arena.allocator(), test_account, test_options);
        }
    }.run, .{});

    try testing.checkAllAllocationFailures(testing.allocator, struct {
        fn run(gpa: Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(gpa);
            defer arena.deinit();
            _ = try prepareDirect(arena.allocator(), test_account, test_options);
        }
    }.run, .{});
}

test "login shell: current account resolves to a spawn request" {
    var options = test_options;
    // Fail at the chdir action, before running any of the account's scripts.
    options.cwd = "/dev/null";
    var diag: pty.Diagnostic = undefined;
    try testing.expectError(error.Spawn, spawn(testing.allocator, options, &diag));
    try testing.expectEqual(pty.Step.spawn, diag.step);
    try testing.expectEqual(c.E.NOTDIR, diag.errno);
}

test "login shell: zsh uses login startup and gets PATH and UTF-8 in a PTY" {
    try checkShell("/bin/zsh", ".zprofile",
        \\[[ -o login && -o interactive ]] && command -v stty >/dev/null &&
        \\  locale charmap | grep -qx UTF-8
        \\exit $?
    , null, &.{});
}

test "login shell: bash uses login startup and gets PATH and UTF-8 in a PTY" {
    try checkShell("/bin/bash", ".bash_profile",
        \\shopt -q login_shell && [[ $- == *i* ]] && command -v stty >/dev/null &&
        \\  locale charmap | grep -qx UTF-8
        \\exit $?
    , null, &.{});
}

test "login shell: fish uses login startup and gets PATH and UTF-8 in a PTY" {
    // Fish is optional on macOS. The verification host can supply an isolated
    // upstream executable by absolute path.
    const executable = c.getenv("DAVINCI_TEST_FISH") orelse return error.SkipZigTest;
    // Fish ignores exit during config.fish. Run the assertions immediately
    // after startup and require the marker set by the isolated config.
    try checkShell(std.mem.span(executable), ".config/fish/config.fish", "set -g davinci_test_started 1\n",
        \\test "$davinci_test_started" = 1; and status is-login; and status is-interactive
        \\and command -q stty; and locale charmap | grep -qx UTF-8
    , &.{});
}

test "login shell: a leaked daemon variable never reaches a real shell" {
    try checkShellOutput("/bin/zsh", ".zprofile",
        \\for name in LEAK_PROBE OPENCODE_CONFIG_CONTENT TMUX NODE_OPTIONS; do
        \\  eval "value=\${$name+x}"
        \\  if [ -n "$value" ]; then echo "$name=set"; else echo "$name=unset"; fi
        \\done
        \\case ":$PATH:" in *:/tmp/evil:*) echo PATH_EVIL=yes;; *) echo PATH_EVIL=no;; esac
        \\exit 0
    , &.{
        "LEAK_PROBE=1",
        "OPENCODE_CONFIG_CONTENT=x",
        "TMUX=x",
        "NODE_OPTIONS=x",
        "PATH=/tmp/evil:/usr/bin",
    }, &.{ "LEAK_PROBE=unset", "OPENCODE_CONFIG_CONTENT=unset", "TMUX=unset", "NODE_OPTIONS=unset", "PATH_EVIL=no" });
}

fn checkShell(shell: [:0]const u8, profile: []const u8, contents: []const u8, command: ?[:0]const u8, inherited: []const [:0]const u8) !void {
    const harness = @import("spawn-test.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    if (std.fs.path.dirname(profile)) |dir| try tmp.dir.createDirPath(testing.io, dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = profile, .data = contents });
    var path_buffer: [c.PATH_MAX]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buffer);

    var output: [4096]u8 = undefined;
    const run = try runShell(harness, shell, path_buffer[0..path_len], command, inherited, &output);
    try harness.expectExitedZero(run.status);
}

/// Runs an interactive shell with a script and checks the expected lines. The
/// script runs inside the shell, so this covers a real login shell with a
/// clean environment and never reads a value back into the test log.
fn checkShellOutput(
    shell: [:0]const u8,
    profile: []const u8,
    script: [:0]const u8,
    inherited: []const [:0]const u8,
    expected: []const []const u8,
) !void {
    const harness = @import("spawn-test.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    if (std.fs.path.dirname(profile)) |dir| try tmp.dir.createDirPath(testing.io, dir);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = profile, .data = "" });
    var path_buffer: [c.PATH_MAX]u8 = undefined;
    const path_len = try tmp.dir.realPath(testing.io, &path_buffer);

    var output: [4096]u8 = undefined;
    const run = try runShell(harness, shell, path_buffer[0..path_len], script, inherited, &output);
    try harness.expectExitedZero(run.status);
    for (expected) |line| {
        if (std.mem.indexOf(u8, run.output, line) == null) {
            std.debug.print("login shell: missing {s}\n", .{line});
            return error.MissingOutput;
        }
    }
}

const ShellRun = struct { status: u32, output: []const u8 };

fn runShell(
    harness: type,
    shell: [:0]const u8,
    home_dir: []const u8,
    command: ?[:0]const u8,
    inherited: []const [:0]const u8,
    output: []u8,
) !ShellRun {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const home = try allocator.dupeSentinel(u8, home_dir, 0);
    var options = try prepareDirect(allocator, .{ .name = test_account.name, .home = home, .shell = shell }, .{
        .inherited_env = inherited,
        .pane = test_options.pane,
        .socket = test_options.socket,
        .size = test_options.size,
    });
    var argv: [4][:0]const u8 = undefined;
    if (command) |script| {
        argv = .{ options.argv[0], "-i", "-c", script };
        options.argv = &argv;
    }
    const run = try harness.runToExit(options, output);
    return .{ .status = run.status, .output = run.output };
}

// ------------------------------------------------------------ login session

const LastLog = extern struct {
    tv: c.timeval,
    line: [32]u8,
    host: [256]u8,
};

extern "c" fn getlastlogxbyname(name: [*:0]const u8, entry: *LastLog) ?*LastLog;

const Session = struct {
    status: u32,
    output: []u8,
};

/// Starts a real login session for the account and drives it with `commands`.
fn runSession(
    allocator: Allocator,
    cwd: ?[:0]const u8,
    env: []const [:0]const u8,
    commands: []const u8,
    buffer: []u8,
) !Session {
    const harness = @import("spawn-test.zig");
    const test_launcher: [:0]const u8 = @import("pty_test_options").launcher_path ++ "";
    var child = try spawnWithLauncher(allocator, test_launcher.ptr, .{
        .inherited_env = env,
        .pane = "login-test-pane",
        .socket = "/tmp/davinci-login-test.sock",
        .cwd = cwd,
        .size = test_options.size,
    }, null);
    defer child.pty.close();
    defer if (child.slave) |slave| {
        _ = c.close(slave);
    };

    var input: [1024]u8 = undefined;
    const length = @min(commands.len, input.len - 1);
    @memcpy(input[0..length], commands[0..length]);
    // A multiline Zig literal has no newline after its last line.
    input[length] = '\n';
    var written: usize = 0;
    while (written < length + 1) {
        const n = c.write(child.pty.master, input[written..].ptr, length + 1 - written);
        if (n < 0) {
            if (c.errno(n) == .INTR) continue;
            return error.Write;
        }
        if (n == 0) return error.Write;
        written += @intCast(n);
    }

    const output = harness.readAll(child.pty.master, buffer) catch |err| {
        _ = c.kill(child.pid, .KILL);
        _ = harness.reapWithin(child.pid);
        return err;
    };
    const status = harness.reapWithin(child.pid) orelse return error.Timeout;
    return .{ .status = status, .output = output };
}

fn loginShellIntegration(comptime commands: []const u8, expect_status: u8) !void {
    if (!loginAvailable()) {
        std.debug.print("login shell: /usr/bin/login is unavailable\n", .{});
        return error.SkipZigTest;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const account = try lookupAccount(allocator, c.getuid());
    const name = std.fs.path.basename(account.shell);
    if (!std.mem.eql(u8, name, "zsh")) {
        std.debug.print("login shell: the account shell is not zsh; the integration test needs a quiet shell\n", .{});
        return error.SkipZigTest;
    }

    var home_buffer: [c.PATH_MAX:0]u8 = undefined;
    const hush = std.fmt.bufPrintSentinel(home_buffer[0..home_buffer.len], "{s}/.hushlogin", .{account.home}, 0) catch
        return error.PathTooLong;
    if (c.access(hush.ptr, c.F_OK) == 0) {
        std.debug.print("login shell: the account home has .hushlogin\n", .{});
        return error.SkipZigTest;
    }

    // A pane no longer receives ZDOTDIR from the daemon, so this test runs the
    // account's own zsh startup. Skip when the account has one, so the test
    // never executes the owner's configuration from a test run.
    if (accountHasStartupFile(account.home))
        return error.SkipZigTest;

    var cwd_tmp = testing.tmpDir(.{});
    defer cwd_tmp.cleanup();
    var cwd_buffer: [c.PATH_MAX]u8 = undefined;
    const cwd_len = try cwd_tmp.dir.realPath(testing.io, &cwd_buffer);
    const cwd = try allocator.dupeSentinel(u8, cwd_buffer[0..cwd_len], 0);

    const env = [_][:0]const u8{
        "LANG=en_US.UTF-8",
        "LEAK_PROBE=1",
        "OPENCODE_CONFIG_CONTENT=x",
        "TMUX=x",
        "PATH=/tmp/evil:/usr/bin",
    };

    // A fresh account has no last-login entry and a refused login never
    // writes one. Warm up once, then require the record before asserting the
    // banner. This never turns a refusal into a pass.
    var buffer: [16 * 1024]u8 = undefined;
    const warm = try runSession(allocator, cwd, &env, "exit 0\n", &buffer);
    if (!c.W.IFEXITED(warm.status) or c.W.EXITSTATUS(warm.status) != 0) {
        std.debug.print("login shell: login(1) refused the session; skipping\n", .{});
        return error.SkipZigTest;
    }
    var lastlog: LastLog = undefined;
    if (getlastlogxbyname(account.name.ptr, &lastlog) == null or lastlog.line[0] == 0) {
        std.debug.print("login shell: login(1) wrote no last-login record; skipping\n", .{});
        return error.SkipZigTest;
    }

    const session = try runSession(allocator, cwd, &env, commands, &buffer);
    try testing.expect(c.W.IFEXITED(session.status));
    try testing.expectEqual(expect_status, c.W.EXITSTATUS(session.status));
    try testing.expect(std.mem.indexOf(u8, session.output, "Last login:") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "PANE=login-test-pane") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "SOCKET=/tmp/davinci-login-test.sock") != null);
    // The shell prints only set/unset, never a value.
    try testing.expect(std.mem.indexOf(u8, session.output, "LEAK_PROBE=unset") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "OPENCODE_CONFIG_CONTENT=unset") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "TMUX=unset") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "PATH_EVIL=no") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "TERM=xterm-256color") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "COLORTERM=truecolor") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "TERM_PROGRAM=daVinci") != null);
    try testing.expect(std.mem.indexOf(u8, session.output, "LOGIN=yes") != null);
    // The shell echoes the typed command first, which also contains "PWD=".
    const pwd_marker = "\nPWD=";
    if (std.mem.indexOf(u8, session.output, pwd_marker)) |start| {
        const actual = std.mem.sliceTo(session.output[start + pwd_marker.len ..], '\n');
        try testing.expectEqualStrings(cwd, actual);
    } else return error.MissingCwd;
}

fn accountHasStartupFile(home: []const u8) bool {
    var buffer: [c.PATH_MAX:0]u8 = undefined;
    for ([_][]const u8{ ".zshenv", ".zprofile", ".zshrc", ".zlogin" }) |name| {
        const path = std.fmt.bufPrintSentinel(buffer[0..buffer.len], "{s}/{s}", .{ home, name }, 0) catch
            return true;
        if (c.access(path.ptr, c.F_OK) == 0) {
            std.debug.print("login shell: the account home has zsh startup files; skipping\n", .{});
            return true;
        }
    }
    return false;
}

test "login shell: a default pane prints the login record, keeps the cwd and exits with the shell status" {
    try loginShellIntegration(
        \\echo PANE=$DAVINCI_PANE
        \\echo SOCKET=$DAVINCI_SOCKET
        \\for name in LEAK_PROBE OPENCODE_CONFIG_CONTENT TMUX; do
        \\  if printenv "$name" >/dev/null; then echo "$name=set"; else echo "$name=unset"; fi
        \\done
        \\case ":$PATH:" in *:/tmp/evil:*) echo PATH_EVIL=yes;; *) echo PATH_EVIL=no;; esac
        \\echo TERM=$TERM
        \\echo COLORTERM=$COLORTERM
        \\echo TERM_PROGRAM=$TERM_PROGRAM
        \\[[ -o login ]] && echo LOGIN=yes || echo LOGIN=no
        \\echo PWD=$(pwd -P)
        \\exit 7
    , 7);
}

test "login shell: .hushlogin suppresses the login record" {
    if (!loginAvailable()) {
        std.debug.print("login shell: /usr/bin/login is unavailable\n", .{});
        return error.SkipZigTest;
    }
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const account = try lookupAccount(allocator, c.getuid());
    var hush_buffer: [c.PATH_MAX:0]u8 = undefined;
    const hush = std.fmt.bufPrintSentinel(hush_buffer[0..hush_buffer.len], "{s}/.hushlogin", .{account.home}, 0) catch
        return error.PathTooLong;
    if (c.access(hush.ptr, c.F_OK) != 0) {
        // login(1) reads .hushlogin from the passwd home, not $HOME. Writing
        // the owner's home from a test would change their machine, so this
        // case only runs where the account already has the file.
        std.debug.print("login shell: the account home has no .hushlogin; not creating one\n", .{});
        return error.SkipZigTest;
    }
    var buffer: [8 * 1024]u8 = undefined;
    const session = try runSession(allocator, null, &.{}, "exit 0\n", &buffer);
    try testing.expect(std.mem.indexOf(u8, session.output, "Last login:") == null);
}

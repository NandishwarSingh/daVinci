//! One-screen help text (`davinci help`).

const std = @import("std");

pub const text =
    \\daVinci controls sessions that keep running in the background.
    \\
    \\Usage: davinci [--json] [--on <host>] <command> [options]
    \\Commands:
    \\  new                 Create a window, tab and terminal pane (--count, --direction, --command)
    \\  ls                  List windows, tabs and panes
    \\  attach <pane>       Attach to a pane (detach: Ctrl-\\ then d)
    \\  split <pane> [dir]  Split a pane (right, down, left, up; --count, --cwd, --command)
    \\  close <id>          Close a pane (--tab, --window)
    \\  undo [id]           Restore the most recent close
    \\  open <url>          Open a browser pane
    \\  send <pane> <text>  Send text, or a key with --key
    \\  read <pane>         Read screen text (--history, --limit)
    \\  wait <pane>         Wait for --exit, --text or --prompt
    \\  run --on <hosts> -- Run a command on named machines
    \\  status              Show the daemon and layout revision
    \\  stop                Stop the daemon and all sessions
    \\  doctor              Check the app's privacy identity and descriptions
    \\  version             Show the release version and build
    \\  agents              tab, window, state, actions, config, mcp, agent, worktree, setup (davinci help agents)
    \\  help                Show this help
    \\DAVINCI_SOCKET (when non-empty) selects the daemon socket, including auto-start.
    \\IDs accept a short hexadecimal prefix. Options:
    \\  --json              Machine-readable output
    \\  --title/--tab-title/--cwd new, open: titles and pane directory
    \\  --key <key>/--timeout <ms> send Enter, C-c; wait 30000
    \\  --on <hosts>        run: comma-separated targets (--here, --jobs)
    \\  --app/--bundle [path] doctor: app to inspect; diagnostic archive
    \\Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 timeout
;

pub fn write(writer: *std.Io.Writer) !void {
    try writer.writeAll(text);
}

pub const agents_text =
    \\daVinci agent commands.
    \\
    \\Usage: davinci <command> [options]
    \\Commands:
    \\  state [--json]                          what is open and focused
    \\  actions [--group g] [--query q] [--json]
    \\                                          every action and whether it can run now
    \\  action <id> [--pane p] [k=v ...]        run one action
    \\  config schema|get [key]|set <key> <value>|undo [--json]
    \\                                          settings as data
    \\  tab list|new|close <id>|select <id>|rename <id> <name>|move <id> <index>
    \\        [--pane p] [--window w] [--index n] [--title t] [--cwd dir]
    \\        [--command c] [--count n] [--direction d]
    \\                                          tabs, also spelled session
    \\  window list|new|close <id>|select <id>|rename <id> <name>
    \\                                          the app's windows
    \\  mcp [--json]                            an MCP server over stdio
    \\  agent spawn <name|--cmd c> [--task t] [--split right|down|left|up]
    \\        [--of pane] [--tab|--window] [--cwd dir] [--title t]
    \\        [--worktree branch [--base ref]]
    \\  agent send <pane> <text> [--wait] [--quiet ms] [--timeout ms]
    \\  agent list
    \\                                          run other agents in panes and talk to them
    \\  worktree add <branch> [--base ref] [--path dir]
    \\        [--open split|tab|window] [--agent name [--task t]]
    \\  worktree list [--json]
    \\  worktree remove <path|branch> [--force]
    \\                                          git worktrees, each opened in a pane
    \\                                          a relative --path is from the current directory
    \\  setup claude|codex|opencode [--apply] [--force]
    \\                                          add daVinci's MCP server and skill to a harness
    \\  machine list|add <host>|remove <host>|connect <host>|disconnect <host>
    \\        |open <host> [--window|--tab|--pane] [--count n] [--direction d]
    \\        [--cwd dir] [--command c] [--title t]
    \\                                          SSH machines and their panes
    \\
    \\Options:
    \\  --json                                  Machine-readable output
    \\Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 timeout
;

pub fn writeAgents(writer: *std.Io.Writer) !void {
    try writer.writeAll(agents_text);
}

test "agents help lists the new commands" {
    for ([_][]const u8{
        "state",    "actions", "action",  "config", "mcp",     "agent",
        "worktree", "setup",   "machine", "tab",    "session", "window",
    }) |name| {
        try std.testing.expect(std.mem.indexOf(u8, agents_text, name) != null);
    }
}

test "help stays one screen" {
    const lines = std.mem.count(u8, text, "\n");
    try std.testing.expect(lines <= 28);
    try std.testing.expect(std.mem.indexOf(u8, text, "davinci") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "DAVINCI_SOCKET") != null);
}

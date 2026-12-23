---
name: davinci
description: Use this skill inside daVinci (TERM_PROGRAM=daVinci or DAVINCI_PANE is set) for any request about panes, splits, tabs, windows, layouts, sessions, settings, themes, fonts, SSH or remote machines, browser panes, worktrees or other agents. The person's terminal is daVinci, so another terminal's or multiplexer's CLI or skill cannot see these panes and must not be used here. Use daVinci's MCP server, the davinci CLI or the app endpoint instead.
---

# daVinci

daVinci is a macOS terminal multiplexer. Its MCP server, `davinci` CLI and app
endpoint expose the same actions, panes, sessions and settings. Inside a pane
`TERM_PROGRAM=daVinci`, `DAVINCI_PANE` is your own pane ID, `DAVINCI_SOCKET`
is the daemon socket and `DAVINCI_CLI` is the CLI inside the app bundle.

## Discover, then act

The lists below are a map, not a frozen contract. Before acting, discover what
this daVinci can do right now:

- MCP: call `tools/list` and `davinci_actions` (optionally with `group` or
  `query`).
- CLI: run `davinci help agents` and `davinci actions --json`.
- Then act through `davinci_do`, `davinci_pane`, `davinci_send` or the
  matching CLI command. Read `davinci_state` before acting and again after.

The recipes write `dv="${DAVINCI_CLI:-davinci}"` so they work in any pane,
including one whose shell profile rebuilt `PATH`.

## Quick rules

- Prefer the daVinci MCP tools. Use the `davinci` CLI when MCP is not configured.
- You are running in a pane: `DAVINCI_PANE` is your own pane ID.
- Call `davinci_state` before acting, and read it again after changes.
- `davinci_pane` with `op: "split"` and no pane splits your own pane; `davinci_open` opens beside you.
- Never type into a pane you did not create without the person's go-ahead.
- Check a pane's program before sending input (`davinci_state` or `davinci pane info`).
- Message another agent with `davinci_agent_message`; it prefixes `[from name pane]`.
- Prefer a worktree for helper agents (`davinci_worktree` or `--worktree`).
- Close only what you opened. Branches and dirty worktrees are never deleted silently.
- Every action is visible to the person. Say what you are about to do in one line.

## Recipes

### Open N panes

MCP: `davinci_pane` with `{"op": "new", "count": 10}` opens ten panes in one
call and returns every new pane ID. Use `{"op": "split", "count": 4}` when
they should tile beside the current pane.

CLI:

```sh
dv="${DAVINCI_CLI:-davinci}"
for i in $(seq 1 10); do "$dv" split "$DAVINCI_PANE" right; done
```

### Split and run tests

MCP: `davinci_pane` with `{"op": "split"}`, then `davinci_send` with
`{"pane": "<new pane>", "text": "make test", "submit": true}`.

CLI:

```sh
dv="${DAVINCI_CLI:-davinci}"
"$dv" split "$DAVINCI_PANE" right
"$dv" send <new-pane> "make test" --key Enter
"$dv" wait <new-pane> --exit
"$dv" read <new-pane> --history
```

### Open a dev server page beside you

MCP: `davinci_open` with `{"url": "http://localhost:3000"}`.

CLI:

```sh
"${DAVINCI_CLI:-davinci}" open http://localhost:3000
```

`open` puts the browser pane beside `DAVINCI_PANE` when it is set.

### Change a setting

MCP: `davinci_settings` with `{"op": "schema"}`, then
`{"op": "set", "key": "pane.spacing", "value": "compact"}`. The app applies
the change live; `{"op": "undo"}` restores the previous value.

CLI:

```sh
dv="${DAVINCI_CLI:-davinci}"
"$dv" config schema
"$dv" config get pane.spacing
"$dv" config set pane.spacing compact
"$dv" config undo
```

### Spawn a helper agent in a worktree and wait for its answer

MCP: `davinci_agent_spawn` with `{"agent": "codex", "task": "add tests",
"worktree": {"branch": "feat/parser-tests"}}`, then `davinci_agent_message`
with `{"pane": "<new pane>", "text": "status?", "wait": true}`.

CLI:

```sh
dv="${DAVINCI_CLI:-davinci}"
"$dv" agent spawn codex --task "add tests for the parser" --split right --worktree feat/parser-tests
"$dv" agent send <new-pane> "status?" --wait
"$dv" agent list
```

### Review another agent's diff

```sh
dv="${DAVINCI_CLI:-davinci}"
"$dv" read <pane> --history --limit 4000
"$dv" worktree list
git -C <worktree-path> diff
```

### Hand off between agents

Messages are typed input, prefixed with the sender:

```text
[from claude 1a2b3c4d] the parser tests pass; please review the diff
```

Send with `davinci agent send <pane> "<text>" --wait`, or
`davinci_agent_message` from MCP. Reply the same way. A reply marked
`timed_out` (exit 4) may be cut short: read the pane before relying on it.

### Clean up worktrees

```sh
dv="${DAVINCI_CLI:-davinci}"
"$dv" worktree list
"$dv" worktree remove <branch-or-path>
"$dv" worktree remove <branch-or-path> --force
```

A dirty worktree is refused without `--force`. Branches are never deleted.

## Command and tool reference

<!-- BEGIN davinci reference -->
### CLI

```text
daVinci agent commands.

Usage: davinci <command> [options]
Commands:
  state [--json]                          what is open and focused
  actions [--group g] [--query q] [--json]
                                          every action and whether it can run now
  action <id> [--pane p] [k=v ...]        run one action
  config schema|get [key]|set <key> <value>|undo [--json]
                                          settings as data
  mcp [--json]                            an MCP server over stdio
  agent spawn <name|--cmd c> [--task t] [--split right|down|left|up]
        [--of pane] [--tab|--window] [--cwd dir] [--title t]
        [--worktree branch [--base ref]]
  agent send <pane> <text> [--wait] [--quiet ms] [--timeout ms]
  agent list
                                          run other agents in panes and talk to them
  worktree add <branch> [--base ref] [--path dir]
        [--open split|tab|window] [--agent name [--task t]]
  worktree list [--json]
  worktree remove <path|branch> [--force]
                                          git worktrees, each opened in a pane
  setup claude|codex|opencode [--apply] [--force]
                                          add daVinci's MCP server and skill to a harness
  brain --provider codex                  the Ask brain relay (started by the app)
  ask stats [--json]                      Ask timing statistics

Options:
  --json                                  Machine-readable output
Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 timeout
```

### MCP tools

| Tool | Does |
|---|---|
| `davinci_state` | The window tree, panes, programs, focus and UI state |
| `davinci_actions` | List actions, with whether each can run now |
| `davinci_do` | Run an action exactly as its menu item does |
| `davinci_settings` | Settings as data: schema, get, set or undo |
| `davinci_pane` | The pane model: new, split, close, focus or undo |
| `davinci_send` | Terminal input; submit adds Enter |
| `davinci_read` | Terminal text from the screen or history |
| `davinci_wait` | Wait for a prompt, text, exit or quiet output |
| `davinci_open` | Open a browser pane |
| `davinci_agent_spawn` | Start an agent in a pane, optionally in a new worktree |
| `davinci_agent_message` | Type a message to another agent and optionally return its reply |
| `davinci_agents` | The agents running in panes |
| `davinci_worktree` | Git worktrees: add, list or remove |
| `davinci_find` | Find text in a pane |
| `davinci_image` | A pane rendered as an image |
<!-- END davinci reference -->

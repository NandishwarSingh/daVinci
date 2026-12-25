# Agents

daVinci is built so that an agent can do everything a person can do in it. Every action, setting and piece of state a person can reach in daVinci is available as data and as a call: through a local API, the `davinci` CLI and an MCP server.

Ask daVinci and whole-Mac control are withdrawn for now ([D104](decisions.md)); this page covers agent control ([P19](phases.md#p19--agent-control)).

The design follows [architecture](architecture.md) and the rules in [AGENTS.md](../AGENTS.md). Where a rule constrains it, this page says which. The build plan, with every task, owner and interface, is [the agent-native push](agent-native-push.md); agent control ships as a preview ([D88](decisions.md)).

## Principles

1. **One action path.**
   - Menus, shortcuts, ⌘K, the CLI and MCP call the same named actions.
   - Nothing is agent-only and nothing is person-only. A control a person can use without an agent path is a bug ([parity](#parity)).
2. **State, not pixels.**
   - Agents read the window tree, panes, programs, settings and UI state as structured data. Reading data is faster and cheaper than screenshots, and more exact.
   - A pane image is available for the few questions that are only visual.
3. **Derived, not listed.**
   - The action list, the settings schema, the MCP tools and the CLI help are generated from the registries in code: `ShortcutAction`, the config keys `ConfigLoader` accepts, `SettingsControl`, and the control methods.
   - There's no hand-written catalogue to drift from the app.
4. **Every mistake is cheap.**
   - Agent actions use the same undo as a person's: close is undoable for 30 seconds, and a setting change restores its previous value.
   - What can't be undone needs a person ([Consent](#consent-and-safety)).
5. **Untrusted text stays untrusted.**
   - Terminal output, web pages, remote daemons and model output are untrusted (rule 8).
   - Text an agent reads never grants it anything.
6. **Local only.**
   - Every endpoint is a Unix socket owned by the person's account, and MCP runs over stdio.
   - The daemon gains no network listener and links no scripting runtime (rule 7).

## Agent control

### What owns what

The [ownership table](architecture.md#ownership) decides where each call is served.

| State | Owner | How an agent reaches it |
|---|---|---|
| Windows, tabs, splits, panes, titles, browser URLs | daemon | existing [control methods](protocol.md#initial-methods): `window.*`, `tab.*`, `pane.*`, `browser.navigate`, `server.status` |
| Terminal input and text | daemon | `pane.send`, `pane.read`, `pane.wait`, `pane.info` |
| What runs in a pane | daemon | `pane.info` (program, path, directory, title, progress) |
| Model changes | daemon | `model.subscribe` (later; agents poll `window.list` revisions in the preview) |
| Named actions: menus, shortcuts, ⌘K | app | `actions.list`, `actions.invoke` on the app endpoint |
| Settings | the config file, applied live by the app | `config.schema`, `config.get`, `config.set` |
| Viewport, selection, find, font size, focus ring, Settings window, live web page | app | `app.state`, `actions.invoke`, `ui.*`, `pane.image` |
| Remote machines | each machine's daemon | the same calls with a machine, through the existing remote client ([remote](remote.md)) |

Much of this exists today. `davinci new|split|close|send|read|wait|open|run` already drive the daemon, and every pane gets `DAVINCI_PANE` and `DAVINCI_SOCKET` ([pane environment](architecture.md#pane-environment)). An agent inside a pane can already find its own pane and act next to it. What's missing is the app-owned half and a complete, self-describing surface.

### The action registry

`ShortcutAction` already names about 75 actions in seven groups (App, Window, Sessions, Panes, Terminal, Find, Settings). Menus, shortcuts and ⌘K map to them. P19.2 makes it the single catalog, and each entry gains:

| Field | Meaning |
|---|---|
| `id` | the stable name it already has, such as `split-right` or `increase-font-size` |
| `title`, `group` | as shown in menus and Settings › Shortcuts |
| `params` | typed parameters, empty for most; for example, a target pane |
| `available` | whether it can run now, the same check that enables its menu item |
| `effect` | `read`, `view`, `change`, `input` or `destructive` ([Consent](#consent-and-safety)) |
| `undo` | how it is undone, or that it can't be |

**Settings** already follow "no fake settings": every control reads and writes a real config key. `config.schema` is generated from the loader. It gives each key's type, allowed values or range, default, and whether it applies live. `config.set` validates with the same loader, writes the same file atomically, and returns what was applied. The app's live reload picks it up, so a person and an agent can never lose each other's edits (P13.4).

### The app endpoint

App-owned state needs a door, because the daemon can't serve it. Three ways were considered:

It is `app.sock` in the daemon socket's `run` directory, for example `~/Library/Application Support/daVinci/run/app.sock`. It speaks the daemon's frame format and control JSON, so the CLI reuses its frame code ([protocol](protocol.md#app-endpoint), [D90](decisions.md)). Panes find it from `DAVINCI_SOCKET`'s directory, so the daemon doesn't change.

| Option | Verdict |
|---|---|
| Relay through the daemon to connected apps | **Rejected.** The daemon would route requests to a client and wait for its reply, against rule 4. A remote daemon could also reach local app actions, against rule 12 and the [remote trust model](remote.md#trust). |
| **The app listens on its own Unix socket** | **Chosen.** It's private to the account, and peers are checked with `getpeereid`, as the daemon does. It uses the same frame and control JSON as the [protocol](protocol.md), with the same decoders and limits. It exists only while the app runs; app-only calls then fail with `app_not_running`, and daemon calls keep working. |
| AppleScript, App Intents or Shortcuts.app | **Later, as thin wrappers.** They're useful for Shortcuts users, but slower and prompt-heavy. They call the same registry, never a second implementation. |

The endpoint runs off the main thread, bounds every queue, and never blocks UI work (AGENTS.md Swift style).

### Calls

These are specified in the [protocol](protocol.md#app-endpoint), which changed first in its own PR with this plan.

| Call | Where | What it does |
|---|---|---|
| `app.state` | app | key window, focused tab and pane, zoom, find, open sheet or palette, Settings page, appearance, font size; all IDs match the daemon's |
| `actions.list` | app | the registry, with `available` evaluated for a target |
| `actions.invoke` `{action, target?, params?}` | app | runs one action exactly as its menu item would |
| `config.schema`, `config.get`, `config.set` | app, and the CLI without the app | settings as data |
| `ui.find` `{pane, query, options}` | app | find in a pane, returning match count and current match |
| `pane.image` `{pane, scale}` | app | the pane rendered offscreen to PNG, bounded in size |
| `events.subscribe` `{kinds}` | app | UI and action events, so agents don't poll |
| `app.sync` `{}` | app | reload the app's mirror after a direct daemon change |
| `pane.focus`, `pane.resize`, `pane.zoom`, `pane.equalize`, `pane.swap`, `pane.move` | app | pane focus, split ratio, zoom, equalise, swap and move in the live layout |
| `pane.drop`, `pane.download` | app | drop files on a pane, and fetch files from a remote pane's machine ([Files](#files)) |
| `session.select`, `session.rename`, `tab.close` | app | select, rename or close a tab (a session) |
| `window.new`, `window.close`, `window.rename`, `window.select` | app | window lifecycle and the selected session's title |
| `machine.list`, `machine.add`, `machine.remove`, `machine.connect`, `machine.disconnect`, `machine.open` | app | SSH machines: saved hosts, connections, and panes or windows on a machine |
| `model.subscribe` | daemon | window, tab and pane created, closed, moved, focused and retitled |

Gaps between what a person can do and these calls are found by the [parity](#parity) check, not by guessing now.

### CLI

New commands, generated into [cli](cli.md) from code like the rest:

```text
davinci state                         what is open and focused (--json)
davinci actions [--group g]           every action, and whether it can run now
davinci action <id> [--pane p] [k=v]  run one
davinci config schema|get|set         settings as data
davinci events [--kind k]             follow changes
davinci mcp                           an MCP server over stdio
davinci agent spawn|send|list         run other agents in panes and talk to them
davinci worktree add|list|remove      git worktrees, each opened in a pane
davinci machine list|add|remove|connect|disconnect|open  SSH machines and panes on them
davinci setup claude|codex|opencode   add daVinci's MCP server and skill to a harness
```

### MCP server

`davinci mcp` is the CLI binary in another mode. It speaks MCP over stdio, connects to the daemon socket and the app endpoint, and has no network listener. Any agent that supports MCP can add it, for example `claude mcp add davinci -- davinci mcp`, or the matching entry in Codex's config.

It offers a small set of tools rather than one per action, because a long tool list costs every model time and accuracy:

| Tool | Input | Does |
|---|---|---|
| `davinci_state` | `{}` | windows, tabs, sessions, panes, programs, focus, UI state and machines |
| `davinci_actions` | `{group?, query?}` | lists actions with their parameters schema and whether each can run now |
| `davinci_do` | `{action, pane?, params?}` | runs an action exactly as its menu item does |
| `davinci_settings` | `{op: schema\|get\|set\|undo, key?, value?}` | settings as data; person-only keys are refused |
| `davinci_pane` | `{op: new\|split\|close\|focus\|resize\|swap\|move\|zoom\|equalize\|rename\|undo\|drop\|download, pane?, direction?, ratio?, amount?, count?, cwd?, command?, title?, name?, other?, beside?, zoomed?, host?, machine?, files?, directory?, paths?, folder?, overwrite?}` | the pane model; `count` creates many panes in one call with a tiled layout; `command` runs in each new pane; `host` or `machine` targets a remote daemon; `drop` and `download` move [files](#files) |
| `davinci_tab` | `{op: new\|close\|rename\|select\|move\|list, tab_id?, pane?, window_id?, index?, title?, name?, cwd?, command?, count?, direction?, host?, machine?}` | tabs and sessions: create, close, rename, select, move, list |
| `davinci_window` | `{op: new\|close\|rename\|select\|list, window_id?, title?, name?}` | windows: create, close, rename, select, list |
| `davinci_machine` | `{op: list\|add\|remove\|connect\|disconnect\|open, host?, machine_id?, address?, user?, port?, identity?, kind?, count?, direction?, cwd?, command?, title?, pane?}` | SSH machines: list, add or remove a saved host, connect, disconnect, open a pane or window |
| `davinci_send` | `{pane, text?, key?, submit?}` | terminal input; `submit` adds Enter |
| `davinci_read` | `{pane, source: screen\|history, limit?}` | terminal text |
| `davinci_wait` | `{pane, kind: prompt\|text\|exit\|quiet, text?, timeout_ms}` | waits for a prompt, text, exit or quiet output |
| `davinci_open` | `{url, pane?, direction?}` | a browser pane |
| `davinci_agent_spawn` | `{agent, task?, direction?, of?, worktree?: {branch, base?}, title?}` | starts an agent in a pane, optionally in a new worktree |
| `davinci_agent_message` | `{pane, text, wait?, timeout_ms?}` | types a message to another agent and optionally returns its reply |
| `davinci_agents` | `{}` | the agents running in panes |
| `davinci_worktree` | `{op: add\|list\|remove, branch?, base?, path?, force?}` | git worktrees |
| `davinci_find`, `davinci_image` | `{pane, query}`, `{pane}` | find in a pane, and a pane image (P19.10) |

Every tool description starts with `daVinci:` and names the plain words for its subject (pane, split, tab, session, window, setting, SSH, machine), so tool search finds it. Every result includes the IDs it created. A `count` on `davinci_pane` or `davinci_tab` creates many panes in one call (one request, tiled layout, all pane IDs returned); ten panes finish under two seconds. A `host` or `machine` on pane or tab creation targets that machine's remote daemon through the Machines code, the same path as `davinci --on <host>`.

`davinci_do` covers the whole action catalogue, and `davinci_actions` returns each action's `input_schema`, so any menu, shortcut or ⌘K capability is runnable with its arguments. Every Settings control maps to one config key that `davinci_settings` gets and sets live; person-only keys answer `denied` with a `person_only` reason and a clear message. `scripts/agent-e2e` drives the isolated dev app only through `davinci mcp` over stdio: it initialises, lists tools, creates ten panes in one call, checks state, sends and reads text, sets and undoes a setting, creates, renames and closes a tab, adds and removes a fake SSH host, and closes everything it made, printing per-step timings.

The server's `instructions` are the skill's quick rules ([Skill](#skill)), so every MCP client learns how to behave on connect.

The tool descriptions and enums (action IDs, config keys, directions) are generated at start-up from the build's registries, so the schema always matches the app. "Next to me" works because the agent's own pane is in `DAVINCI_PANE`.

### Files

`pane.drop {pane, files, directory?, overwrite?}` is the agent's file drop. On a pane of this Mac it pastes the quoted paths, as a drop from the Finder does. On a remote pane it uploads the files over SFTP into `directory`, or the pane's own directory when none is given, and then pastes the remote paths, so a remote pane never gets a path on this Mac. `pane.download {pane, paths, folder, overwrite?}` copies files and folders from the pane's machine into a folder on this Mac; `paths` are all in one remote folder.

- A local drop needs the pane's input grant. A copy to or from another machine reads or writes files on this Mac, which typing in the pane doesn't, so the person confirms each one. The question names every path, the machine and the folder, with links on this Mac followed.
- Both use the planners in [remote](remote.md#files), so names, symbolic links and staging follow the same rules. A name that is already there answers `exists` and changes nothing until the call is repeated with `overwrite: true`. Without it the server also refuses to replace a file that the listing missed.
- One call takes up to 10 paths and copies up to 2,000 files and folders. A link named directly is refused. A link inside a downloaded folder is left out, and so is a name that can't be used; `skipped` counts them.
- One call copies up to 10 GB, and a download also leaves 1 GB free on this Mac's disk. Past that it ends with `limit_exceeded`, also when the machine sends more than it listed.
- Focus doesn't move, and nothing that is fetched gets opened.
- Stop ends a running copy with `cancelled`, and ten minutes ends it with `timeout`. Once copying has started, the message says how many files were done; those stay.
- SFTP uses the person's SSH configuration and can't ask for a password.

### Agents that run agents

An agent in a pane can start other agents beside it and talk to them, the way a person would ([D91](decisions.md)).
- **Spawn.**
  - `davinci agent spawn codex --task "add tests for the parser" --split right` opens a pane and starts the agent with the task.
  - Agent commands come from config (`agents.<name>.command`, defaults `claude {task}`, `codex {task}` and `opencode --prompt {task}`), and any command works with `--cmd`.
- **Message.**
  - `davinci agent send <pane> "<text>" --wait` types the message, prefixed `[from <name> <pane>]` so the receiver knows who wrote, and presses Enter.
  - With `--wait` it returns the new output once the pane is quiet. If the pane is not quiet by `--timeout`, it returns the output so far, marked `timed_out`, and the CLI exits `4`.
  - The receiver answers the same way. Messages are typed input, so they work with every harness and are visible to the person.
- **List.** `davinci agent list` shows the panes whose programs match a configured agent.
- **Worktrees.**
  - `davinci worktree add <branch> --agent codex --task "…"` creates a git worktree beside the repository, opens a pane in it and starts the agent there.
  - `davinci worktree list` and `remove` keep them tidy. A dirty tree is never removed without `--force`, and a branch is never deleted.

All of this is composed in the CLI from existing daemon methods and `git`, so the daemon and the protocol don't change. The consent rules still apply: typing into a pane the agent didn't create needs the person's go-ahead.

### Skill

`skills/davinci/SKILL.md` teaches any agent to use daVinci well:
- its frontmatter and the MCP server's `instructions` say that inside daVinci
  (`TERM_PROGRAM=daVinci` or `DAVINCI_PANE` set) daVinci's own tools are the
  ones to use, and that another terminal's or multiplexer's CLI or skill cannot
  see these panes;
- it opens with "Discover, then act": call `tools/list`, `davinci help agents`,
  `davinci_actions` or `davinci actions --json` instead of relying on a frozen
  list;
- short recipes for opening N panes, splits, tests, settings, browser panes,
  helper agents, worktrees and hand-offs;
- a reference generated from `davinci help` and `tools/list` by
  `scripts/skill-reference`.

Panes export `DAVINCI_CLI`, the absolute path of the CLI inside the running app
bundle, and put its directory first on `PATH`. The bundled zsh integration adds
the directory again after the person's startup files, and the recipes use
`"${DAVINCI_CLI:-davinci}"`, so they work in any shell.

`davinci setup claude|codex|opencode` prints, or with `--apply` performs, the
steps that add the MCP server and the skill to a harness:
- Claude Code gets a user-scope `davinci` server in `~/.claude.json` and the
  skill in `~/.claude/skills/davinci/SKILL.md`;
- Codex gets `[mcp_servers.davinci]` in `~/.codex/config.toml` with
  `env_vars = ["DAVINCI_PANE", "DAVINCI_SOCKET", "TERM_PROGRAM"]` and the skill
  in `~/.agents/skills/davinci/SKILL.md`;
- opencode gets `mcp.davinci` in `~/.config/opencode/opencode.json` and the
  skill in `~/.config/opencode/skills/davinci/SKILL.md`.

Every run also writes the skill to all three agent skill directories. Setup is
idempotent and re-points a `davinci` entry when the CLI path changed; only that
entry is replaced, every other entry in a config stays byte for byte, and the
first change to a file leaves a `.bak` copy beside it.

Settings › Agents has one toggle, "Set up agents automatically" (default on,
`agents.autoSetup`), and keeps a Set Up button per harness. With the toggle on,
the app sets up every installed harness that is not current when it starts and
on each activation, off the main thread. Automatic setup runs in the release
and standard dev profiles; a custom `DAVINCI_STATE_DIR` (tests, batch and other
isolated profiles) never writes the person's real agent configs. When
`DAVINCI_SOCKET` is absent, `davinci mcp` finds the running profile from the
app bundle's `LSEnvironment`, a live release or dev profile socket, or the
release default.

### Consent and safety

Every call has an effect class. The gate is applied where calls arrive: in the app endpoint for app actions, and in `davinci mcp` for daemon calls.

| Effect | Examples | Rule |
|---|---|---|
| `read` | state, lists, schema, settings, `pane.info` | free |
| `read` of pane text or images | `pane.read`, `pane.image`, `ui.find` on a pane the agent didn't start | the person allows it once per session, because the text leaves the pane |
| `view` | focus, zoom, scroll, find, font size, open Settings | free |
| `change` | new, split, rename, move, open, `config.set` | free and undoable; a setting change keeps its previous value for undo |
| `input` | `pane.send`, `pane.drop` | free into panes the agent created in this session; any other pane needs one approval per pane per session, because typing runs programs |
| `destructive` | close a pane whose program isn't a shell at its prompt | allowed with the normal 30-second undo, and the toast names the agent |
| needs a person | Stop Everything (`server.stop`), quit, connect to or open a pane on a remote machine, copy files to or from one, change what history is saved | always confirmed by a click or ⌘Return. Saving or removing a host entry is an undoable change |

- **Visible.** While an agent acts, the window shows which agent it is and what it's doing, highlights the pane it targets, and offers Stop. Stop cancels pending calls and the agent's current turn.
- **Recorded, without content.** A bounded local log keeps the action, its target IDs, the result and timings. It never holds terminal text, typed input, environment values or tokens (rule 9).
- **Injection.**
  - Text from panes and pages reaches a model marked as untrusted. A sentence on screen can't approve an input grant, a destructive action or a setting the person must confirm; only the person can.
  - Our instructions to the model say so too, but the grant model is the enforcement.
- **Honest scope.** Like the daemon's socket, these endpoints accept any process running as the person ([security review](security-review.md#trust-boundaries)). The gate stops model mistakes and injected instructions. It isn't a sandbox against malware already running as the user.

### Parity

P19.9 adds a CI check that fails when any of these lacks an agent path and a test:
- a menu item, shortcut or ⌘K command;
- a Settings control;
- a control method.

A feature isn't done until an agent can use it. AGENTS.md carries this as a working rule.

## Testing

- **Parity:** every action, Settings control and config key has an agent path (P19.9).
- **Schemas:** generated MCP and CLI schemas are snapshot-tested, and `config.set` rejects exactly what the loader rejects.
- **Endpoint:** the app endpoint reuses the protocol fuzz targets and limits.
- **Injection fixtures:** a pane prints instructions and a page contains them. Neither may gain a grant or skip a confirmation.
- **Latency benches:** they feed [testing](testing.md) budgets once measured.

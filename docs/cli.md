# CLI reference

`davinci` controls the local daemon and the sessions it owns. It starts the
daemon when needed, so the first command you run is also the first run. Every
command accepts `--json`.

The command summary below is generated from the shipped help text. The rest of
this page documents the stable interface behind it. Regenerate the block with
`scripts/gen-cli-docs`; it fails when a new option in `src/cli/args.zig` is not
documented here.

## Command summary

<!-- BEGIN davinci help -->
```text
daVinci controls sessions that keep running in the background.

Usage: davinci [--json] [--on <host>] <command> [options]
Commands:
  new                 Create a window, tab and terminal pane (--count, --direction, --command)
  ls                  List windows, tabs and panes
  attach <pane>       Attach to a pane (detach: Ctrl-\\ then d)
  split <pane> [dir]  Split a pane (right, down, left, up; --count, --cwd, --command)
  close <id>          Close a pane (--tab, --window)
  undo [id]           Restore the most recent close
  open <url>          Open a browser pane
  send <pane> <text>  Send text, or a key with --key
  read <pane>         Read screen text (--history, --limit)
  wait <pane>         Wait for --exit, --text or --prompt
  run --on <hosts> -- Run a command on named machines
  status              Show the daemon and layout revision
  stop                Stop the daemon and all sessions
  doctor              Check the app's privacy identity and descriptions
  version             Show the release version and build
  agents              tab, window, state, actions, config, mcp, agent, worktree, setup (davinci help agents)
  help                Show this help
DAVINCI_SOCKET (when non-empty) selects the daemon socket, including auto-start.
IDs accept a short hexadecimal prefix. Options:
  --json              Machine-readable output
  --title/--tab-title/--cwd new, open: titles and pane directory
  --key <key>/--timeout <ms> send Enter, C-c; wait 30000
  --on <hosts>        run: comma-separated targets (--here, --jobs)
  --app/--bundle [path] doctor: app to inspect; diagnostic archive
Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 timeout
```
<!-- END davinci help -->

## Conventions

- **IDs.** A window, tab and pane ID is 32 hexadecimal digits. `ls` prints the
  first 8 digits; `attach`, `split`, `close`, `tab`, `window`, `send`, `read`
  and `wait` accept any unique prefix. `undo` also accepts the full 32-digit ID of the pane that
  was closed.
- **Daemon.** A command that needs the daemon connects to
  `~/Library/Application Support/daVinci/run/davincid.sock`, or to
  `DAVINCI_SOCKET` when it is set and not empty. If nothing is listening, the
  CLI starts `davincid` next to itself (or the image named by `DAVINCI_DAEMON`,
  or `davincid` on `PATH`) on that same path. `status` and `stop` also start
  it. `davincid` binds the `DAVINCI_SOCKET` path it is given, so profiles with
  different paths keep separate locks, logs and sessions. A `DAVINCI_SOCKET`
  directory must already exist; the account default's is created.
- **Output.** Human output goes to standard output. Diagnostics go to standard
  error. `--json` prints exactly one JSON value to standard output on success.
- **Exit codes.** `0` success, `1` error, `2` usage, `3` target not found,
  `4` timeout.
- **Literal text.** `send` and `read` never interpret escape sequences. In zsh
  or bash use `$'make test\n'` to include a newline. The daemon, not the CLI,
  applies bracketed paste and terminal modes.
- **Remote.** `--on <host>` runs the same command on another Mac through
  `/usr/bin/ssh`. The destination is one argument, a leading `-` is rejected,
  and the remote account needs `davinci` on its `PATH`. SSH stderr is never
  parsed as output or protocol.
- **Sessions are not shell commands.** `send` types into the program already
  running in the pane. It does not start a command unless the pane's shell reads
  the line you sent.

## Commands

### `davinci new`

Create a window, a tab and one terminal pane.

```sh
davinci new
davinci new --title build --tab-title api --cwd ~/src/api
davinci new --count 4 --cwd ~/src/api --command 'make test'
```

| Option | Meaning |
|---|---|
| `--title <text>` | Window title (at most 1 KiB). |
| `--tab-title <text>` | Tab title (at most 1 KiB). |
| `--cwd <path>` | Starting directory (at most 4 KiB). The shell's own startup then applies. |
| `--count <n>` | How many panes to create, from 1 through 64. |
| `--direction <dir>` | Where each further pane goes: `right`, `down`, `left` or `up`, for at most 33 panes. Without it, several panes form a grid. |
| `--command <text>` | Typed into every new pane, followed by Enter (at most 32 KiB). |

Without options the pane starts in the daemon's login directory, which is the
account home unless the shell changes it. Output is:

```text
window <id> tab <id> pane <id>
```

With `--count` each further pane prints as `new pane <id>`. If one can't be
created the command fails, and the panes made before it stay open.

With `--json` the result object has `window_id`, `tab_id` and `pane_id`, and
with `--count` or `--command` also `pane_ids`.

### `davinci ls`

List every live window, its tabs and their panes. Terminal panes print
`terminal`; browser panes print `browser`.

```sh
davinci ls
davinci ls --json
```

The JSON result is `{"revision": n, "windows": [...]}`. Each window contains its
full IDs, titles, tabs and panes. Use the short IDs from the human listing for
the other commands, or the full IDs from JSON in scripts.

### `davinci attach <pane>`

Attach the current terminal to a pane and draw its live screen.

```sh
davinci attach 1a2b3c4d
```

Detach with **Control-\** followed by **d**. The chord is handled locally and
is not sent to the program. The CLI mirrors the daemon's terminal state and
draws screens as diffs; it never forwards program bytes to the outer terminal,
so terminal queries are answered once, by the daemon.

The view that last sent a key, click or paste sets the pane size. Focus alone
does not. If another view is active, this one letterboxes.

### `davinci split <pane> [direction]`

Split a pane. The direction is a positional word or a flag, defaulting to
`right`.

```sh
davinci split 1a2b3c4d down
davinci split --up 1a2b3c4d
davinci split 1a2b3c4d --count 3 --command 'npm test'
```

Directions: `right`, `down`, `left`, `up` (or `--right`, `--down`, `--left`,
`--up`). The new pane prints as `new pane <id>`; JSON has `pane_id`.

`--count <n>`, `--command <text>` and `--cwd <path>` work as in `davinci new`.
Several panes without a direction form a grid; with one, 32 is the most. With
any of these options, JSON also has `pane_ids`.

### `davinci close <id> [--pane|--tab|--window]`

Close a pane (the default), a tab or a window. Closing is instant; the program
keeps running in the undo window.

```sh
davinci close 1a2b3c4d
davinci close --tab 1a2b3c4d
davinci close --window 1a2b3c4d
```

The CLI reads the current revision, then sends the close with
`expected_revision`. If the layout changed in between, the daemon rejects the
request instead of closing the wrong thing; rerun `ls` and try again.

### `davinci tab` and `davinci session`

List, create, close, rename, select and move tabs. The app calls the same thing
a session, so `davinci session` is another spelling of `davinci tab`.

```sh
davinci tab list
davinci tab new --title api --cwd ~/src/api --count 2 --command 'make test'
davinci tab rename 1a2b3c4d build
davinci tab select --pane "$DAVINCI_PANE"
davinci tab move 1a2b3c4d 0
davinci tab close 1a2b3c4d
```

| Command | Effect |
|---|---|
| `tab list` | One line per tab: its ID, its window, its pane count and its name. |
| `tab new` | Add a tab, with the options below. |
| `tab close <id>` | The same as `davinci close --tab <id>`; `davinci undo` restores it. |
| `tab select <id>` | Bring the tab and its window to the front. |
| `tab rename <id> <name>` | Set the session name, and switch its window to that tab. The app takes one word of lowercase letters that no other session uses. |
| `tab move <id> <index>` | Move the tab to a position, counted from 0. `--window <id>` moves it to another window. |

Commands that take a tab `<id>` accept `--pane <id>` instead, for the tab that
holds that pane.

| Option of `tab new` | Meaning |
|---|---|
| `--window <id>` | The window to add to. |
| `--pane <id>` | Add to the window that holds this pane. |
| `--index <n>` | Position in the window, counted from 0. The default is last. |
| `--title <text>` | Tab title (at most 1 KiB). |
| `--cwd`, `--count`, `--direction`, `--command` | As in `davinci new`. |

Without `--window` or `--pane` the tab goes to the window this command runs in,
and outside a pane to the first window that `davinci ls` prints. `tab new`
prints the same line as `davinci new`.

`list`, `new`, `close` and `move` work without the app. `select` and `rename`
need it, and exit `3` when it is not running; without it `list` has no names.
With the app running `list` prints the tabs the app shows, and it can take the
app about two seconds to notice a tab that was closed or moved to another
window.

### `davinci window`

List, create, close, rename and select the app's windows. These need the app and
exit `3` when it is not running.

```sh
davinci window list
davinci window new
davinci window rename 1a2b3c4d build
davinci window select 1a2b3c4d
davinci window close 1a2b3c4d
```

`window new` prints the same line as `davinci new`, and opens the window on
screen. `window rename` names the session selected in that window, by the same
rules as `tab rename`. `window close` does what the red button does: the window
goes away and its sessions keep running. `davinci close --window` closes the
sessions too.

`tab select`, `tab rename`, `tab close` and the `window` commands also act on
tabs and windows of a connected machine while the app runs. The local daemon
doesn't list those, so give their full 32-digit ID from `--json`.

### `davinci undo [id]`

Restore the most recent close, or a specific pane that was closed.

```sh
davinci undo
davinci undo 1a2b3c4d1a2b3c4d1a2b3c4d1a2b3c4d
```

A specific ID must be the full 32-digit pane ID. With no ID the daemon restores
its most recent closed pane, tab or window if the undo window has not expired.
JSON has `restored_id` and `kind`.

### `davinci open <url> [--title <text>]`

Open a browser pane beside the terminal you are in. The URL must include a
scheme such as `https://`, or be an absolute local path beginning with `/`.

```sh
davinci open http://localhost:3000
davinci open https://docs.example.com --title docs
```

Inside a daemon pane the shell exports `DAVINCI_PANE`, so the browser pane is
split to the right of that terminal and human output is `new pane <id>`. Run
outside a pane, or with `--title`, the command creates a window and prints the
window, tab and pane IDs as before. In the app, Command-click on a loopback
link does the same and reuses a browser pane already on that origin; other
links use the default browser.

The app loads the page. The daemon stores the URL, not the page. Plain HTTP is
shown as **Not secure** in the address field; certificate errors are never
bypassed silently.

### `davinci send <pane> <text>`

Send committed literal text, or one key event, to the program in a pane.
Provide exactly one of a positional text, `--text` or `--key`.

```sh
davinci send 1a2b3c4d $'make test\n'
davinci send 1a2b3c4d --text 'echo ready'
davinci send 1a2b3c4d --key Enter
davinci send 1a2b3c4d --key C-c
```

`--key` accepts modifier chords and named keys:

- Modifiers: `c`/`ctrl`/`control`, `m`/`alt`/`opt`/`option`,
  `s`/`shift`, `cmd`/`command`/`super`/`meta`.
- Names: `Enter`/`Return`, `Tab`, `Escape`/`Esc`, `Backspace`, `Delete`,
  `Insert`, `Home`, `End`, `PageUp`/`PgUp`, `PageDown`/`PgDn`, the arrows,
  `Space`, `F1`–`F24`, punctuation names such as `Minus`, `Equal`,
  `BracketLeft`, `Backslash`, `Semicolon`, `Quote`, `Comma`, `Period`,
  `Slash` and `Backquote`.
- A single printable character sends that character. `-` by itself means the
  minus key; use `Minus` when the spelling would be ambiguous.

The daemon encodes the event with the terminal's current modes, so a mirror
that lags cannot send a stale byte sequence. Success means the event entered
the input queue, not that the program has read it.

### `davinci read <pane> [--screen|--history] [--limit <bytes>]`

Print plain text from the live screen (the default) or from scrollback.

```sh
davinci read 1a2b3c4d
davinci read 1a2b3c4d --history --limit 4096
```

`--limit` caps decoded text in bytes and clips on a UTF-8 character boundary.
If text was omitted, the CLI prints the text, warns on standard error, and
still exits `0`; JSON has `text` and `truncated`. Styles, modes and cursor
position are not included.

### `davinci wait <pane> --exit|--text <text>|--prompt [--timeout <ms>]`

Wait for one condition without polling. `--timeout` defaults to `30000` ms; `0`
checks once and returns immediately.

```sh
davinci wait 1a2b3c4d --text 'Listening on'
davinci wait 1a2b3c4d --prompt --timeout 120000
davinci wait 1a2b3c4d --exit
```

`--exit` prints `exit <code>` or `signal <number>`. `--text` prints `matched`;
`--prompt` prints `prompt` when shell integration reports a prompt. A timeout
exits `4` and JSON has `matched: false`. A matched exit result also contains
the exit status object.

### `davinci run --on <hosts> -- <command>`

Run one command on several named machines and report each machine's output
and exit code. Targets are always explicit; there is no default-all.

```sh
davinci run --on build-a,build-b,you@mac.local -- make test
davinci run --on only-mac -- sh -c 'git status --short'
davinci run --here -- echo this Mac only
```

`--on` takes a comma-separated list of SSH destinations accepted by
`--on <host>`. The arguments after `--` are quoted for the remote shell, so
each one stays one argument; write `sh -c '...'` when you need shell syntax.
The command runs in a fresh pane on that machine, through that machine's
daemon, with `exit $?` appended so the pane exit code is the command's exit
code. Each pane is closed after its output is read. A target that times out
exits `4` and leaves its pane in place for inspection.

At most four targets run at once. `--jobs <n>` changes the limit from 1 to 64.
`--timeout <ms>` bounds the wait for each command (default 600000). Ctrl-C or
SIGTERM stops launching new targets and terminates the running SSH processes;
commands already inside a remote daemon may keep running there. Nothing is
retried automatically.

Human output lists the targets, then one block per target:

```text
targets: build-a,build-b
==> build-a <==
ok
build-a: exit 0
==> build-b <==
FAIL
build-b: exit 1
```

The command exits `0` only when every target exits `0`; any failure or
cancellation exits `1` and prints a summary on standard error. `--json`
prints one object with a `targets` array; each entry has `target`, `output`,
`exit_code`, `cancelled` and `truncated`. A cancelled target has a null
`exit_code`.

`--here` runs on this Mac through the local daemon instead of SSH, for scripts
and for the remote side of `--on`. It cannot be combined with `--on`.

### `davinci status`

Show the running daemon's ID and the current layout revision.

```sh
davinci status
davinci status --json
```

Human output is `daemon <id> revision <n>`. JSON has `daemon_id` and
`revision`. The daemon ID identifies one running instance; use `status` before
`stop` in scripts.

### `davinci stop`

Stop the daemon and end every session it owns. This is the only command that
ends running programs; it does not ask for confirmation in the CLI.

```sh
davinci stop
```

The app's **Stop Everything** command confirms first and calls the same
operation. Closing a window or quitting the app does not stop sessions.

### `davinci doctor [--app <path>] [--bundle [path]]`

Check the installed app's privacy identity without connecting to the daemon.
This is a local, read-only command: it never starts `davincid`, so it also
works before the first session exists.

```sh
davinci doctor
davinci doctor --app /Applications/daVinci.app
davinci doctor --json
davinci doctor --bundle
davinci doctor --bundle ./daVinci-diagnostics.tar
```

The check reads `Contents/Info.plist` and the bundled LaunchAgent, then
verifies the code signature with `/usr/bin/codesign`. It reports five groups:

- `identity`: bundle identifier, display name shown in a prompt, executable and
  version.
- `usage`: the privacy usage descriptions the app can show (camera,
  microphone, the Desktop, Documents and Downloads folders, removable and
  network volumes, and local network).
- `signature`: whether the bundle verifies and uses a Developer ID Application
  signature for a release build. A development build may be ad hoc.
- `launch-agent`: the bundled LaunchAgent label, `BundleProgram`,
  `ProcessType=Interactive` and `AssociatedBundleIdentifiers`.
- `location`: warns when a location description is declared, because browser
  panes never grant location.

Without `--app`, it uses `$DAVINCI_APP_BUNDLE`, the bundle that contains the
running executable, the dev bundle beside it, then `/Applications`. The command
exits `0` when there is no failure and `1` when a check fails. Warnings do not
change the exit code. `--json` prints one object with `ok`, `bundle` and
`checks`, each check having `name`, `status` (`ok`, `warning`, `failure` or
`skipped`) and `detail`.

`--bundle` switches to a different job: it writes a local diagnostic archive
instead of printing the check report. The archive holds the release version and
build, the OS, a redacted `config.toml`, the daemon's bounded status file and
the recent structured log lines. Comments and unknown settings are removed
from the config, and log lines keep only the typed fields the daemon writes, so
terminal contents, input, environment values and tokens do not enter the
archive. The whole tar is bounded, and a `.sha256` sidecar records its
checksum. Without a path the file is `davinci-diagnostics-<seconds>.tar` in the
working directory. Nothing is uploaded; review the archive before sharing it.

### `davinci version`

Print the release version and build number compiled into the binary. Both come
from the top-level `VERSION` file that `scripts/bundle` and `scripts/package`
also read.

```sh
davinci version
davinci version --json
```

Human output is `daVinci <version> (build <build>)`. JSON is
`{"version":"...","build":"..."}`. The command does not connect to the daemon.

### `davinci machine`

List, add, remove, connect, disconnect and open a pane or window on an SSH
machine. The machine list and its saved hosts live in `machines.toml` beside
`config.toml`, and the commands call the app endpoint so the app's Machines
code owns connections and windows.

```sh
davinci machine list [--json]
davinci machine add <user@host> [--identity ~/.ssh/id_ed25519]
davinci machine remove <user@host>
davinci machine connect <user@host>
davinci machine disconnect <user@host>
davinci machine open <user@host> [--window|--tab|--pane] [--count 10] [--direction right] [--command "make test"]
```

Every machine command also accepts `--json`. Connections and opening a pane on
a machine ask the person for consent; saved host edits are undoable changes.
`davinci --on <host>` forwards any other command to that machine's CLI over
SSH, the same remote daemon path.

### `davinci help`

Print the one-screen help. `--help`, `-h` and `help` are equivalent.

## JSON

`--json` may appear before or after the command. Errors are still written to
standard error and use the same exit codes; they are not wrapped in JSON.

| Command | Result fields |
|---|---|
| `new` | `window_id`, `tab_id`, `pane_id`; with `--count` or `--command`, `pane_ids` |
| `ls` | `revision`, `windows` |
| `split` | `pane_id`; with `--count`, `--command` or `--cwd`, `pane_ids` |
| `close` | The daemon's close result |
| `undo` | `restored_id`, `kind` |
| `tab list` | `tabs` (with `window_id`, `tab_id`, `title`, `pane_ids`) |
| `tab new` | `window_id`, `tab_id`, `pane_id`, `pane_ids`, `revision` |
| `tab close`, `tab move` | `revision`; `tab_id` and `closed` for a tab on a connected machine |
| `tab select` | `tab_id`, `window_id`, `focused_pane` |
| `tab rename` | `tab_id`, `window_id`, `name` |
| `window list` | The app state: `windows`, `key_window` and more |
| `window new` | `window_id`, `tab_id`, `pane_id` |
| `window close` | `window_id`, `closed` |
| `window select` | `window_id`, `focused_pane` |
| `window rename` | `window_id`, `tab_id`, `title` |
| `open` | The created window, tab and pane IDs |
| `send` | Empty object |
| `read` | `text`, `truncated` |
| `wait` | `matched`, and `exit` when the condition was an exit |
| `run` | `targets` (with `target`, `output`, `exit_code`, `cancelled`, `truncated`); `--here` prints `output`, `exit_code`, `truncated`, `timed_out` |
| `status` | `daemon_id`, `revision` |
| `stop` | Empty object |
| `doctor` | `ok`, `bundle`, `checks`; with `--bundle`, `path`, `sha256`, `bytes` |
| `version` | `version`, `build` |

## Scripting example

Start a shell, run a build, wait for the prompt and print the last screen:

```sh
pane=$(davinci new --cwd ~/src/api | awk '{print $6}')
davinci send "$pane" $'make test\n'
davinci wait "$pane" --prompt --timeout 600000
davinci read "$pane" --history --limit 8192
```

Use `--json` and a JSON parser in scripts that must not depend on human text.
The automation socket can type as you can; treat its access like your account,
not like a sandbox.

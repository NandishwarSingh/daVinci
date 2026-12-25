# Phases

The build plan for daVinci: what to build, in what order, how, and when it counts as done. Read [product](product.md) for why and [architecture](architecture.md) for the system design. Measurements cited here are in [evidence](evidence.md).

> **Your work is always there, and the tool is never in your way.**

## Start here

Milestones A to E shipped as the v0.1.0 developer preview, and agent control (P19) shipped in Milestone F. **New work lives in [Milestone G: Open work](#milestone-g-open-work)**, and where daVinci is going is [Milestone H: The agent workspace](#milestone-h-the-agent-workspace). Every task there links an issue with its owned paths and acceptance checks, so you can start from it today.

1. Pick a `[ ]` task in Milestone G or H whose issue has no open PR. Issues labelled `help wanted` are open to contributors. Issues labelled `maintainer` (P26, P27 and the interface tasks in H) are the maintainer's.
2. Read `AGENTS.md`, the issue, and the doc for its area. Load the matching skill.
3. Branch from fresh `main`, open a draft PR that says `Fixes #<issue>` and names the task ID, and keep to the issue's owned paths.
4. Run `scripts/check` and report what you ran. Flip the task's checkbox in the same PR when its **Done when** passes.

A task marked **contract first** changes `docs/protocol.md` or `include/`. Land that small contract PR before the implementation; see [coordination](coordination.md#shared-contracts). Chrome, views, tokens and `docs/design.md` belong to the maintainer: a contributor PR that touches them is not merged.

## How to use this file

### Status is the checkbox

| State | How to tell |
|---|---|
| Done | `[x]` on `main`, followed by its PR, e.g. `[x] (#12)` |
| In progress | an open PR whose title ends with the task ID, e.g. `feat(pty): resize PTYs (P1.2)` |
| Ready | `[ ]`, no open PR, and every task in **Needs** is done |
| Blocked | `[ ]`, and something in **Needs** is not done |

A merged PR is not proof by itself; the task's **Done when** line is. A PR may flip only its own checkbox, and only when every condition passes. Partial work leaves it unchecked.

### What to do when told "continue"

1. Update from `main`. Read this file, `AGENTS.md`, and the area doc.
2. List work in flight: `gh pr list --state open --limit 100 --json number,title,headRefName,isDraft`.
3. Confirm claims against code: for a checked task, its named paths must exist. Report any mismatch before building on it.
4. Pick the lowest-numbered ready task in [Milestone G](#milestone-g-open-work), unless told otherwise.
5. Branch from fresh `main`; named as in [CONTRIBUTING](../CONTRIBUTING.md#names), and open a draft PR early. That is the claim.
6. Build only that task. Run its checks. Flip its checkbox with the PR number in the same PR. Squash merge after review.
7. Never reuse a merged branch. A task too large for one review gets split here first (`P5.3a`, `P5.3b`).

If a task is wrong or impossible, fix the plan in its own PR with a decision entry. Do not quietly build something else.

### Task format

**Needs** = prerequisite IDs. **Paths** = owned files. **Done when** = acceptance conditions.

## Product bar

Every feature must pass all five before it gets a task:

1. Developers hit the problem every week.
2. It is usable without reading docs.
3. It behaves like the rest of the app.
4. The app stays inside its budgets with it.
5. People would miss it if removed.

**User model:** windows hold tabs; tabs hold panes; a pane is a terminal or a browser. A window can be on another Mac. Nothing else to learn. No prefix key, no attach ritual, no required config.

| Action | Result |
|---|---|
| Launch | A ready shell, or exactly the windows you left |
| ⌘T / ⌘D / ⇧⌘D | New tab / split right / split down, in the current directory |
| ⌘W | Close the pane instantly; ⌘Z within 30 s restores it, still running |
| Red button | Hide the window; its programs keep running and it is listed in the Window menu |
| ⌘Q | Quit the app; programs keep running |
| Stop Everything | The only command that ends all sessions; named and confirmed |
| ⌘K | Find any pane, tab, machine or command by typing |

## Milestones

| | Proof | Phases |
|---|---|---|
| **A: It survives** | Start a build from the CLI, kill the CLI, reattach: exact screen and history | 0–6 |
| **B: The magic moment** | Start a build, kill the app, reopen: as if nothing happened | 7 |
| **C: Daily driver** | A developer uses it all day for two weeks without another terminal app | 8–11 |
| **D: Complete** | Browser panes, settings, install and update, remote machines | 12–14, 17 |
| **E: Public** | Hardened, measured, signed, released | 15–16 |
| **F: Agent-native** | An agent in a pane, with only `davinci mcp`, does anything a person can do in daVinci: panes, tabs, windows, settings, machines | 19 |
| **G: Open work** | Every task links an issue; contributors build P22–P25 in parallel | 22–27 |
| **H: The agent workspace** | An agent in a pane browses another machine's files, opens a page, shows a VM's screen and has its changes reviewed, all without a mouse; you follow it from your iPhone | 28–34 |

Do not start polish for a later milestone while an earlier one is unproven.

```text
P0 ─┬─ P1 PTY ───────┐
    ├─ P2 engine ────┤
    ├─ P3 protocol ──┼─ P5 daemon ─ P6 client+CLI ─ P7 app ─┬─ P8 renderer
    └─ P4 model ─────┘                                      ├─ P9 input
                                                            ├─ P10 tabs/splits ─ P12 browser
                                                            └─ P11 shell integration
P8–P12 ─ P13 settings ─ P14 install/update ─ P17 remote ─ P15 harden ─ P16 release ─ P18 later
P16 ─ P19 agent control ─ P23 agent follow-ups
P16 ─ P22 terminal fidelity, P24 reliability, P25 cleanup (parallel) ─ P27 1.0
P28 foundations ─┬─ P29 files, P30 browser, P31 machines, P34 agents (parallel)
                 ├─ P32 screens (experiment first)
                 └─ P33 iPhone and iPad
```

P1–P4 are fully parallel. P8, P9, P10 and P11 are parallel after P7.

## Fixed limits

One place for every bound. Constants live in `src/protocol/limits.zig`; change them only with a measurement.

| Limit | Value |
|---|---:|
| PTY read budget per pane per loop turn | 64 KiB |
| Frame payload / snapshot chunk | 1 MiB / 64 KiB |
| Control JSON size / nesting | 256 KiB / 16 |
| Live queue per subscription / per client | 4 MiB / 16 MiB |
| Pending user input / terminal replies per pane | 16 MiB / 1 MiB |
| Parser continuation | 1 MiB |
| Scrollback per pane / all panes | 10 MiB / 512 MiB before compression and eviction |
| Direct image data per pane | 64 MiB |
| Clients / windows / tabs / panes | 64 / 64 / 512 / 256 |
| Split depth | 32 |
| Title / path / URL | 1 KiB / 4 KiB / 8 KiB |
| Columns × rows | 2–2,000 × 1–1,000 |
| Handshake / partial-frame deadline | 2 s / 10 s |
| Undo-close grace / hangup-to-kill delay | 30 s / 5 s |
| Saved history per pane | 2 MiB text |
| Remote output window | adaptive 64 KiB–4 MiB |
| Machines connected at once | 64 (unproven; P17.10) |
| Resync backoff | 250 ms doubling to 2 s |

macOS allows 511 PTYs system-wide here, so 256 panes is a ceiling that also leaves room for other software.

---

# Milestone A: It survives

## P0 — Foundation

Goal: one command builds, tests and opens something real on a Mac without Xcode.

- [x] (#5) **P0.1 Zig build.** Needs: none. Paths: `build.zig`, `build.zig.zon`, `.zig-version`, `src/*/` roots.
  - Pin Zig 0.17.1 and minimum macOS 14. `zig build` produces `davincid`, `davinci` and `libdavinci_client.a`; `zig build test` runs all unit tests.
  - Module graph matches `docs/architecture.md`; a forbidden import must fail to build because the module is not provided.
  - Note for agents: Zig 0.17 removed `@cImport`; use `b.addTranslateC`. Use libc/kqueue directly for I/O, not `std.Io` evented backends.
  - Done when: clean clone builds with only Zig and Command Line Tools on arm64; x86_64 cross-build is attempted and its result recorded.
- [x] (#9) **P0.2 Engine dependency.** Needs: P0.1. Paths: `build.zig.zon`, `third_party/`, `THIRD_PARTY_NOTICES.md`.
  - Fetch the official libghostty-vt 1.0.2 XCFramework (`sha256 15477209ce86ad1c944f217e925c84acf796ecc51aba7a935aaa1a7769890bd6`). Verify the hash in the build; verify the publisher signature when updating.
  - Use only the macOS static library and headers. Include license texts for the engine and everything compiled into it, from the source release's manifest; the binary archive does not contain them.
  - Done when: a wrong hash fails the build, a test calls the engine, and notices are complete.
- [x] (#77) **P0.3 App shell.** Needs: P0.1. Paths: `macos/`.
  - SwiftPM package, Swift 6 mode, AppKit entry point, empty native window, standard menu bar. Link `libdavinci_client.a` through a `CDavinci` target.
  - A `swift` test executable replaces XCTest for now.
  - Done when: the app opens, calls one Zig function, and quits cleanly.
- [x] (#76) **P0.4 Dev loop.** Needs: P0.3. Paths: `scripts/dev`, `scripts/bundle`.
  - Build both, assemble `daVinci Dev.app`, ad hoc sign, launch, stream logs, rebuild on save. Separate bundle ID, socket and state directory (`DAVINCI_PROFILE=dev`).
  - App-only change relaunches only the app.
  - Done when: an edit shows up in the running app with one save, and dev never touches a release profile.
- [x] (#6) **P0.5 Checks and CI.** Needs: P0.1. Paths: `.github/workflows/`, `scripts/check`. [Hosted arm64 check 46914400475](https://github.com/aaravbangsmetal/daVinci/actions/runs/46914400475) passed on `main`.
  - `scripts/check` = format, build, test, link check, forbidden-symbol check (daemon must not link AppKit/WebKit). CI runs the same script on arm64.
  - Done when: each check has been seen failing once on purpose.
- [x] (#24) **P0.6 Benchmark harness.** Needs: P0.2. Paths: `tests/bench/`.
  - Reports p50/p95/p99, hardware, OS, power state, build mode as JSON. No pass/fail gate until three stable baselines exist.
  - Done when: parse, snapshot and socket baselines are committed to `docs/evidence.md`.
- [x] **P0.7 Signed-agent spike (throwaway).** Needs: P0.4. Paths: `docs/evidence.md` only.
  - Register a LaunchAgent through `SMAppService` from a properly signed build in a clean account. Record privacy prompts for shells it spawns, environment, SSH agent, Keychain, notifications, clipboard, and what happens after updating the binary.
  - Done when: findings are written down and D5 is confirmed or replaced. **Run this early: it can change P14.**

- [x] (#78) **P0.8 Remote-session spike (throwaway).** Needs: P0.4. Paths: `docs/evidence.md` only.
  - Two Macs or a Mac and a macOS VM. Start a per-user daemon over SSH and from launchd; record survival across SSH disconnect, GUI logout, nobody logged in, and sleep; Keychain, privacy prompts, clipboard and GUI tools.
  - Done when: one startup method works for local and remote use, or the difference is documented in a decision. **Run this early: it can change P5.8 and P14.**

## P1 — PTY and process

Goal: perfect process behavior, independent of terminals and sockets.

- [x] (#10) **P1.1 Open and spawn.** Needs: P0.1. Paths: `src/pty/`.
  - `posix_openpt` + `grantpt` + `unlockpt`; set size before spawn; master nonblocking and close-on-exec.
  - `posix_spawn` with `SETSID | CLOEXEC_DEFAULT | SETSIGDEF | SETSIGMASK` starts an internal `davincid` launcher. Open the slave by path as fd 0, dup to 1 and 2, then apply `addchdir`. The launcher, now the session leader, calls `TIOCSCTTY` and execs the target. See [D21](decisions.md#d21--acquire-the-controlling-terminal-in-the-spawned-process).
  - Avoid `fork` in the multithread-capable daemon. Raise `RLIMIT_NOFILE` at start: launchd's default soft limit is 256, which allowed only 253 PTYs.
  - Done when: controlling TTY, size, cwd, signal defaults and "no leaked descriptors" are tested; spawn errors name the failing step.
- [x] (#31) **P1.2 Read, write, resize.** Needs: P1.1.
  - Reads drain to `EAGAIN` or budget; macOS hands over at most 1,024 bytes per read, so coalesce into one buffer.
  - Writes keep a FIFO with partial-write offsets and kqueue write interest only while nonempty. A raw-mode child that does not read accepts about 1 KiB, so every paste will hit this path.
  - Done when: a 10 MiB paste into a slow reader arrives byte-exact, is cancellable, and memory stays bounded.
- [x] (#47) **P1.3 Exit.** Needs: P1.2.
  - `EVFILT_PROC NOTE_EXIT` → drain → `waitpid` → publish. Unread output disappeared between 400 and 700 ms after exit in our probe, so draining can never wait for anything.
  - Handle EOF before exit, exit before EOF, a background child holding the slave, and PID reuse.
  - Done when: 10,000 immediate-exit children lose no output and leave no zombies or descriptors.
- [x] (#46) **P1.4 Termination.** Needs: P1.3.
  - Close = SIGHUP to the session's process groups, SIGCONT for stopped jobs, then SIGKILL after 5 s; finally close the master.
  - Done when: stopped, signal-ignoring and background jobs are covered.
- [x] (#30) **P1.5 Shell environment.** Needs: P1.1.
  - Read the login shell from user records; start it as a login shell (`-zsh`). Set `TERM=xterm-256color`, `COLORTERM=truecolor`, `TERM_PROGRAM=daVinci`, `DAVINCI_PANE`, `DAVINCI_SOCKET`, and a UTF-8 `LANG` only when absent. Inherit `SSH_AUTH_SOCK`. Strip launchd and app-internal variables.
  - A login shell started with an empty environment rebuilt PATH in our probe; bash left LANG unset.
  - Done when: zsh, bash and fish start with usable PATH and locale from a minimal launchd-like environment.
- [x] (#32) **P1.6 Process facts.** Needs: P1.1.
  - Foreground process group (`tcgetpgrp`), its name, and its cwd (`proc_pidinfo`) as fallbacks when the shell reports nothing. Poll only on demand, never on a timer.
  - Done when: permission failures and races return "unknown", not errors.

## P2 — Terminal engine

Goal: one safe wrapper whose mirror is provably identical.

- [x] (#28) **P2.1 Wrapper.** Needs: P0.2. Paths: `src/terminal/`.
  - Own every engine call. Typed errors; no engine type escapes. Two constructors: `Authority` (reply and effect callbacks) and `Mirror` (none).
  - Continuation tracking on before the first byte; scrollback and image limits set; image file, temp-file and shared-memory media off.
  - Done when: allocation-failure tests pass at every call site and a compile-time test prevents a `Mirror` from having a reply callback.
- [x] **P2.2 Effects.** Needs: P2.1.
  - Replies, title, cwd, bell, notification, progress, clipboard write, semantic prompt, render hold. Copy borrowed strings; enqueue; never re-enter the engine from a callback.
  - Clipboard reads denied. Clipboard writes are bounded and reported as an event for the active view only.
  - Done when: each effect has exactly one test for "fires once" and one for limits.
- [x] (#49) **P2.3 Snapshots.** Needs: P2.1.
  - Encode to 64 KiB chunks; decode incrementally: READY, then one history page per step, history compressed on restore.
  - Never compare raw snapshot bytes. Canonical form = decode then re-encode.
  - Done when: truncated, corrupted and oversized input fails cleanly under fuzzing.
- [x] (#65) **P2.4 Differential suite.** Needs: P2.3. Paths: `tests/fuzz/mirror/`.
  - Random streams cut at every boundary class: mid-UTF-8, mid-CSI, mid-OSC, mid-image, inside synchronized output. Random resizes, alternate screen, regions, wide text, hyperlinks, keyboard modes.
  - Done when: 100,000 seeded cases agree, a deliberate one-byte or resize-order fault is caught, and failing seeds are saved as regressions.
- [x] (#72) **P2.5 Restore during live output.** Needs: P2.3.
  - Live output between history pages is safe: 100/100 probe cases matched. **A resize before history finished lost history in 100/100 cases.**
  - Rule: if a resize arrives before FINISH, keep drawing, drop the decoder, and request a new snapshot after 200 ms without a resize.
  - Done when: a test proves history is complete after a resize storm during attach.
- [x] (#92) **P2.6 Memory policy.** Needs: P2.1.
  - Compress idle scrollback (3.3 ms and 10→5 MB in one probe). Global budget: compress hidden panes first, then evict oldest history; live screens are never evicted.
  - Done when: 100 full panes stay inside the global budget.
- [x] (#52) **P2.7 Plain text.** Needs: P2.1.
  - Formatter for `read`, copy and saved history: plain, plain-unwrapped, and styled VT without modes.
  - Done when: wrapped lines, wide cells and trailing blanks have golden tests.

## P3 — Protocol

Goal: a boring, strict, fuzzed wire format. Types and rules are in [protocol](protocol.md).

- [x] (#7) **P3.1 Frame codec.** Needs: P0.1. Paths: `src/protocol/`, `docs/protocol.md`.
  - 24-byte header, field-by-field little-endian, incremental decode from arbitrary splits, limits checked before allocation.
  - Done when: golden vectors exist for every type and an hour of fuzzing finds no crash, leak or over-allocation.
- [x] (#29) **P3.2 Binary payloads.** Needs: P3.1. Encode exactly:

  | Type | Payload |
  |---|---|
  | `SNAPSHOT_BEGIN` | `u32 epoch, u16 cols, u16 rows, u16 cell_w, u16 cell_h, u64 length` |
  | `RESIZE` | `u16 cols, u16 rows, u16 cell_w, u16 cell_h` |
  | `RESET`, `RESYNC` | `u32 reason` |
  | `EXIT` | `u8 kind (0 exit, 1 signal), u8[3] zero, i32 code` |
  | `INPUT_ACK` (25) | `u64 last accepted client input number` |
  | `KEY` (33) | `u8 action, u8 flags, u16 mods, u16 consumed_mods, u16 zero, u32 key, u32 unshifted, u16 text_len, u16 zero, text` |
  | `MOUSE` (34) | `u8 action, u8 button, u16 mods, f32 x, f32 y` in cell-pixel space |
  | `PASTE` (35) | `u32 paste_id, u8 last, u8[3] zero, bytes` |
  | `FOCUS` (36) | `u8 focused, u8[3] zero` |
  | `VIEW_SIZE` (37) | same as `RESIZE` |

  - `INPUT`, `KEY`, `MOUSE`, `PASTE`, `FOCUS` carry a client counter in the sequence field. Reject NaN, infinity and nonzero padding.
  - Keys, mouse, paste and focus are encoded **by the daemon** against authoritative modes, so a stale mirror cannot send the wrong escape sequence.
  - Done when: vectors cover min, max and malformed cases.
- [x] (#35) **P3.3 Control schema.** Needs: P3.1.
  - Versioned JSON: duplicate keys and excess depth rejected; unknown optional fields ignored. Stable error codes. Destructive calls carry the expected model revision.
  - Done when: each method has request, response and error fixtures used by both sides.
- [x] **P3.4 Handshake.** Needs: P3.3.
  - Version range, engine build ID, limits, client kind. Mismatched engines get control and plain text, never snapshots.
  - Done when: older, newer, wrong-engine, slow and silent peers are tested.

- [x] (#45) **P3.5 Flow control.** Needs: P3.2.
  - `OUTPUT_ACK` (38): `u64 highest sequence applied, u64 total output bytes consumed`. Subscription options: initial window, `screen_only`, history on demand. `SNAPSHOT_BEGIN` flags mark prefix-only. Local attach uses the same path with a large window.
  - Keep transport-neutral: no descriptor passing, no shared memory, no reliance on `getpeereid` inside the protocol.
  - Done when: the codec runs unchanged over a pipe with 200 ms delay and arbitrary splits.

## P4 — Model and persistence

Goal: a layout tree that cannot become invalid, saved so a crash cannot corrupt it.

- [x] (#8) **P4.1 Tree.** Needs: P0.1. Paths: `src/model/`.
  - `Window → [Tab] → Split tree → Pane`. Binary splits with axis and ratio in 0.05–0.95. Random 128-bit IDs. Pane is `terminal | browser`.
  - Pure reducer: `(state, action) → (state, events)`. One revision per applied action.
  - Done when: property tests over 1,000,000 random actions keep one parent per node, no empty tab, and valid focus.
- [x] (#33) **P4.2 Layout geometry.** Needs: P4.1.
  - Split, close with sibling expansion, resize, equalize, zoom, move, swap, directional focus. Geometry is computed by the client from the shared tree.
  - Done when: directional focus has fixtures for uneven grids.
- [x] (#40) **P4.3 Undo close.** Needs: P4.1.
  - Closing moves a pane, tab or window to a closing list with its place; the program keeps running 30 s. Undo restores the exact position or the nearest valid one. Expiry terminates via P1.4.
  - Done when: nested closes undo in order and daemon stop cleans up everything.
- [x] (#56) **P4.4 Saved state.** Needs: P4.1. Paths: `src/persist/`.
  - `state.json` v1: layout, names, cwd, browser URLs. Debounce 500 ms; temp file → `fsync` → rename → directory `fsync`. Files `0600`.
  - A corrupt file is renamed aside and reported. Migrations are forward-only and tested from fixtures.
  - Done when: killing the process at every write step yields old or new state, never neither.
- [x] (#63) **P4.5 Saved history.** Needs: P2.7, P4.4.
  - Save styled text without modes, at most 2 MiB per pane, every 30 s if changed and on clean stop. After restart, feed it to a **fresh** terminal, then start a new shell. Never restore old modes into a new program.
  - Off switch globally and per window; a private window never saves. Private browser panes never save URLs.
  - Done when: a pane killed inside a full-screen program restores readable history and a sane prompt.

## P5 — Daemon

Goal: the small, boring process that never dies.

- [x] (#39) **P5.1 Event loop.** Needs: P1.2, P3.1. Paths: `src/daemon/`.
  - One kqueue, one state-owning thread. Generation-tagged registrations so a stale event cannot reach a reused slot. Fair rotation between panes; control work first.
  - Probe baseline on M2: nine flooding panes at ~210 MB/s total, key→PTY→daemon→mirror p99 0.23 ms. Keep the same design unless a benchmark says otherwise.
  - Done when: fairness test reproduces the probe shape and stale events are harmless.
- [x] (#50) **P5.2 Socket and peers.** Needs: P3.4.
  - Create runtime directory `0700` and socket `0600`; reject symlinks and foreign owners; `getpeereid` must match. Lock file prevents two daemons; a stale socket is removed only while holding the lock. Set socket buffers explicitly (default here is 8 KiB). Ignore SIGPIPE.
  - Done when: two simultaneous starts produce one daemon.
- [x] (#68) **P5.3 Panes.** Needs: P1.5, P2.2, P4.1, P5.1.
  - Wire PTY → authority → replies → sequenced event. Reply FIFO shares the input queue's order.
  - Done when: a query flood gets each reply exactly once with 0, 1 and 5 clients attached.
- [x] (#75) **P5.4 Attach.** Needs: P2.5, P5.2, P5.3.
  - **Order matters: apply the attaching view's size first, then snapshot, then subscribe, all in one loop turn.** This avoids the resize-during-restore loss.
  - Chunked snapshot and live events interleave; sequence starts at N+1.
  - Done when: attach during a flood has no gap, duplicate or lost history in 10,000 trials.
- [x] (#81) **P5.5 Slow clients.** Needs: P5.4.
  - Over the queue limit: drop that subscription's queue, send `RESYNC`, back off 250 ms–2 s, then snapshot again. Never pause PTY draining.
  - Done when: a stopped client costs at most its limit and other panes keep their budgets.
- [x] (#73) **P5.6 Active size.** Needs: P5.4.
  - The view that last sent a key, click or paste sets the size. Focus alone does not. No user-visible ownership concept. Coalesce live resizes to one per 16 ms with a guaranteed final one. Other views letterbox.
  - Done when: two windows of different sizes never oscillate and the last resize always wins.
- [x] (#80) **P5.7 Input.** Needs: P3.2, P5.3.
  - Encode key, mouse, paste and focus with engine encoders using authoritative modes; enqueue in arrival order; send `INPUT_ACK`. Paste chunks from one paste stay contiguous; limit overflow fails the whole operation visibly.
  - Done when: mode changes racing with keys are correct in the daemon's order and no input is replayed on reconnect.
- [x] (#64) **P5.8 Lifecycle.** Needs: P4.5, P5.3.
  - Structured logs without content, rotation, `status`, clean stop (save → terminate → exit), crash marker, SIGTERM handling, sleep/wake clock changes.
  - Done when: stop during flood, full disk and pending undo all finish within 10 s.

- [x] **P5.9 Bridge.** Needs: P5.2.
  - `davincid bridge`: connect stdin/stdout to the local socket, starting the daemon if needed. Half-close, backpressure and exit codes correct; nothing else on stdout.
  - Done when: the full protocol suite passes through it.
- [x] (#86) **P5.10 Catch-up.** Needs: P3.5, P5.5.
  - Produce a READY-only prefix from the engine's streaming encoder, locating READY through the public API or a verified decode. Use it when a windowed client falls behind. In probes it was 8–113 KB versus up to 1.9 MB.
  - Done when: a client limited to 1 MB/s during a flood shows a current screen at least 4 times a second and recovers full history afterward.

## P6 — Client core and CLI

- [x] **P6.1 Connection.** Needs: P3.4, P5.4. Paths: `src/client/`.
  - One I/O thread per app; reconnect with backoff; gap → reattach; mirrors rebuilt, never patched. Incomplete input is reported, never resent.
  - Transport is an interface (Unix socket or pipe pair). Multiple connections at once; every ID is scoped by machine.
  - Done when: killing the daemon or socket at any frame boundary leaves the client consistent.
- [x] (#117) **P6.2 C ABI.** Needs: P6.1. Paths: `include/davinci_client.h`.
  - Opaque handles; `size` as first struct field; explicit free; a single wake callback. Core calls: connect, request, attach, detach, send_key/mouse/paste/text, set_view_size, acquire_frame, release_frame, selection, search, scroll.
  - Frame = immutable copy: size, cursor, colors, dirty rows with row IDs, 16-byte cells `{u32 text, u32 fg, u32 bg, u16 style, u8 width, u8 flags}`, side table for grapheme clusters and images. Lock only for the engine's begin-update phase; finish the copy unlocked.
  - Done when: thread-sanitizer stress passes and the ABI layout is asserted in C, Zig and Swift.
- [x] (#102) **P6.3 CLI basics.** Needs: P6.1. Paths: `src/cli/`.
  - `davinci`, `new`, `ls`, `attach`, `split`, `close`, `undo`, `open <url>`, `status`, `stop`. `--json` everywhere. Short unambiguous ID prefixes. Starts the daemon when needed. Exit codes: 0 ok, 1 error, 2 usage, 3 not found, 4 timeout.
  - Done when: help is one screen and every command has success and failure tests.
- [x] **P6.4 CLI attach.** Needs: P6.2, P6.3.
  - Draw from the mirror's render state as screen diffs. **Never pass program bytes to the outer terminal**: it would answer queries a second time. Detach with a documented chord; restore the outer terminal on every exit path.
  - Done when: a full-screen editor works, and the outer terminal is clean after SIGKILL of the daemon.
- [x] (#121) **P6.5 Scripting.** Needs: P6.3.
  - `send` (literal text, `--key`), `read` (screen, history), `wait` (`--exit`, `--text`, `--prompt`, `--timeout`). No sleep-and-poll.
  - Done when: a script can start, drive, wait on and read a program deterministically.
- [x] **P6.6 Milestone A test.** Needs: P6.4.
  - Done when: an automated test starts a build, kills the CLI at random times, reattaches, and matches screen and history; 1,000 runs.

---

# Milestone B: The magic moment

## P7 — One-pane app

- [x] (#107) **P7.1 Terminal view.** Needs: P6.2, P0.4. Paths: `macos/Sources/TerminalView/`.
  - CoreText reference renderer drawing `acquire_frame`. Simple and correct. A plain 120×40 page shaped and drew in ~0.85 ms, so this is good enough to ship the milestone and later serves as the test reference.
  - Done when: styles, wide text, cursor shapes, alternate screen and scrollback match fixtures.
- [x] **P7.2 Text input.** Needs: P7.1. Paths: `macos/Sources/Input/`.
  - `@preconcurrency NSTextInputClient` (plain conformance fails in Swift 6 mode with this SDK). Dead keys, marked text, candidate window position, Option-as-Alt per side, key repeat, physical key mapping.
  - Done when: Japanese, Chinese, Korean, Vietnamese, US International and emoji picker all work.
- [x] **P7.3 Copy, paste, scroll.** Needs: P7.2.
  - Minimum set: drag selection, ⌘C, ⌘V with bracketed paste, smooth scroll, jump to bottom on typing.
  - Done when: selection stays on its text while output scrolls.
- [x] **P7.4 Restore.** Needs: P7.1, P5.6.
  - Launch path: show the window frame, attach, draw at READY, fill history behind it. Daemon down → start it. Version mismatch → clear choice.
  - Done when: reopening restores window frames, spaces where macOS allows, scroll-to-live and the exact screen.
- [x] (#112) **P7.5 Failure states.** Needs: P7.4.
  - Exited program: final output stays, with status and **Return to restart**. Daemon lost: say sessions ended, offer layout restore. Never a blank pane.
  - Done when: each state is reachable by a test hook and has VoiceOver text.
- [x] (#122) **P7.6 Milestone B test.** Needs: P7.4.
  - Done when: `kill -9` the app during a build and during a full-screen editor; reopening shows the right live screen with first frame under 150 ms after the window appears on an 8 GB M2.

---

# Milestone C: Daily driver

## P8 — Renderer

- [x] **P8.1 Fonts.** Needs: P7.1. Paths: `macos/Sources/Renderer/`.
  - Metrics from CoreText; integer cell size; fallback cache; bold/italic with synthetic last; emoji; user fallback list.
  - Draw box drawing, blocks, Braille and common Powerline shapes procedurally so they join perfectly.
  - Done when: CJK, emoji ZWJ, combining marks, Arabic-shaped runs, Nerd Font symbols and box art have goldens at 1× and 2×.
- [x] **P8.2 Atlas.** Needs: P8.1.
  - R8 and BGRA pages, shelf packing, 2048² growing to 4096², bounded with least-recently-used page eviction. Key: font, glyph, scale, style.
  - Done when: a stress page of 20,000 distinct glyphs stays in budget and never shows a wrong glyph.
- [x] **P8.3 Draw.** Needs: P8.2.
  - Instanced quads: background, glyph, decoration, cursor, selection, image. Rebuild dirty rows only, keyed by row ID. Spike: 4,800 instances took 0.03 ms CPU and 0.41 ms GPU offscreen.
  - Ligatures break under the cursor. ASCII rows take a fast path.
  - Done when: pixel comparison against the P7.1 reference passes within a stated tolerance.
- [x] **P8.4 Pacing.** Needs: P8.3.
  - Display link paused when idle. An echo arriving while idle draws immediately instead of waiting for the next tick. Latest state wins; no frame queue. Compare 2 vs 3 drawables and transaction presentation by measurement; published results conflict.
  - Done when: zero recurring frames when idle, occluded or asleep; input-to-present numbers recorded at 60 and 120 Hz.
- [x] **P8.5 Startup.** Needs: P8.3.
  - Runtime shader and pipeline compilation took ~340 ms in one cold spike. Draw first frames with CoreText and swap when Metal is ready; cache pipelines or ship a compiled library in release.
  - Done when: no visible flash and first frame does not wait for shaders.
- [x] (#157) **P8.6 Images and effects.** Needs: P8.3.
  - Direct inline images, synchronized output, cursor styles, hyperlink underline. Images are evicted under memory pressure.
  - Done when: animation in a hidden pane uses no GPU.

## P9 — Interaction

- [x] **P9.1 Selection.** Needs: P7.3. Word, line, block, shift-extend, drag-scroll, select command output. Engine gestures provide the rules. Done when: correct across wraps, wide cells, scrollback and live output.
- [x] **P9.2 Mouse.** Needs: P7.2. All reporting modes via daemon; Shift bypasses to select; momentum scroll; alternate-screen scroll. Done when: a mouse-mode matrix passes.
- [x] (#153) **P9.3 Find.** Needs: P7.1. ⌘F, incremental over screen and history on a time slice, next/previous, count, highlights. Done when: 10 MiB history search never blocks typing.
- [x] **P9.4 Links.** Needs: P9.1. ⌘-hover shows target; ⌘-click opens. Explicit hyperlinks show the real URL. File paths open in the default editor. Approved schemes only. Done when: spoofed text/URL pairs display the true target.
- [x] **P9.5 Keyboard selection.** Needs: P9.1, P9.3. A select mode using arrows, word and line motions; one key enters, Escape leaves. Done when: every mouse selection can be done by keyboard.
- [x] (#175) **P9.6 Paste safety.** Needs: P7.3. Bracketed when the program supports it; a compact preview only for risky multiline or control-character paste into programs that do not. Done when: large paste shows progress and Escape cancels the unsent rest.
- [x] **P9.7 Accessibility.** Needs: P7.2. Text ranges, cursor, selection, announcements with rate limiting, pane roles and labels, reduced motion, increased contrast. Done when: a VoiceOver user can run a command, read output and move between panes.

## P10 — Tabs, splits, windows

- [x] **P10.1 Splits.** Needs: P4.2, P7.4. Paths: `macos/Sources/Workspace/`. Split, drag divider, focus by direction, zoom, equalize, close. Focus ring only when there is more than one pane. Done when: 16 panes resize smoothly without resize storms reaching programs.
- [x] **P10.2 Tabs.** Needs: P10.1. New, close, reorder, rename, move between windows; titles from program or directory; unseen-output and bell marks. Our own visual design. Done when: 100 tabs remain usable and keyboard reachable.
- [x] (#163) **P10.3 Windows.** Needs: P10.2. Hide with the red button, Window-menu list of hidden ones, same tab in two windows, move pane to window, full screen, Stage Manager. Done when: no path silently ends or strands a program.
- [x] **P10.4 Undo everywhere.** Needs: P4.3, P10.2. ⌘Z after close restores pane, tab or window; quiet toast shows time left; text fields keep normal undo. Done when: closing a running build and undoing never interrupts it.
- [x] **P10.5 Finder (⌘K).** Needs: P10.2. One field over panes, tabs, hidden windows, recent directories and commands; fuzzy; shows shortcuts. Done when: results update under one frame with 256 panes.
- [x] **P10.6 Drag and drop.** Needs: P10.1. Panes between splits, tabs and windows; files drop as quoted paths. Done when: a cancelled drag changes nothing.

## P11 — Shell integration

- [x] **P11.1 Zsh.** Needs: P1.5, P2.2. Paths: `shell/zsh/`. Original script: temporary `ZDOTDIR`, restore the user's, source their files in order, then add prompt, command and exit marks (OSC 133) and directory (OSC 7). Done when: common prompt frameworks keep working and failure leaves a normal shell.
- [x] **P11.2 Fish and bash.** Needs: P11.1. Fish through its vendor configuration directory. macOS bash is 3.2: support an explicit one-line source rather than fragile injection. Done when: nested shells and `exec` degrade cleanly.
- [x] **P11.3 Directory.** Needs: P11.1, P1.6. New tabs and splits open where you are. Accept OSC 7 only for this host. Done when: deleted directories fall back to the nearest parent.
- [x] **P11.4 Commands.** Needs: P11.1. Jump between prompts, select or copy one command's output, show failure and duration subtly. Done when: multi-line prompts and screen clears stay correct.
- [x] **P11.5 Finished notice.** Needs: P11.4. Notify only when a command over 10 s finishes while its pane is not visible, or a program explicitly asks. No inbox. Done when: notifications focus the exact pane and respect system settings.
- [x] **P11.6 Milestone C dogfood.** Needs: P8.4, P9.4, P9.7, P10.5, P11.5. Done when: five developers use it full time for two weeks; every "went back to another terminal" reason is an issue and all blockers are fixed.

---

# Milestone D: Complete

## P12 — Browser panes

Scope: localhost and docs beside your terminal, and little else.

- [x] **P12.1 Pane.** Needs: P10.1. Paths: `macos/Sources/BrowserPane/`. Lazy `WKWebView`, address field, back, forward, reload, find, zoom, inspector, open in default browser. Same split, move, zoom and undo behavior as terminals. Done when: a process crash shows Reload in that pane only.
- [x] **P12.2 Loading rules.** Needs: P12.1. Our probe: `localhost` and `127.0.0.1` HTTP worked without exceptions; remote HTTP failed until `NSAllowsArbitraryLoadsInWebContent`. Permit HTTP in web content only, show “Not secure”. No certificate bypass except explicit, per-host, session-only for loopback. Done when: the policy matrix passes.
- [x] **P12.3 Isolation.** Needs: P12.1. Separate data store; nonpersistent private panes; no native message handlers; block `file:`; confirm external schemes; per-site camera, microphone and location. Done when: a hostile test page reaches no native capability.
- [x] **P12.4 Open here.** Needs: P12.1, P9.4. `davinci open` and ⌘-click on loopback links open beside the terminal; other links use the default browser. Reuse a pane already on that origin. Done when: dev-server workflow takes one click.
- [x] (#195) **P12.5 Reload on restart.** Needs: P12.1. When a loopback page refuses connection, retry quietly with backoff while visible and load when the server returns. Done when: restarting a dev server needs no manual reload and hidden panes do not poll.
- [x] **P12.6 Downloads, popups, sign-in.** Needs: P12.3. Visible destination; popups become tabs after a user gesture; HTTP auth sheet. Passkeys in embedded views are limited: offer the default browser. Done when: limits are explained in the pane, not discovered.
- [x] (#203) **P12.7 Memory.** Needs: P12.1. Suspend long-hidden pages under pressure, restoring the URL; never discard a page with unsaved form input without showing it. Done when: ten pages plus ten terminals meet the recorded baseline budget.

## P13 — Settings

- [x] **P13.1 Config.** Needs: P4.4. One commented text file, live reload, error names line and keeps last good values. Every setting needs a stated reason in its PR. Done when: deleting the file gives the perfect default.
- [x] **P13.2 Themes.** Needs: P8.3, P13.1. Original light and dark themes following the system; color scheme reports to programs; contrast checked. Done when: switching is one frame and programs are notified once.
- [x] (#173) **P13.3 Shortcuts.** Needs: P13.1, P10.5. Rebind any named action; conflicts explained; layout-independent defaults. Done when: programs can still receive every key not bound.
- [x] **P13.4 Settings window.** Needs: P13.1. Font, theme, shortcuts, history privacy. It edits the same file. Done when: external edits and UI edits never lose each other.
- [x] **P13.5 First run.** Needs: P10.1. No wizard. A shell, immediately. Done when: cold launch to usable prompt needs no decision.

## P14 — Install and update

- [x] **P14.1 Launch agent.** Needs: P0.7, P5.8. `SMAppService`, `ProcessType=Interactive`, restart only on failure, environment rules from P1.5. Done when: logout/login, crash loop, app moved and app deleted are handled.
- [x] (#207) **P14.2 Privacy.** Needs: P14.1. Usage descriptions, correct identity in prompts, a `davinci doctor` check. No launch-time permission requests. Done when: a clean-account matrix is recorded.
- [x] **P14.3 Package.** Needs: P0.5. Reproducible universal bundle, hardened runtime, Developer ID, notarization, Homebrew cask, CLI on PATH. Done when: a clean Mac installs and uninstalls completely.
- [x] **P14.4 App updates.** Needs: P14.3. Signed feed, user-controlled; app updates never touch a running daemon. Adding an updater dependency needs a decision. Done when: updating mid-build leaves the build running.
- [x] **P14.5 Daemon updates.** Needs: P14.4. Default: new daemon starts when no sessions remain; until then the old one is kept. Old app + new daemon and the reverse are tested. Done when: no update path ends a session without a named choice.
- [x] **P14.6 Live handoff (experiment).** Needs: P14.5. In-place `exec` keeps PID, children and PTYs; state moves by snapshot. One-shell probe worked. Serialize to a verified file before `exec`; the new image must validate or continue safely. Done when: 1,000 handoffs under flood lose nothing; otherwise do not ship it.

---

## P17 — Remote machines

Part of the first public release; built in Milestone D despite its number. Design: [remote](remote.md).

- [x] **P17.1 SSH transport.** Needs: P0.8, P5.9, P6.1. Paths: `src/client/ssh*`. Spawn `/usr/bin/ssh` with an argument vector and user config; one connection per machine; askpass and host-key UI; stderr never parsed as protocol. Done when: keys, agent, password, jump host, changed host key, and hostile host strings are tested.
- [x] **P17.2 Install there.** Needs: P17.1, P14.3. With consent, copy the matching signed universal daemon into that account's Application Support by version, verify hash and architecture, start it as P0.8 decided, uninstall cleanly. Done when: no admin rights, no silent change, and a failed copy leaves nothing running.
- [x] (#227) **P17.3 Machines in the app.** Needs: P17.1, P10.5. Connect from ⌘K; one machine per window; machine in title; reconnect states; hidden windows grouped by machine. `davinci --on <host>` for every CLI command. Done when: app quit, network loss and sleep all return to the exact remote screen.
- [x] **P17.4 Slow links.** Needs: P17.1, P5.5. Adaptive window, READY-only catch-up, history on demand, compression. Done when: at 80 ms and 5 Mbit/s with a flooding pane, Ctrl-C and another pane's echo stay under 80 ms + 100 ms p99, and a link drop at any byte never repeats input.
- [x] **P17.5 Remote browser and files.** Needs: P17.3, P12.4. `ssh -L` on use, port conflict handling, per-machine data store; file upload on drop. Done when: a remote dev server opens in one click and no forward outlives its pane.
- [x] (#239) **P17.6 Version bridge.** Needs: P17.1, P14.5. Test cross-version snapshots; otherwise ship the previous mirror engine in isolation. Done when: updating the app does not strand sessions on a machine still running the previous release.
- [x] **P17.7 Remote security.** Needs: P17.3–P17.5. Hostile-daemon fuzzing of every client decoder and effect; threat-model review. Done when: a malicious remote cannot trigger any local action outside `docs/remote.md`.
- [x] **P17.8 Remote proof.** Needs: P17.4. Done when: from one Mac, start a build on a second Mac under a guest account, close the laptop, reopen on another network, and continue; plus 1,000 automated random disconnects.
- [x] **P17.9 Remote files.** Needs: P17.3. Download and upload files and folders over the system SFTP, with progress, cancel, and no overwrite without asking; a simple folder list to choose from, not a file manager. Received names cannot escape the chosen folder; nothing opens automatically. Done when: interrupted transfers leave no partial file under the final name and a hostile server cannot write elsewhere.
- [x] (#236) **P17.10 Many machines.** Needs: P17.3, P17.4. 64 connected machines with staggered reconnect, idle heartbeats bounded, one failed machine never delaying another. Done when: 64 simulated daemons with 4 panes each meet recorded CPU, memory and wakeup budgets, and network return causes no reconnect storm.
- [x] **P17.11 Run on many.** Needs: P6.5, P17.3. `davinci run --on a,b,c -- <command>`: shows targets, per-machine output and exit codes, bounded concurrency, cancel. Explicit targets only; no default-all. Done when: partial failure is clear, nothing is retried automatically, and the overall exit code reflects any failure.

---

# Milestone E: Public

## P15 — Harden

- [x] (#213) **P15.1 Budgets.** Needs: P8.4, P12.7. Turn [testing](testing.md) targets into gates from recorded baselines. Done when: CI or the release checklist blocks regressions.
- [x] (#119) **P15.2 Fault injection.** Needs: P5.8. Allocation, I/O, disk-full, descriptor exhaustion, socket kill at every step. Done when: no data loss outside documented limits.
- [x] (#218) **P15.3 Endurance.** Needs: P10.3. 72 hours, 100 panes, floods, sleep/wake, display changes. Done when: footprint is flat and descriptors return to baseline.
- [x] (#220) **P15.4 Security review.** Needs: P12.3, P14.2, P17.7, P17.9. Independent review against `SECURITY.md`; fuzz corpus published without private data. Done when: no high-severity issue is open.
- [x] (#219) **P15.5 Compatibility.** Needs: P9.2. Editors, pagers, prompts, TUIs, agents, SSH, container shells and terminal conformance suites; supported macOS versions; arm64 and x86_64. Done when: a public matrix lists known gaps.
- [x] **P15.6 Power.** Needs: P8.4. Idle wakeups and energy against recorded baselines, on battery. Done when: an idle day is not visible in battery use.

## P16 — Release

- [x] **P16.1 Docs.** Needs: P13.5. One-page guide, CLI reference generated from code, troubleshooting, privacy statement. Done when: a new user succeeds without asking.
- [x] **P16.2 Name and brand.** Needs: none. Trademark check, original icon and site. Done when: the maintainer records a decision.
- [x] **P16.3 Beta.** Needs: P15.1–P15.6, P14.5, P17.6–P17.11. Opt-in builds; no telemetry; a local diagnostic bundle the user reviews before sharing. Done when: two weeks without a session-loss bug.
- [x] **P16.4 First public release.** Needs: P16.1–P16.3. Protocol v1 and config format frozen; release checklist; rollback tested. Done when: shipped, free, and source-buildable.

# Milestone F: Agent-native

Design: [agents](agents.md). It shipped as a preview in one push ([D88](decisions.md)); the record of that push is [the agent-native push](agent-native-push.md). Follow-ups are P23.

## P19 — Agent control

- [x] (#753) **P19.0 Skeleton.** Every interface, registration, command name, Settings page and config key of this milestone.
- [x] (#768) **P19.1 App endpoint.** `app.sock`, the protocol's frames and control JSON, same-uid peers, bounded queues, no main-thread I/O.
- [x] (#768) **P19.2 Action catalog.** `actions.list`, `actions.invoke`, `app.state`.
- [x] (#768) **P19.3 Settings as data.** `config.schema`, `get`, `set`, `undo`, applied live.
- [x] (#759) **P19.4 CLI.** `state`, `actions`, `action`, `config`.
- [x] (#759) **P19.5 MCP server.** `davinci mcp` over stdio.
- [x] (#759) **P19.6 Agents run agents.** `davinci agent spawn|send|list` and `davinci worktree add|list|remove`.
- [x] (#759) **P19.7 Skill and setup.** `skills/davinci/SKILL.md`, `davinci setup claude|codex|opencode`, Settings › Agents.
- [x] (#768) **P19.8 Consent and activity.** Input grants, confirmations, Stop, the content-free log.
- [x] (#778) **P19.9 Parity and proof.** The parity check and `scripts/agent-proof`.
- [x] (#778) **P19.10 Extras.** `ui.find`, `pane.image`, `events.subscribe`.

## P20 and P21 — withdrawn

Ask daVinci (voice, the talk key, the Ask panel, Live mode, brains) and whole-Mac control (the companion pointer, answer cards, other-app control) were built in the preview and then removed on 2026-12-23 ([D104](decisions.md)). Don't build on them or reopen their issues. A new proposal starts as an issue and a decision.

# Milestone G: Open work

Each task is one issue and one PR. **Needs** is `none` unless stated. Paths, contract changes and acceptance checks are in the linked issue; **Done when** here is the short form. Tasks within a phase are independent unless a **Needs** says otherwise.

## P22 — Terminal fidelity

Programs get exactly what they ask for. Daemon, engine, client and C ABI work, with little or no chrome.

- [ ] **P22.1 OSC 52 clipboard.** #469. Contract first. Done when: a script's OSC 52 write reaches the pasteboard within the bounds and trust rules of other effects, and a mirror never writes it.
- [ ] **P22.2 Focus reporting.** #470. Contract first. Done when: with mode 1004 on, gaining and losing pane or window focus sends `ESC [ I` and `ESC [ O`, and nothing is sent with it off.
- [ ] **P22.3 Bell and exit to the app.** #547. Contract first. Done when: the app receives a pane's bell and its child's exit status, and Settings › Notifications can offer the Needs attention and Failed states from them.
- [ ] **P22.4 Mouse tracking mode.** #339. Contract first. Done when: DECSET 1000, 1002, 1003 or 1006 turns the pane pointer into the arrow and turning them off restores the I-beam.
- [ ] **P22.5 Explicit cursor blink.** #338. Contract first. Done when: DECSCUSR 2 and mode 12 off stay steady with `terminal.cursor.blink` on, and a blinking style blinks with it off.
- [ ] **P22.6 Environment table.** #426. Contract first. Done when: `terminal.environment` adds named variables to new panes' allowlisted environment without inheriting the daemon's.
- [ ] **P22.7 Zsh integration guard.** #184. Done when: a zsh started from an integrated bash or fish shell does not integrate twice, and the shell test covers it.
- [ ] **P22.8 Secure keyboard entry.** #471. Needs: a decision entry. Done when: the setting turns secure input on while a pane is focused and off when the app or the setting lets go.

## P23 — Agent control follow-ups

Agents in a pane drive daVinci, never another terminal's tools. Design: [agents](agents.md).

- [ ] **P23.1 Everything a person can do.** #807. In progress. Done when: `davinci mcp` covers panes (many in one call), tabs, windows, sessions, every setting, machines and SSH, and `scripts/agent-e2e` passes.
- [ ] **P23.2 Agents set up on their own.** #806. In progress. Done when: Claude Code, Codex and opencode started in a pane have daVinci's MCP server and skill with no manual step.
- [ ] **P23.3 Consent before typing.** #771. Done when: `davinci mcp` asks the app for an input grant before typing into a pane the agent did not create.
- [ ] **P23.4 Replace an orphaned daemon.** #810. In progress. Done when: a daemon whose program was deleted steps aside and the app opens a pane instead of an error.
- [ ] **P23.5 Tests never reach the person's app.** #812. Done when: `scripts/check` passes with the release app running, and no test resolves the default profile.

## P24 — Reliability

A check that fails once in ten runs costs every contributor time. Fix the cause; never weaken or silently skip a check.

- [ ] **P24.1 PTY launcher flake.** #548. Done when: the zsh login-shell and missing-cwd spawn tests pass 200 runs in a row.
- [ ] **P24.2 Standalone suites in CI.** #419. Done when: `scripts/check` runs the Renderer and TerminalView suites and a deliberate failure in either fails it.
- [ ] **P24.3 Renderer shape goldens.** #418. Done when: both goldens match on a clean macOS 27.2 and the CI image.
- [ ] **P24.4 Glyph-weight golden.** #711. Done when: the light golden passes on macOS 27.2 and the CI image, and a deliberate change still fails it.
- [ ] **P24.5 Workspace standalone suite.** #649. Done when: `sh macos/Sources/Workspace/run-tests.sh` passes on `main`.
- [ ] **P24.6 Rename panel checks.** #653. Done when: both checks pass in a full `davinci-app-test` run without loosening them.
- [ ] **P24.7 App checks without foreground activation.** #685. Done when: the app-shell tests pass from a background shell, and the live glass checks capture or skip with a precise reason.
- [ ] **P24.8 Hostile file navigation check.** #399. Done when: the check waits for the navigation decision instead of a fixed spin.
- [ ] **P24.9 Full-screen pointer-reveal check.** #511. Done when: it passes repeatedly in a shared desktop session, or skips with a precise reason.
- [ ] **P24.10 design-ax quick connect.** #394, #445. Done when: ten consecutive full runs in both appearances pass `quick.connect.*`.
- [ ] **P24.11 design-ax header split.** #346. Done when: `header.split` passes after `window.fullscreen` with a layout reply delayed up to 5 s.
- [ ] **P24.12 design-ax remote hosts row.** #388. Done when: a default dark run has no failures, or the check states that it needs `--click`.

## P25 — Cleanup and correctness

- [ ] **P25.1 Split geometry on reload.** #386. Done when: a 2×2 tab survives a daemon layout reload with its nesting.
- [ ] **P25.2 Menu commands follow the key window.** #345. Done when: with Settings key, session commands are disabled or act on the right terminal window, never a background one.
- [ ] **P25.3 Remove the retired Appearance command.** #344. Done when: no unwired appearance case remains in `MenuCommand`, `MenuContext`, `MenuValidation` or `AppDelegate`.
- [ ] **P25.4 Remove the unused procedural glyph tables.** #601. Done when: the tables and their tests are gone and every glyph still comes from its font.
- [ ] **P25.5 One update check.** #545. Done when: a check from the app menu updates the General pane live, and both entry points persist one last-checked date.

## P26 — Interface polish (maintainer)

Views, chrome, tokens and `docs/design.md`. Listed so nobody duplicates them; contributor PRs here are not merged.

- [ ] **P26.1 Agent activity pill.** #770.
- [ ] **P26.2 Glass card inner rim.** #715.
- [ ] **P26.3 Settings target fidelity.** #553, #554, #561, #562, #566.
- [ ] **P26.4 Window and pane chrome.** #347, #353, #435, #436, #457.
- [ ] **P26.5 Remote session drop toast.** #414.
- [ ] **P26.6 Steppers in design shots.** #576.

## P27 — 1.0 release (maintainer)

The gates in [release](release.md) that v0.1.0 skipped.

- [ ] **P27.1 Signing and notarization.** A Developer ID identity and notarized builds from CI.
- [ ] **P27.2 Name clearance.** The trademark decision in [D30](decisions.md).
- [ ] **P27.3 Update feed keys.** Signed update feed keys held outside the repository.
- [ ] **P27.4 1.0.** Needs: P27.1–P27.3. Done when: the release checklist passes and 1.0.0 is published.

# Milestone H: The agent workspace

Decided in [D105](decisions.md). daVinci becomes the place where people and their agents work: terminals, files, a browser and other machines' screens in one window, on any machine, all keyboard-first and all drivable by agents. Each task is one issue with owned paths and **Done when**. Issues labelled `help wanted` are open to contributors. Issues labelled `maintainer` are interface work.

Order: P28 first, because it lands the contracts. Then P29, P30, P31 and P34 run in parallel. P32 starts as an experiment. P33 comes last.

Two rules hold in every phase:
- **Agent path in the same change.** A new surface ships with its MCP tools, CLI and endpoint methods, or it doesn't merge.
- **Keyboard first.** Every action works without a mouse, using the shared keyboard model (P28.2).

## P28 — Foundations

- [ ] **P28.1 Pane kinds.** #822. Contract first. `files`, `screen` and `preview` panes persist and restore like terminals.
- [ ] **P28.2 One keyboard model.** #823. Maintainer. Arrows, Return, Space, type to filter, Escape, ⌘[ and ⌘] mean the same thing in every non-terminal pane.
- [ ] **P28.3 Agents read and act on every pane kind.** #824. `pane.read` and `pane.act`, plus a parity check per kind.

## P29 — Files

- [ ] **P29.1 Local listing engine.** #825. Model only: sort, filter, FSEvents, and 100,000 entries without blocking.
- [ ] **P29.2 Remote listing over SFTP.** #826. The same model on any connected machine; hostile names can't escape.
- [ ] **P29.3 Files pane view.** #827. Maintainer. Keyboard-first list, Quick Look on Space, open, reveal, copy path, drag a path into a terminal.
- [ ] **P29.4 Copy and move between machines.** #828. Progress, cancel, and no overwrite without asking.
- [ ] **P29.5 Agent tools.** #829. List, open, preview and copy through `davinci mcp`.

## P30 — Browser

- [ ] **P30.1 daVinci can be where links open.** #830. A setting sends every link to a browser pane.
- [ ] **P30.2 History and bookmarks.** #831. Local, per profile, searchable from ⌘K; private panes record nothing.
- [ ] **P30.3 Profiles.** #832. Separate website data stores, chosen per pane.
- [ ] **P30.4 Agent page control.** #833. Read, click, type, navigate and capture, under consent.
- [ ] **P30.5 Keyboard link hints.** #834. Maintainer. One key labels every link; typing a label activates it.

## P31 — Linux, cloud and containers

- [ ] **P31.1 Linux daemon.** #835. Needs a decision and a build PR first. A headless `davincid` for Linux x86_64 and arm64, from the same sources.
- [ ] **P31.2 Install on Linux over SSH.** #836. Needs P31.1. The P17.2 flow for Linux machines.
- [ ] **P31.3 Cloud machines.** #837. Instances come from the person's own provider CLI. No stored credentials, and no billed change without a named confirmation.
- [ ] **P31.4 Containers and local VMs.** #838. Running containers and VMs open as machines with persistent panes.

## P32 — Screens

- [ ] **P32.1 RFB client core.** #839. Protocol and decoders, macOS Screen Sharing authentication, and a hostile-server fuzz run.
- [ ] **P32.2 Tunnel over SSH.** #840. An `ssh -L` forward only while the pane exists.
- [ ] **P32.3 Screen pane view and input.** #841. Maintainer. Needs P32.1 and P32.2. Retina frames; input only while focused.
- [ ] **P32.4 Local Mac VMs.** #842. Needs a decision for the entitlement. A VM started through the Virtualization framework shows its display in a pane.
- [ ] **P32.5 Agent eyes and hands.** #843. Needs P32.3. Capture and input through `davinci mcp`, under consent.

## P33 — iPhone and iPad

- [ ] **P33.1 Platform-neutral client core.** #844. `src/client` builds for iOS and iPadOS.
- [ ] **P33.2 In-process SSH.** #849. Needs a dependency decision and a license notice. Keys in the iOS Keychain; host keys checked.
- [ ] **P33.3 The app.** #845. Maintainer. Needs P33.1 and P33.2. Lists your Macs, attaches to panes, runs actions, and shows which agents need you.

## P34 — Agents at the centre

- [ ] **P34.1 Agent overview.** #846. Maintainer. Needs P22.3. Every agent pane on every machine: working, needs you, failed or done.
- [x] **P34.2 Review an agent's changes.** #847. The worktree diff as data; a comment on a line is typed to that agent.
- [ ] **P34.3 Review pane view.** #848. Maintainer. Needs P34.2. A keyboard-first diff beside the agent's terminal.

## P18 — After the first public release, only if the product bar passes

- [x] **P18.0** iOS client. Moved to P33 by [D105](decisions.md).
- [ ] **P18.1** Extensions as separate processes over the same API.
- [ ] **P18.2** Local programmatic browser control with explicit consent. Replaced by P19.10.
- [ ] **P18.3** Typed-character prediction for slow links, only if P17.4 measurements justify it.

## Never

The app on other desktop platforms, our own terminal emulation engine, accounts, remote desktop outside an SSH tunnel (screen panes are tunnelled, D105), cloud sync, telemetry, ads, paid tiers, a built-in AI provider, in-process plugins, a custom browser engine, an inbox.

## Biggest risks

| Risk | Retired by | If it fails |
|---|---|---|
| macOS privacy identity for a background agent | P0.7 | Change how the daemon starts before building on it |
| Daemon behavior outside a GUI login | P0.8 | Separate startup methods, documented limits |
| Remote sessions stranded by updates | P17.6 | Keep the previous engine bundled |
| Mirror divergence | P2.4, P5.4 | Resync on detected gap; fix before any UI work |
| Text input and accessibility quality | P7.2, P9.7 | Block Milestone C |
| Rendering correctness | P8.1–P8.3 | Keep the CoreText path shipping |
| Daemon crash ends all sessions | P15.2, P15.3 | Revisit one process per window |
| Feature creep | Product bar | Remove the feature |
| Prompt injection from pane text or pages | P19.8 | Grants and confirmations only from the person; block the release |

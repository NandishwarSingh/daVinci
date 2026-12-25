# BrowserPane

A browser pane for the macOS app, using the system WebKit engine. The daemon
never loads a page; this target is linked only by the app.

## Shape

- `BrowserPaneView` is the AppKit surface: back, forward, reload, address,
  find, zoom, inspector and open-in-default-browser controls, plus a page host.
- `BrowserPaneController` owns one page and its state. It can be placed in a
  split like a terminal view, moved to another container without rebuilding the
  page, and restored from `BrowserPaneState`.
- `WebKitBrowserPage` wraps one `WKWebView`. The view is created on first use,
  so layout, restore and a hidden pane do not start a web content process.
- `BrowserAddress` converts typed text to a URL. HTTP(S) and `about:` are
  accepted; `file:`, `javascript:` and other schemes are rejected here.

## Behavior

- A bare host becomes `https://`; `localhost`, `127.0.0.1` and `[::1]` become
  `http://` because development servers usually have no certificate.
- Zoom is bounded to 0.5–3.0 with a 1.25 step; buttons, workspace commands and
  restored panes share the same arithmetic.
- Find calls `WKWebView`'s public find API with wrapping and a next/previous
  direction. Empty queries do nothing.
- The Web Inspector is enabled with `WKWebView.isInspectable`. WebKit has no
  public API to open its inspector programmatically; right-clicking an element
  (or the Develop menu when enabled) opens it.
- Moving a pane moves the same `NSView`; the live page and URL stay.
- Undo-close and split commands belong to P10. The pane supplies
  `snapshotState()` / `restore(_:)` so the workspace can restore it.
- Downloads get a unique, sanitized file in `~/Downloads`. The pane shows the
  folder, the current file and its result, and can reveal the finished file.
- A popup becomes a tab only when a link click caused it. The pane hands the
  request to `onOpenInNewTab` and falls back to the default browser; a script
  popup is dropped. P12.4 provides the tab host.
- HTTP Basic, Digest and NTLM challenges show a username/password sheet with a
  cancel path. Certificate challenges keep WebKit's default handling (P12.2).
- The limits bar starts visible and states the download destination, the popup
  gesture rule and the passkey/embedded sign-in limit, with
  **Open in Default Browser** and a dismiss control.

## Open here

`BrowserOrigin` and `OpenHereCoordinator` route a Command-click or an
`davinci open` request (P12.4):

- `BrowserOrigin` accepts only HTTP(S), canonicalizes the host (case, trailing
  dot, numeric IPv4, IPv6 loopback) and resolves the effective port, so
  `http://localhost` and `http://LOCALHOST:80` are one origin.
- Loopback means `localhost`, any `.localhost` name, the whole `127.0.0.0/8`
  range and `::1`. Lookalike names such as `localhost.example.com` are remote.
- With the default `OpenHereLinkPolicy.loopback`, only loopback URLs stay in
  the app; with `.all` (`browser.openLinks = "all"`), any valid HTTP(S) URL
  does. A matching URL reuses a browser pane already on that origin; otherwise
  the coordinator asks the workspace to split the terminal and load the page
  beside it. Files and non-web schemes always go to the system default
  application, and a refused pane falls back to it.
- The workspace supplies open panes and performs placement through
  `OpenHereHost`. The coordinator only decides; it never owns a pane.

## Memory

`BrowserMemoryCoordinator` releases web views for hidden pages when macOS
reports memory pressure (P12.7):

- The workspace registers each page and tells the coordinator when it is
  visible. A page that has never been seen or is on screen is never released.
- Warning pressure suspends pages hidden for 10 minutes; critical pressure
  uses 60 seconds. The intervals are policy values, and both are compared
  against the last time the page was visible.
- Before releasing anything the coordinator asks the page whether it holds
  unsaved form input. The check walks inputs, textareas, selects, checkboxes,
  contenteditable regions, file choices and same-origin frames. An unreadable
  page, a missing answer or a cross-origin frame counts as dirty.
- A dirty page stays live at every pressure level. `onKeptForUnsavedInput`
  lets the workspace say so; `onSuspend` lets it note that a page was
  reloaded to free memory.
- `WebKitBrowserPage` keeps the URL, zoom and inspector setting while the
  `WKWebView` is gone. Becoming visible again, or asking to reload, builds a
  fresh web view and reopens that URL. A pending dirty check is cancelled if
  the page becomes visible or leaves the workspace first.
- `startMonitoring` subscribes to the system pressure source. Tests and the
  workspace can also drive `handleMemoryPressure` directly.
- Suspension returns the web view and its page memory to WebKit. WebKit exits
  its content processes on its own schedule, so the pane promises that the URL
  survives, not an immediate drop in the process footprint. The measured
  ten-page baseline and budget are in [evidence](../../../docs/evidence.md).

## Failure

WebKit runs page content out of process. When that process terminates,
`WebKitBrowserPage` reports it to its own controller only. That pane shows a
full-pane **Reload** overlay and keeps its URL; every other pane is untouched.
The overlay exposes the failure text to VoiceOver and binds Return to Reload.

## Retry

When a loopback page (P12.5) fails with `NSURLErrorCannotConnectToHost`, the
controller assumes a development server is restarting. It retries the same URL
with exponential backoff, starting at 0.5 s and capped at 15 s, until a
navigation succeeds or the user reloads, stops, or navigates elsewhere. Remote
hosts and other navigation errors are never retried.

Retries run only while `isVisible` is true. Hiding the pane cancels the pending
timer but keeps the URL; showing it again retries immediately. `isRetrying`
exposes the waiting state, and the timer lives behind `BrowserReloadScheduling`
so the app test runner can fire it without waiting.

`BrowserPaneChecks.run` covers address parsing, zoom bounds, lazy creation,
navigation, find, inspector, external opening, crash isolation, reload,
restore, retry success, failure and visibility, download naming and state,
popup gestures, HTTP authentication, the limits notice, and memory pressure
across ten pages in the app test runner.

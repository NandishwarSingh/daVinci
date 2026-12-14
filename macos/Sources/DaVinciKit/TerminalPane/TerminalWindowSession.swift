import AppKit
import CDavinci
import Foundation
import Workspace

/// Resolves the local daemon socket and starts the bundled daemon when it is
/// not running. The launch agent is the installed path, but a direct start is
/// always allowed so development and first run never depend on it.
public enum TerminalDaemonLocator {
    public static var defaultSocketPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return home
            .appendingPathComponent("Library/Application Support/daVinci/run/davincid.sock")
            .path
    }

    /// The socket path a profile explicitly asked for, if any. A custom path
    /// wins even before its daemon has created the socket, so the app starts
    /// its own daemon there instead of attaching to the account default.
    public static func configuredSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        guard let custom = environment["DAVINCI_SOCKET"], !custom.isEmpty else { return nil }
        return custom
    }

    public static func candidates(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String] {
        if let custom = configuredSocketPath(environment: environment) {
            return [custom]
        }
        return [defaultSocketPath]
    }

    public static func selectedSocketPath(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        configuredSocketPath(environment: environment) ?? defaultSocketPath
    }

    public static func daemonExecutable() -> URL? {
        if let custom = ProcessInfo.processInfo.environment["DAVINCI_DAEMON"],
           !custom.isEmpty,
           FileManager.default.isExecutableFile(atPath: custom) {
            return URL(fileURLWithPath: custom)
        }
        if let directory = Bundle.main.executableURL?.deletingLastPathComponent() {
            let sibling = directory.appendingPathComponent("davincid")
            if FileManager.default.isExecutableFile(atPath: sibling.path) {
                return sibling
            }
        }
        let local = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("zig-out/bin/davincid")
        if FileManager.default.isExecutableFile(atPath: local.path) {
            return local
        }
        return nil
    }

    /// Starts the daemon unless one answers at `path`, then waits briefly for
    /// it to listen. The daemon owns the child process; this app never waits
    /// for it after launch.
    public static func ensureDaemon(at path: String) throws {
        guard shouldStartDaemon(after: probe(path)) else { return }
        guard let executable = daemonExecutable() else { throw LocatorError.daemonMissing }

        let directory = URL(fileURLWithPath: path).deletingLastPathComponent()
        try? FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let process = Process()
        process.executableURL = executable
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        // The daemon binds the socket it is given. Set it explicitly so a
        // custom profile never starts on the account default. Its environment
        // reaches every pane, so it gets the same allowlist a pane gets.
        process.environment = daemonEnvironment(
            inherited: ProcessInfo.processInfo.environment,
            socketPath: path
        )
        try process.run()

        // A stale socket file stays until the new daemon replaces it, so only
        // an accepted connection means the daemon is ready.
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if probe(path) == .listening { return }
            usleep(50_000)
        }
        throw LocatorError.startTimeout
    }

    /// What a connection attempt to the daemon socket found.
    enum SocketProbe: Equatable, Sendable {
        case listening
        case missing
        /// The file exists but nothing accepts on it: a daemon that exited
        /// without removing its socket left it behind.
        case stale
        /// Any other failure, such as a path too long for a socket address or
        /// a file the app may not open.
        case unreachable
    }

    /// A missing or stale socket needs a daemon. A new daemon takes the
    /// runtime lock and replaces a stale socket itself, the same way
    /// `davincid bridge` starts one. Any other failure is left for the
    /// client's own connect to report.
    static func shouldStartDaemon(after probe: SocketProbe) -> Bool {
        switch probe {
        case .missing, .stale: true
        case .listening, .unreachable: false
        }
    }

    /// Connects to `path` once and closes the connection straight away.
    static func probe(_ path: String) -> SocketProbe {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard !bytes.isEmpty, bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            return .unreachable
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .unreachable }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 { return .listening }
        switch errno {
        case ENOENT: return .missing
        case ECONNREFUSED: return .stale
        default: return .unreachable
        }
    }

    /// The daemon's environment reaches every pane, so it must not carry the
    /// app's inherited agent configuration, session ids or secrets. The same
    /// allowlist a pane applies is built here before the daemon starts.
    static func daemonEnvironment(
        inherited: [String: String],
        socketPath: String,
        locale: Locale = .current
    ) -> [String: String] {
        var environment: [String: String] = [
            "DAVINCI_SOCKET": socketPath,
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ]
        var hasLocale = false
        for (name, value) in inherited where !value.isEmpty {
            if name == "LANG" || name == "LC_ALL" || name.hasPrefix("LC_") || name == "TZ" {
                environment[name] = value
                if name == "LANG" || name == "LC_ALL" || name == "LC_CTYPE" {
                    hasLocale = true
                }
            } else if name == "TMPDIR" || name == "SSH_AUTH_SOCK" {
                if value.hasPrefix("/") {
                    environment[name] = value
                }
            }
        }
        if !hasLocale {
            environment["LANG"] = preferredUTF8Locale(locale: locale)
        }
        return environment
    }

    /// `<language>_<REGION>.UTF-8` when the system ships that locale, else the
    /// invariant UTF-8 default. A UTF-8 locale keeps character width correct.
    static func preferredUTF8Locale(locale: Locale) -> String {
        let language = locale.language.languageCode?.identifier ?? "en"
        let region = locale.region?.identifier ?? "US"
        let candidate = "\(language)_\(region).UTF-8"
        return FileManager.default.fileExists(atPath: "/usr/share/locale/\(candidate)")
            ? candidate
            : "en_US.UTF-8"
    }

    public enum LocatorError: Error, Sendable {
        case daemonMissing
        case startTimeout
    }
}

/// Owns one window's tab strip, its attached terminal panes and the daemon
/// control calls that create, close and reorder tabs.
///
/// Each tab gets its own streaming client because the C client owns one pane
/// subscription per handle. Control requests use short-lived sockets, so the
/// first pane may share the control client without blocking tab commands.
/// Closing a tab ends this app's subscription only; the daemon decides how
/// long the program keeps running, and this class never kills a child.
@MainActor
public final class TerminalWindowSession: NSObject {
    /// Which daemon this window drives. A remote window still speaks the same
    /// protocol; only the bytes between this Mac and the daemon travel through
    /// SSH and `davincid bridge` instead of a local Unix socket.
    public enum Endpoint: Equatable, Sendable {
        case local
        case remote(MachineHost)
    }

    public let containerView = NSView(frame: .zero)
    public let contentView: NSView = PaneContentView(frame: .zero)
    public let firstRunView = FirstRunView()
    public let paneView: TerminalPaneView
    public let client: DavinciClient
    public let endpoint: Endpoint
    /// Reports the machine state the title should show. A version mismatch is
    /// a reachable machine, so it stays connected instead of looking offline.
    public var onConnectionStateChange: ((MachineConnectionState) -> Void)?
    /// Reports a first connection that failed before the window could be shown.
    /// The cause is the same `TerminalFailure` the failure toast displays.
    public var onStartFailure: ((TerminalFailure) -> Void)?
    /// Called when the last session in this window ends. The owner closes the
    /// window; a remote controller also releases its window record.
    public var onWindowEmpty: (() -> Void)?

    /// True once the first `window.list` round trip has produced a window.
    public private(set) var isReady = false
    /// The daemon tabs currently shown, in daemon order.
    public private(set) var tabs: [TerminalTab] = []
    public private(set) var selectedTabIndex = 0
    public var tabCount: Int { tabs.count }

    public var selectedPaneID: String? {
        guard tabs.indices.contains(selectedTabIndex) else { return nil }
        let tab = tabs[selectedTabIndex]
        if let workspace = tabWorkspaces[tab.daemonTabID] {
            return workspace.view.focusedPaneID.description
        }
        return tab.paneID
    }

    public var selectedPaneView: TerminalPaneView? {
        guard let paneID = selectedPaneID else { return nil }
        return paneViews[paneID]
    }

    /// The split host for the selected tab. Tests use it to read pane
    /// rectangles without reaching into private view state.
    public var selectedWorkspaceView: SplitWorkspaceView? {
        guard tabs.indices.contains(selectedTabIndex) else { return nil }
        return tabWorkspaces[tabs[selectedTabIndex].daemonTabID]?.view
    }

    /// The selected tab's terminal panes in split traversal order.
    public var selectedTabPaneIDs: [String] {
        guard tabs.indices.contains(selectedTabIndex) else { return [] }
        let tab = tabs[selectedTabIndex]
        if let workspace = tabWorkspaces[tab.daemonTabID] {
            return workspace.view.splitLayout.paneIDs.map(\.description)
        }
        return tab.paneIDs
    }

    public func paneView(forPaneID paneID: String) -> TerminalPaneView? {
        paneViews[paneID]
    }

    /// Called after any model or selection change. Tests use it to wait for
    /// an asynchronous daemon response without polling private state.
    public var onUpdate: (() -> Void)?

    private let socketPath: String?
    /// A new window asks the daemon for its own window instead of adopting
    /// whatever `window.list` returns first. That keeps one window to one
    /// daemon window, so New Window never mirrors an existing session.
    private let forceNewWindow: Bool
    private weak var window: NSWindow?
    /// Keeps the standard window buttons on the first pane header row.
    public private(set) var chrome: WindowChrome?
    private let setupQueue = DispatchQueue(label: "davinci.terminal-setup", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "davinci.terminal-control", qos: .userInitiated)
    private var started = false
    private var connectedSocketPath: String?
    private var daemonWindowID: String?
    private var daemonRevision: UInt64 = 0
    private var paneViews: [String: TerminalPaneView] = [:]
    private var tabWorkspaces: [String: TabSplitWorkspace] = [:]
    private var primaryViewAssigned = false
    private var config: AppConfig?
    private var theme: SystemTheme?
    /// The latest `pane.info` per pane ID, for title lines.
    private var paneInfo: [String: PaneProgramInfo] = [:]
    /// Each pane's title as its mirror applied it, read on the frame path.
    /// `pane.info` still decides whether the foreground program owns a title;
    /// this only keeps that title's text current between polls.
    private var liveTitles: [String: String] = [:]
    /// How many `pane.info` answers each pane has produced. The header counts
    /// answers, not only fact changes, so a new program mark must hold for
    /// two consecutive polls before it is drawn.
    private var paneInfoAnswerID: [String: UInt64] = [:]
    /// The exact grid last declared to each pane's daemon stream. The
    /// workspace's coalesced resize requests only trigger a check; the pane
    /// view's measured size is the single authority.
    private var lastDeclaredSizes: [String: PaneViewSize] = [:]
    private var paneInfoTimer: Timer?
    /// A faster timer for panes whose program reports progress.
    private var paneProgressTimer: Timer?
    private var paneInfoInFlight = false
    private let programNamer = PaneProgramNamer()
    /// False once the daemon answers `unsupported`, so an older daemon is
    /// asked only once.
    private var paneInfoSupported = true
    /// Declares the viewer's terminal colours to the daemon. Nil until init.
    private var themeSync: TerminalThemeSync?
    /// True once an older daemon answered `unknown_method`; logged once.
    private var themeUnsupported = false
    /// The delayed progress toast for a connection that is taking a while.
    private var connectingToastWork: DispatchWorkItem?
    /// True after the daemon connection first reached ready, so a later drop
    /// is a change of state rather than the first attempt.
    private var didSeeConnected = false

    public init(
        endpoint: Endpoint = .local,
        socketPath: String? = nil,
        forceNewWindow: Bool = false
    ) throws {
        let client = try DavinciClient(onWake: {})
        self.client = client
        self.endpoint = endpoint
        self.socketPath = socketPath
        self.forceNewWindow = forceNewWindow
        self.paneView = TerminalPaneView(client: client)
        super.init()

        contentView.autoresizingMask = [.width, .height]
        containerView.addSubview(contentView)
        containerView.addSubview(firstRunView)
        paneView.frame = contentView.bounds
        paneView.autoresizingMask = [.width, .height]
        // A pane is only shown inside a workspace card. Until the first
        // workspace exists the window shows its base, so no edge-to-edge
        // terminal can flash with a smaller inset than the pane gap.
        paneView.isHidden = true
        contentView.addSubview(paneView)
        firstRunView.isHidden = true

        client.setWakeHandler { [weak self] in
            self?.refreshAll()
            self?.checkSessionConnection()
        }
        paneView.onError = { [weak self] error in
            self?.reportPaneError(error)
        }

        themeSync = TerminalThemeSync { [weak self] params in
            self?.deliverTheme(params)
        }
        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(accessibilityDisplayOptionsChanged),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )

        observeWorkspaceCommands()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        MainActor.assumeIsolated {
            paneInfoTimer?.invalidate()
            paneProgressTimer?.invalidate()
        }
    }

    public func attach(to window: NSWindow) {
        self.window = window
        containerView.autoresizingMask = [.width, .height]
        window.contentView = containerView
        let bounds = containerView.bounds
        for child in [contentView, firstRunView] {
            child.frame = bounds
            child.autoresizingMask = [.width, .height]
        }
        containerView.layoutSubtreeIfNeeded()
        window.layoutIfNeeded()
        applyWindowBase()
        if chrome == nil {
            let chrome = WindowChrome(window: window)
            chrome.onChange = { [weak self] in self?.updateWindowChromeLayout() }
            self.chrome = chrome
        }
        updateWindowChromeLayout()
        syncTheme(force: true)
    }

    /// Hand every workspace the buttons' current frame so the top row can
    /// follow the title bar when it moves.
    private func updateWindowChromeLayout() {
        for workspace in tabWorkspaces.values {
            workspace.view.windowButtonsFrame = chrome?.buttonsFrame(in: workspace.view)
        }
    }

    /// Show the first-run explanation instead of connecting straight away. The
    /// one button starts a shell; it is the only choice on a cold launch.
    public func showFirstRun(onStart: @escaping () -> Void) {
        firstRunView.onStart = onStart
        firstRunView.show()
    }

    /// Reachable from a test hook and from a remote connection failure. The
    /// failure is a toast in this window; its action runs `start()` again.
    /// A local service failure uses the owner's words for the background
    /// service; every other case uses the failure's own title and action.
    public func presentFailure(_ failure: TerminalFailure) {
        if endpoint == .local, failure.isServiceFailure {
            presentSessionFailure(
                title: "The background service is unreachable",
                detail: failure.detail,
                actionTitle: "Reconnect"
            )
        } else {
            presentSessionFailure(
                title: failure.title,
                detail: failure.detail,
                actionTitle: failure.actionTitle
            )
        }
    }

    /// Every window-level failure is one toast for this session's cause.
    private func presentSessionFailure(
        title: String,
        detail: String,
        actionTitle: String?
    ) {
        guard let window else { return }
        ConnectionToast.showFailure(
            title: title,
            reason: detail,
            actionTitle: actionTitle,
            in: window,
            cause: .session
        ) { [weak self] in
            self?.reconnect()
        }
    }

    /// Retry from a toast: show progress at once, then run the same start path
    /// that starts the daemon when it is not running.
    private func reconnect() {
        guard !started else { return }
        if let window {
            ConnectionToast.showConnecting(
                title: "Reconnecting\u{2026}",
                in: window,
                cause: .session
            )
        }
        start()
    }

    /// The C client reconnects on its own. A dropped connection still needs a
    /// toast so the window never looks frozen, and it clears when a start
    /// succeeds.
    private func checkSessionConnection() {
        guard isReady else { return }
        let state = client.connectionState
        if state == 1 {
            didSeeConnected = true
            if let window {
                ConnectionToast.dismissConnecting(cause: .session, in: window)
            }
            return
        }
        guard didSeeConnected else { return }
        presentSessionFailure(
            title: "The background service is unreachable",
            detail: "The connection to the background service was lost.",
            actionTitle: "Reconnect"
        )
    }

    /// Apply the terminal font and palette from `config.toml` to every live
    /// pane and remember it for tabs opened later.
    public func apply(config: AppConfig, theme: SystemTheme) {
        self.config = config
        self.theme = theme
        applyWindowBase()
        applyAppearance(to: paneView)
        for view in paneViews.values where view !== paneView {
            applyAppearance(to: view)
        }
        for workspace in tabWorkspaces.values {
            workspace.view.refreshHeaders()
        }
        syncTheme()
    }

    public func apply(theme: SystemTheme) {
        self.theme = theme
        applyWindowBase()
        applyAppearance(to: paneView)
        for view in paneViews.values where view !== paneView {
            applyAppearance(to: view)
        }
        syncTheme()
    }

    /// The window base is the behind-window material in the workspace, so the
    /// window itself stays clear even when the app applies a theme colour.
    private func applyWindowBase() {
        guard let window else { return }
        window.isOpaque = false
        window.backgroundColor = .clear
    }

    /// Ask the coalescer to declare the current colours to the daemon.
    private func syncTheme(force: Bool = false) {
        guard isReady, let themeSync else { return }
        guard let appearance = window?.effectiveAppearance ?? NSApp?.effectiveAppearance else {
            return
        }
        let palette = paneView.surface.renderer.palette
        let cursor = config?.cursorColor == .accent
            ? palette.cursor
            : palette.foreground
        themeSync.update(
            TerminalThemeResolver.params(
                palette: palette,
                cursor: cursor,
                background: nil,
                appearance: appearance
            ),
            force: force
        )
    }

    /// Runs on the control queue: the socket call must not touch the main
    /// thread. An older daemon answers `unknown_method`; that is not an error
    /// the user needs to see.
    private func deliverTheme(_ params: TerminalThemeParams) {
        let client = self.client
        controlQueue.async { [weak self] in
            do {
                _ = try client.request(
                    method: "theme.set",
                    params: params.jsonObject,
                    timeout: 2
                )
            } catch let DavinciClientError.daemon(code, _) where code == "unknown_method" {
                Task { @MainActor in self?.noteThemeUnsupported() }
            } catch {
                // A remote or interrupted connection keeps drawing locally;
                // the next connect or appearance hook tries again.
            }
        }
    }

    private func noteThemeUnsupported() {
        guard !themeUnsupported else { return }
        themeUnsupported = true
        FileHandle.standardError.write(
            Data("daVinci: the daemon does not support theme.set; programs use its defaults.\n".utf8)
        )
    }

    @objc private func accessibilityDisplayOptionsChanged() {
        syncTheme()
    }

    private func applyAppearance(to view: TerminalPaneView) {
        let dark = theme == .dark
        if let config {
            view.copiesOnSelect = config.copyOnSelect
            view.surface.cursorBlinkSpeed = config.cursorBlinkSpeed
            view.surface.cursorStyleOverride = config.cursorStyle
            view.surface.cursorForceStyle = config.cursorForceStyle
            view.surface.cursorUsesAccentColor = config.cursorColor == .accent
            view.surface.minimumContrastEnabled = config.minimumTextContrast
            view.surface.displayP3Enabled = config.displayP3
            // The pane card paints the paper; the terminal stays clear so the
            // header and the grid cannot composite it twice.
            view.hidesPointerWhileTyping = config.hideMouseWhileTyping
            view.apply(
                fontFamily: config.terminalFontFamily,
                fontSize: config.terminalFontSize,
                weight: config.terminalFontWeight,
                face: config.terminalFontStyle,
                lineHeightPercent: config.terminalFontLineHeight,
                theme: dark ? .dark : .light
            )
        } else {
            view.apply(theme: dark ? .dark : .light)
        }
        for workspace in tabWorkspaces.values {
            workspace.view.dimsInactivePanes = config?.paneDimInactive ?? true
            workspace.view.dimAmount = config.map { CGFloat($0.paneDimAmount) }
            workspace.view.paneMaterial =
                config?.paneMaterial == .paper ? .paper : .glass
            workspace.view.headerControlsAlways = config?.paneHeaderControls == .always
            workspace.view.paneGap = config?.paneSpacing.gap
            workspace.view.paneBackgroundColor = view.backgroundColor
        }
    }

    public func start() {
        guard !started else { return }
        started = true
        firstRunView.hide()
        scheduleConnectingToast()
        let client = self.client
        let endpoint = self.endpoint
        let forceNewWindow = self.forceNewWindow
        let path: String?
        switch endpoint {
        case .local:
            path = socketPath ?? TerminalDaemonLocator.selectedSocketPath()
        case .remote:
            path = nil
        }
        connectedSocketPath = path

        setupQueue.async { [weak self] in
            let result = Self.prepare(
                client: client,
                endpoint: endpoint,
                socketPath: path,
                forceNewWindow: forceNewWindow
            )
            Task { @MainActor in
                self?.apply(result)
            }
        }
    }

    private func apply(_ result: SetupResult) {
        started = false
        cancelConnectingToast()
        switch result {
        case let .ready(layout):
            let reattached = didSeeConnected
            isReady = true
            didSeeConnected = true
            if let window {
                ConnectionToast.dismiss(cause: .session, in: window)
            }
            if reattached {
                // A restarted daemon keeps the layout but no viewer stream
                // survives it. Reopen every pane's stream against the daemon
                // that answered this start.
                for (paneID, view) in paneViews {
                    view.begin(streamID: 0)
                    _ = attach(view, paneID: paneID)
                }
            }
            applyLayout(layout, selectLast: false)
            syncTheme(force: true)
            onConnectionStateChange?(.connected)
        case let .failure(failure):
            let presented = failure.terminalFailure
            FileHandle.standardError.write(
                Data("daVinci: terminal setup failed: \(presented.title) — \(presented.detail)\n".utf8)
            )
            if case .versionMismatch = failure {
                // The machine answered; only the engine differs.
                onConnectionStateChange?(.connected)
            } else {
                onConnectionStateChange?(.disconnected(reason: .network))
                onStartFailure?(presented)
            }
            presentFailure(presented)
        }
    }

    /// Show progress only when the start is slow enough that the empty paper
    /// would otherwise look stuck. A fast start never shows a toast.
    private func scheduleConnectingToast() {
        cancelConnectingToast()
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.started, let window = self.window else { return }
            ConnectionToast.showConnecting(
                title: "Connecting\u{2026}",
                in: window,
                cause: .session
            )
        }
        connectingToastWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + DesignTokens.Toast.connectingDelay,
            execute: work
        )
    }

    private func cancelConnectingToast() {
        connectingToastWork?.cancel()
        connectingToastWork = nil
    }

    // MARK: - Sessions

    /// Create a new session (a daemon tab) and select it. A `directory`
    /// becomes the new shell's working directory; nil leaves it to the
    /// daemon.
    public func newTab(directory: String? = nil) {
        guard isReady else {
            if !started { start() }
            return
        }
        guard let windowID = daemonWindowID else {
            createWindowWithTab(directory: directory)
            return
        }
        let client = self.client
        let index = tabs.count
        controlQueue.async { [weak self] in
            let outcome = Self.createTab(
                client: client,
                windowID: windowID,
                index: index,
                directory: directory
            )
            Task { @MainActor in self?.applyCreate(outcome) }
        }
    }

    public func closeSelectedTab() {
        guard tabs.indices.contains(selectedTabIndex) else { return }
        requestClose(tab: tabs[selectedTabIndex])
    }

    public func selectTab(at index: Int) {
        guard tabs.indices.contains(index) else { return }
        selectedTabIndex = index
        showSelectedTab(focus: true)
    }

    /// Every session's display name, in daemon order.
    public var sessionNames: [String] {
        var taken = Set<String>()
        return tabs.map { tab in
            let name = SessionNames.name(for: tab.daemonTabID, taken: taken)
            taken.insert(name)
            return name
        }
    }

    public func sessionName(at index: Int) -> String? {
        guard tabs.indices.contains(index) else { return nil }
        return sessionNames[index]
    }

    public var selectedSessionName: String? {
        sessionName(at: selectedTabIndex)
    }

    /// Rename the selected session after validating it. The chosen name is
    /// stored against the daemon tab id and the window title follows.
    public func renameSelectedSession(
        to raw: String
    ) -> Result<String, SessionNames.NameError> {
        guard tabs.indices.contains(selectedTabIndex) else {
            return .failure(.noSession)
        }
        let tabID = tabs[selectedTabIndex].daemonTabID
        var taken = Set(sessionNames)
        if let current = selectedSessionName {
            taken.remove(current)
        }
        switch SessionNames.rename(raw, for: tabID, taken: taken) {
        case let .success(name):
            // The session name belongs to the session switcher and the window
            // title. It must not become the pane's title: the header shows the
            // program's own title and working directory.
            updateWindowTitle()
            notifyUpdate()
            return .success(name)
        case let .failure(error):
            return .failure(error)
        }
    }

    private func requestClose(tab: TerminalTab) {
        let revision = daemonRevision
        let client = self.client
        controlQueue.async { [weak self] in
            let outcome = Self.closeTab(
                client: client,
                tabID: tab.daemonTabID,
                revision: revision
            )
            Task { @MainActor in
                self?.applyClose(daemonTabID: tab.daemonTabID, outcome: outcome)
            }
        }
    }

    private func createWindowWithTab(directory: String?) {
        let client = self.client
        controlQueue.async { [weak self] in
            let outcome = Self.createWindow(client: client, directory: directory)
            Task { @MainActor in self?.applyCreatedWindow(outcome) }
        }
    }

    /// The window title is the session name. It stays hidden but is what the
    /// Window menu, Mission Control and VoiceOver read.
    private func updateWindowTitle() {
        guard let window else { return }
        window.title = selectedSessionName ?? ""
    }

    // MARK: - Applying daemon results

    private func applyLayout(_ layout: DaemonTabLayout, selectLast: Bool) {
        defer { startPaneInfoPolling() }
        daemonWindowID = layout.windowID
        daemonRevision = layout.revision
        let previousSelection = selectedPaneID
        tabs = layout.tabs
        let liveTabIDs = Set(tabs.map(\.daemonTabID))
        for tabID in Array(tabWorkspaces.keys) where !liveTabIDs.contains(tabID) {
            removeWorkspace(tabID)
        }
        if selectLast {
            selectedTabIndex = max(0, tabs.count - 1)
        } else if let previousSelection,
                  let index = tabs.firstIndex(where: { $0.paneIDs.contains(previousSelection) })
        {
            selectedTabIndex = index
        } else {
            selectedTabIndex = 0
        }
        pruneDetachedViews()
        dismissControlFailure()
        showSelectedTab(focus: true)
    }

    private func applyCreate(_ outcome: CreateOutcome) {
        switch outcome {
        case let .created(tab, revision):
            daemonRevision = revision
            if let index = tabs.firstIndex(where: { $0.daemonTabID == tab.daemonTabID }) {
                tabs[index] = tab
                selectedTabIndex = index
            } else {
                tabs.append(tab)
                selectedTabIndex = tabs.count - 1
            }
            dismissControlFailure()
            showSelectedTab(focus: true)
        case let .failed(failure):
            handle(failure)
        }
    }

    private func applyCreatedWindow(_ outcome: LayoutOutcome) {
        switch outcome {
        case let .layout(layout):
            isReady = true
            dismissControlFailure()
            applyLayout(layout, selectLast: true)
        case let .failed(failure):
            handle(failure)
        }
    }

    private func applyClose(daemonTabID: String, outcome: CloseOutcome) {
        switch outcome {
        case let .closed(revision):
            daemonRevision = revision
            guard let index = tabs.firstIndex(where: { $0.daemonTabID == daemonTabID }) else {
                return
            }
            removeWorkspace(tabs[index].daemonTabID)
            tabs.remove(at: index)
            if tabs.isEmpty {
                daemonWindowID = nil
                selectedTabIndex = 0
                updateWindowTitle()
                notifyUpdate()
                closeEmptyWindow()
                return
            }
            dismissControlFailure()
            if index < selectedTabIndex {
                selectedTabIndex -= 1
            } else if index == selectedTabIndex {
                selectedTabIndex = min(index, tabs.count - 1)
            }
            showSelectedTab(focus: true)
        case let .failed(failure):
            handle(failure)
        }
    }

    private func handle(_ failure: ControlFailure) {
        FileHandle.standardError.write(
            Data("daVinci: \(failure.title): \(failure.detail)\n".utf8)
        )
        if failure.code == "revision_conflict" {
            reloadFromDaemon()
            return
        }
        showError(title: failure.title, detail: failure.detail)
    }

    private func reloadFromDaemon() {
        guard let windowID = daemonWindowID else { return }
        let client = self.client
        let preferredPaneID = selectedPaneID
        controlQueue.async { [weak self] in
            let outcome = Self.loadLayout(
                client: client,
                preferredPaneID: preferredPaneID,
                preferredWindowID: windowID
            )
            Task { @MainActor in self?.applyReload(outcome) }
        }
    }

    private func applyReload(_ outcome: LayoutOutcome) {
        switch outcome {
        case let .layout(layout):
            applyLayout(layout, selectLast: false)
        case let .failed(failure):
            showError(title: failure.title, detail: failure.detail)
        }
    }

    // MARK: - Panes and splits

    private var currentTab: TerminalTab? {
        guard tabs.indices.contains(selectedTabIndex) else { return nil }
        return tabs[selectedTabIndex]
    }

    /// Split the focused pane through `pane.split`, then add the returned pane
    /// to the tab's local tree. The daemon owns the real tree; this mirror only
    /// matches the split it just asked for.
    public func splitFocusedPane(_ direction: WorkspaceDirection) {
        guard isReady else {
            if !started { start() }
            return
        }
        guard let tab = currentTab,
              let workspace = tabWorkspaces[tab.daemonTabID],
              let focusedView = paneViews[workspace.view.focusedPaneID.description]
        else { return }

        let focused = workspace.view.focusedPaneID.description
        let size = focusedView.measuredViewSize()
        let control = client
        let endpoint = self.endpoint
        let path = connectedSocketPath
        let tabID = tab.daemonTabID
        controlQueue.async { [weak self] in
            do {
                let result = try control.request(
                    method: "pane.split",
                    params: ["pane_id": focused, "direction": direction.rawValue]
                )
                guard let newHex = result["pane_id"] as? String,
                      WorkspaceID(newHex) != nil
                else { throw DavinciClientError.invalidFrame }
                guard let paneClient = Self.makePaneConnection(endpoint: endpoint, path: path)
                else {
                    throw DavinciClientError.status(DAVINCI_OUT_OF_MEMORY.rawValue)
                }
                let stream = try paneClient.attach(paneID: newHex, size: size)
                let revision = (result["revision"] as? NSNumber)?.uint64Value ?? 0
                Task { @MainActor in
                    self?.installSplit(
                        tabID: tabID,
                        focused: focused,
                        newPane: newHex,
                        direction: direction,
                        client: paneClient,
                        streamID: stream,
                        revision: revision
                    )
                }
            } catch {
                Task { @MainActor in
                    self?.reportControlFailure("The pane could not be split", error: error)
                }
            }
        }
    }

    private func installSplit(
        tabID: String,
        focused: String,
        newPane: String,
        direction: WorkspaceDirection,
        client: DavinciClient,
        streamID: UInt64,
        revision: UInt64
    ) {
        guard let tabIndex = tabs.firstIndex(where: { $0.daemonTabID == tabID }),
              let workspace = tabWorkspaces[tabID],
              let focusedID = WorkspaceID(focused),
              let newID = WorkspaceID(newPane),
              paneViews[newPane] == nil
        else {
            try? client.detach(streamID: streamID)
            return
        }

        let view = TerminalPaneView(client: client)
        view.onError = { [weak self] error in
            self?.reportPaneError(error)
        }
        view.onFocus = { [weak self] in
            self?.paneDidBecomeFocused(newPane)
        }
        view.onMetricsChanged = { [weak self, weak view] in
            guard let self, let view else { return }
            self.declareSize(of: view, paneID: newPane)
        }
        client.setWakeHandler { [weak view] in
            view?.refresh()
        }
        observeProgramTitle(of: view, paneID: newPane)
        applyAppearance(to: view)
        view.begin(streamID: streamID)
        paneViews[newPane] = view

        do {
            try workspace.view.splitPane(
                focusedID,
                direction: direction,
                newPane: newID
            )
        } catch {
            paneViews[newPane] = nil
            try? client.detach(streamID: streamID)
            return
        }
        workspace.view.setContentView(view, for: newID)
        tabs[tabIndex].paneIDs.append(newPane)
        daemonRevision = revision
        workspace.view.flushResizes()
        if window?.isKeyWindow != false {
            window?.makeFirstResponder(view)
        }
        syncTheme()
        notifyUpdate()
    }

    /// Close the focused pane through `pane.close`. A tab's last pane becomes
    /// a tab close so the daemon never has to infer which level to remove.
    public func closeFocusedPane() {
        guard let tab = currentTab, let workspace = tabWorkspaces[tab.daemonTabID] else {
            return
        }
        let layout = workspace.view.splitLayout
        guard layout.paneCount > 0 else { return }
        if layout.paneCount == 1 {
            requestClose(tab: tab)
            return
        }

        let focused = layout.focus.description
        let expected = daemonRevision
        let control = client
        let tabID = tab.daemonTabID
        controlQueue.async { [weak self] in
            do {
                let result = try Self.closePane(
                    control,
                    paneID: focused,
                    expectedRevision: expected
                )
                let revision = (result["revision"] as? NSNumber)?.uint64Value ?? 0
                Task { @MainActor in
                    self?.finishPaneClose(
                        tabID: tabID,
                        paneID: focused,
                        revision: revision
                    )
                }
            } catch {
                Task { @MainActor in
                    self?.reportControlFailure("The pane could not be closed", error: error)
                }
            }
        }
    }

    /// Reopen the most recent close the daemon is still retaining. The
    /// daemon owns the closed layout and its programs, so this asks it to
    /// restore and then reloads the layout instead of inventing content.
    public func reopenClosedItem() {
        guard isReady else { return }
        let client = self.client
        controlQueue.async { [weak self] in
            do {
                _ = try client.request(method: "pane.undo", params: [:])
                Task { @MainActor in self?.reloadFromDaemon() }
            } catch let DavinciClientError.daemon(code, _) where code == "not_found" {
                NSSound.beep()
            } catch {
                Task { @MainActor in
                    self?.reportControlFailure("Nothing could be reopened", error: error)
                }
            }
        }
    }

    private func finishPaneClose(tabID: String, paneID: String, revision: UInt64) {
        guard let workspace = tabWorkspaces[tabID],
              let pane = WorkspaceID(paneID),
              workspace.view.splitLayout.contains(pane)
        else { return }
        try? workspace.view.closePane(pane)
        detachView(paneID: paneID)
        if let index = tabs.firstIndex(where: { $0.daemonTabID == tabID }) {
            tabs[index].paneIDs.removeAll { $0 == paneID }
        }
        daemonRevision = revision
        let focused = workspace.view.focusedPaneID.description
        if let view = paneViews[focused] {
            window?.makeFirstResponder(view)
        }
        workspace.view.flushResizes()
        dismissControlFailure()
        notifyUpdate()
    }

    public func focusDirection(_ direction: WorkspaceDirection) {
        guard let tab = currentTab, let workspace = tabWorkspaces[tab.daemonTabID] else {
            return
        }
        guard workspace.view.focus(direction: direction) else { return }
        let focused = workspace.view.focusedPaneID
        if let view = paneViews[focused.description] {
            window?.makeFirstResponder(view)
        }
        sendFocusToDaemon(focused.description)
        notifyUpdate()
    }

    public func focusPane(_ paneID: String) {
        guard let tab = currentTab,
              let workspace = tabWorkspaces[tab.daemonTabID],
              let pane = WorkspaceID(paneID),
              workspace.view.splitLayout.contains(pane)
        else { return }
        paneDidBecomeFocused(paneID)
        if let view = paneViews[paneID] {
            window?.makeFirstResponder(view)
        }
    }

    private func paneDidBecomeFocused(_ paneID: String) {
        guard let tab = currentTab,
              let workspace = tabWorkspaces[tab.daemonTabID],
              let pane = WorkspaceID(paneID),
              workspace.view.splitLayout.contains(pane)
        else { return }
        guard workspace.view.focusedPaneID != pane else { return }
        workspace.view.focusPane(pane)
        sendFocusToDaemon(paneID)
        refreshPaneInfo()
        notifyUpdate()
    }

    private func sendFocusToDaemon(_ paneID: String) {
        let control = client
        controlQueue.async { [weak self] in
            guard let result = try? control.request(
                method: "pane.focus",
                params: ["pane_id": paneID]
            ), let revision = (result["revision"] as? NSNumber)?.uint64Value
            else { return }
            Task { @MainActor in
                self?.daemonRevision = revision
            }
        }
    }

    // MARK: - Sizes

    /// The renderer's exact cell metrics in device pixels, with the backing
    /// scale they were measured at. The workspace uses this only to notice
    /// that a layout pass changed a pane; the declared grid always comes from
    /// the pane view.
    private func cellMetrics(for pane: WorkspaceID) -> WorkspaceCellMetrics {
        guard let view = paneViews[pane.description] else { return .standard }
        let metrics = view.surface.renderer.metrics
        guard metrics.cellWidth > 0, metrics.cellHeight > 0 else { return .standard }
        let scale = max(1, metrics.scale)
        return WorkspaceCellMetrics(
            cellWidth: max(1, Int((metrics.cellWidth * scale).rounded())),
            cellHeight: max(1, Int((metrics.cellHeight * scale).rounded())),
            scale: scale
        )
    }

    /// The one writer for a pane's grid. The workspace coalesces the requests
    /// and this declares the pane view's exact size at most once per change.
    private func send(_ size: WorkspacePaneSize) {
        guard let view = paneViews[size.pane.description] else { return }
        declareSize(of: view, paneID: size.pane.description)
    }

    private func declareSize(of view: TerminalPaneView, paneID: String) {
        guard view.streamID != 0 else { return }
        let viewSize = view.measuredViewSize()
        guard lastDeclaredSizes[paneID] != viewSize else { return }
        lastDeclaredSizes[paneID] = viewSize
        do {
            try view.client.setViewSize(streamID: view.streamID, size: viewSize)
        } catch let error as DavinciClientError {
            view.onError?(error)
        } catch {
            view.onError?(.status(DAVINCI_NOT_CONNECTED.rawValue))
        }
    }

    // MARK: - Commands

    private func observeWorkspaceCommands() {
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(shortcutFired(_:)),
            name: .davinciShortcutAction,
            object: nil
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(menuCommandFired(_:)),
            name: .davinciMenuCommand,
            object: nil
        )
    }

    @objc private func shortcutFired(_ notification: Notification) {
        guard window?.isKeyWindow == true,
              let action = notification.object as? ShortcutAction
        else { return }
        switch action {
        case .splitRight: splitFocusedPane(.right)
        case .splitDown: splitFocusedPane(.down)
        case .splitLeft: splitFocusedPane(.left)
        case .splitUp: splitFocusedPane(.up)
        case .closePane: closeFocusedPane()
        case .focusLeft: focusDirection(.left)
        case .focusRight: focusDirection(.right)
        case .focusUp: focusDirection(.up)
        case .focusDown: focusDirection(.down)
        case .focusNextPane: focusAdjacentPane(1)
        case .focusPreviousPane: focusAdjacentPane(-1)
        case .resizeLeft: moveDivider(.horizontal, by: -Self.dividerStep)
        case .resizeRight: moveDivider(.horizontal, by: Self.dividerStep)
        case .resizeUp: moveDivider(.vertical, by: -Self.dividerStep)
        case .resizeDown: moveDivider(.vertical, by: Self.dividerStep)
        default: break
        }
    }

    /// One keyboard divider move, as a share of the split. Small enough to
    /// fine-tune, large enough that a few presses make a visible change.
    private static let dividerStep = 0.05

    /// Cycles focus through the panes in reading order, wrapping at the ends.
    private func focusAdjacentPane(_ offset: Int) {
        guard let tab = currentTab, let workspace = tabWorkspaces[tab.daemonTabID] else { return }
        let panes = workspace.view.splitLayout.visiblePaneIDs
        guard panes.count > 1,
              let index = panes.firstIndex(of: workspace.view.focusedPaneID)
        else { return }
        let next = panes[(index + offset + panes.count) % panes.count]
        focusPane(next.description)
    }

    /// Moves the divider of the nearest enclosing split on `axis`. Right and
    /// down grow the first child, matching where the divider travels.
    private func moveDivider(_ axis: WorkspaceAxis, by delta: Double) {
        guard let tab = currentTab, let workspace = tabWorkspaces[tab.daemonTabID] else { return }
        let layout = workspace.view.splitLayout
        var node = workspace.view.focusedPaneID
        while let parent = layout.parentSplit(of: node) {
            if parent.axis == axis {
                workspace.view.previewDividerRatio(parent.id, ratio: parent.ratio + delta)
                workspace.view.flushResizes()
                notifyUpdate()
                return
            }
            node = parent.id
        }
    }

    @objc private func menuCommandFired(_ notification: Notification) {
        guard window?.isKeyWindow == true,
              let raw = notification.object as? String,
              let command = MenuCommand(rawValue: raw),
              let workspace = selectedWorkspaceView
        else { return }
        switch command {
        case .zoomPane:
            workspace.setZoom(!workspace.splitLayout.zoomed)
            workspace.flushResizes()
        case .equalizePanes:
            workspace.equalize()
            workspace.flushResizes()
        default:
            break
        }
        notifyUpdate()
    }

    private func reportControlFailure(_ title: String, error: Error) {
        let detail = TerminalWindowSession.describe(error)
        FileHandle.standardError.write(Data("daVinci: \(title): \(detail)\n".utf8))
        showError(title: title, detail: detail)
    }

    // MARK: - Views

    private func showSelectedTab(focus: Bool) {
        guard tabs.indices.contains(selectedTabIndex) else {
            closeEmptyWindow()
            return
        }
        let tab = tabs[selectedTabIndex]
        guard let workspace = workspace(for: tab) else { return }
        for (tabID, other) in tabWorkspaces {
            other.view.isHidden = tabID != tab.daemonTabID
        }
        workspace.view.isHidden = false
        workspace.view.frame = contentView.bounds
        workspace.view.needsLayout = true
        workspace.view.layoutSubtreeIfNeeded()
        for paneID in workspace.view.splitLayout.paneIDs {
            paneViews[paneID.description]?.refresh()
        }
        updateWindowTitle()
        if focus, window?.isKeyWindow != false,
           let focused = paneViews[workspace.view.focusedPaneID.description]
        {
            window?.makeFirstResponder(focused)
        }
        notifyUpdate()
    }

    /// One split workspace per tab. It is created when the tab is first shown
    /// so background tabs keep their mirrors without paying for a layout pass.
    private func workspace(for tab: TerminalTab) -> TabSplitWorkspace? {
        if let existing = tabWorkspaces[tab.daemonTabID] {
            return existing
        }
        guard let layout = Self.makeLayout(paneIDs: tab.paneIDs) else { return nil }
        let view = SplitWorkspaceView(frame: contentView.bounds, splitLayout: layout)
        view.metricsProvider = { [weak self] pane in
            self?.cellMetrics(for: pane) ?? .standard
        }
        view.resizeSink = { [weak self] size in
            self?.send(size)
        }
        view.minimumPaneWidth = DesignTokens.Size.paneMinimumWidth
        view.minimumPaneHeight = DesignTokens.Height.paneMinimumHeight
        view.paneBackgroundColor = paneView.backgroundColor
        view.dimsInactivePanes = config?.paneDimInactive ?? true
        view.dimAmount = config.map { CGFloat($0.paneDimAmount) }
        view.paneMaterial = config?.paneMaterial == .paper ? .paper : .glass
        view.headerControlsAlways = config?.paneHeaderControls == .always
        view.paneGap = config?.paneSpacing.gap
        view.cardStyle = .standard
        let tabID = tab.daemonTabID
        view.headerProvider = { [weak self] pane in
            self?.paneHeader(tabID: tabID, paneID: pane.description)
                ?? WorkspacePaneHeader(title: "")
        }
        view.onHeaderCommand = { [weak self] _, command in
            self?.performHeaderCommand(command)
        }
        view.autoresizingMask = [.width, .height]
        view.isHidden = true
        contentView.addSubview(view)
        let workspace = TabSplitWorkspace(daemonTabID: tab.daemonTabID, view: view)
        tabWorkspaces[tab.daemonTabID] = workspace

        for paneID in tab.paneIDs {
            guard ensurePaneView(paneID, in: workspace) != nil else {
                removeWorkspace(tab.daemonTabID)
                return nil
            }
        }
        view.windowButtonsFrame = chrome?.buttonsFrame(in: view)
        return workspace
    }

    private func removeWorkspace(_ tabID: String) {
        guard let workspace = tabWorkspaces.removeValue(forKey: tabID) else { return }
        for paneID in workspace.view.splitLayout.paneIDs {
            detachView(paneID: paneID.description)
        }
        workspace.view.removeFromSuperview()
    }

    @discardableResult
    private func ensurePaneView(_ paneID: String, in workspace: TabSplitWorkspace) -> TerminalPaneView? {
        guard let workspaceID = WorkspaceID(paneID) else { return nil }
        let view: TerminalPaneView
        if let existing = paneViews[paneID] {
            view = existing
        } else {
            if !primaryViewAssigned {
                primaryViewAssigned = true
                view = paneView
            } else {
                guard let paneClient = makePaneClient() else {
                    onConnectionStateChange?(.disconnected(reason: .network))
                    showError(
                        title: "The tab could not be opened",
                        detail: "The client library could not allocate a connection."
                    )
                    return nil
                }
                view = TerminalPaneView(client: paneClient)
            }
            view.frame = contentView.bounds
            view.autoresizingMask = [.width, .height]
            view.onError = { [weak self] error in
                self?.reportPaneError(error)
            }
            view.onFocus = { [weak self] in
                self?.paneDidBecomeFocused(paneID)
            }
            view.onMetricsChanged = { [weak self, weak view] in
                guard let self, let view else { return }
                self.declareSize(of: view, paneID: paneID)
            }
            view.client.setWakeHandler { [weak view] in
                view?.refresh()
            }
            observeProgramTitle(of: view, paneID: paneID)
            applyAppearance(to: view)
            paneViews[paneID] = view
            guard attach(view, paneID: paneID) else {
                paneViews[paneID] = nil
                view.removeFromSuperview()
                return nil
            }
        }
        if view.streamID == 0 {
            guard attach(view, paneID: paneID) else { return nil }
        }
        workspace.view.setContentView(view, for: workspaceID)
        // The card is the pane's only presentation; reveal it once placed so
        // the window's first pane frame already carries the card gap.
        view.isHidden = false
        return view
    }

    private func makePaneClient() -> DavinciClient? {
        Self.makePaneConnection(endpoint: endpoint, path: connectedSocketPath)
    }

    nonisolated private static func makePaneConnection(
        endpoint: Endpoint,
        path: String?
    ) -> DavinciClient? {
        do {
            let paneClient = try DavinciClient(onWake: {})
            switch endpoint {
            case .local:
                guard let path else { return nil }
                try paneClient.connect(socketPath: path)
            case let .remote(host):
                try paneClient.connectRemote(
                    destination: host.sshDestination,
                    port: host.port
                )
            }
            return paneClient
        } catch {
            return nil
        }
    }

    private func reportPaneError(_ error: DavinciClientError) {
        onConnectionStateChange?(.disconnected(reason: .network))
        presentFailure(.interrupted(detail: TerminalWindowSession.describe(error)))
    }

    @discardableResult
    private func attach(_ view: TerminalPaneView, paneID: String) -> Bool {
        do {
            let size = view.measuredViewSize()
            let stream = try view.client.attach(paneID: paneID, size: size)
            view.begin(streamID: stream)
            lastDeclaredSizes[paneID] = size
            syncTheme()
            return true
        } catch let error as DavinciClientError {
            showError(
                title: "The pane could not be attached",
                detail: TerminalWindowSession.describe(error)
            )
            return false
        } catch {
            showError(
                title: "The pane could not be attached",
                detail: "The daemon returned an invalid pane."
            )
            return false
        }
    }

    nonisolated private static func makeLayout(
        paneIDs: [String],
        focus: String? = nil
    ) -> SplitLayout? {
        guard let firstHex = paneIDs.first, let first = WorkspaceID(firstHex) else {
            return nil
        }
        var layout = SplitLayout(pane: first)
        var current = first
        for hex in paneIDs.dropFirst() {
            guard let pane = WorkspaceID(hex) else { continue }
            guard (try? layout.split(
                current,
                direction: .right,
                newPane: pane,
                splitID: .random()
            )) != nil else { continue }
            current = pane
        }
        if let focus, let pane = WorkspaceID(focus), layout.contains(pane) {
            try? layout.focus(pane)
        }
        return layout
    }

    private func detachView(paneID: String) {
        guard let view = paneViews.removeValue(forKey: paneID) else { return }
        lastDeclaredSizes[paneID] = nil
        liveTitles[paneID] = nil
        view.onProgramTitleChanged = nil
        if view.streamID != 0 {
            try? view.client.detach(streamID: view.streamID)
        }
        view.removeFromSuperview()
        if view !== paneView {
            view.client.setWakeHandler {}
        }
    }

    private func pruneDetachedViews() {
        let live = Set(tabs.flatMap(\.paneIDs))
        for paneID in Array(paneViews.keys) where !live.contains(paneID) {
            detachView(paneID: paneID)
        }
    }

    private func refreshAll() {
        for view in paneViews.values {
            view.refresh()
        }
        if paneViews.isEmpty {
            paneView.refresh()
        }
    }

    /// The last session has ended. The window closes as a document window
    /// does; the app stays running and a Dock click opens a new one. The
    /// owner clears its window records after the close.
    private func closeEmptyWindow() {
        guard let window else { return }
        window.close()
        onWindowEmpty?()
    }

    /// A control failure is a toast with no retry path. It stays until the
    /// user closes it or the next control call succeeds.
    private func showError(title: String, detail: String) {
        guard let window else { return }
        ConnectionToast.showFailure(
            title: title,
            reason: detail,
            actionTitle: nil,
            in: window,
            cause: .control
        )
        notifyUpdate()
    }

    private func dismissControlFailure() {
        guard let window else { return }
        ConnectionToast.dismiss(cause: .control, in: window)
    }

    private func notifyUpdate() {
        for workspace in tabWorkspaces.values {
            workspace.view.refreshHeaders()
        }
        onUpdate?()
    }

    /// A pane's title line: an explicit rename, the title the foreground
    /// program set, then its display name and working directory. An empty
    /// answer before the first fact leaves the header empty rather than
    /// inventing a program. Close is unavailable when this tab has one pane.
    private func paneHeader(tabID: String, paneID: String) -> WorkspacePaneHeader {
        let tab = tabs.first(where: { $0.daemonTabID == tabID })
        let info = paneInfo[paneID]
        let name = info.flatMap { programNamer.displayName(for: $0, readsFiles: endpoint == .local) }
        // Only a title `pane.info` says the foreground program owns is shown;
        // its text then follows the mirror, so every change appears as drawn.
        let programTitle = info?.title.map { liveTitles[paneID] ?? $0 }
        let title = PaneTitle(
            explicitName: tab?.tab.title.explicitName,
            programTitle: programTitle,
            programName: name,
            cwd: info?.cwd ?? tab?.tab.title.directory
        )
        let paneCount = tabWorkspaces[tabID]?.view.splitLayout.paneCount ?? 1
        return WorkspacePaneHeader(
            title: title.title,
            subtitle: title.directory,
            fullPath: title.fullPath,
            executable: info?.executable,
            progress: info?.progress,
            answerID: paneInfoAnswerID[paneID],
            closeEnabled: paneCount > 1,
            shortcuts: headerShortcuts()
        )
    }

    /// The pane view reports title changes at most once per drawn frame. Only
    /// that pane's header is redrawn, and only while `pane.info` reports an
    /// owned title, so the name and directory line never flickers.
    private func observeProgramTitle(of view: TerminalPaneView, paneID: String) {
        view.onProgramTitleChanged = { [weak self] title in
            self?.programTitleChanged(paneID: paneID, title: title)
        }
    }

    private func programTitleChanged(paneID: String, title: String?) {
        guard liveTitles[paneID] != title else { return }
        liveTitles[paneID] = title
        guard paneInfo[paneID]?.title != nil,
              let pane = WorkspaceID(paneID),
              let workspace = tabWorkspaces.values.first(where: {
                  $0.view.splitLayout.contains(pane)
              })
        else { return }
        workspace.view.refreshHeader(for: pane)
    }

    /// The header's tooltips show the live bindings, so a rebound chord reads
    /// the same here as in the menu bar.
    private func headerShortcuts() -> [WorkspacePaneHeaderCommand: String] {
        let registry = config?.shortcuts ?? .defaults
        let actions: [(WorkspacePaneHeaderCommand, ShortcutAction)] = [
            (.splitRight, .splitRight),
            (.splitDown, .splitDown),
            (.close, .closePane),
        ]
        var labels: [WorkspacePaneHeaderCommand: String] = [:]
        for (command, action) in actions {
            labels[command] = registry.binding(for: action)?.display
        }
        return labels
    }

    // MARK: - Program names

    /// Asks the daemon what runs in each visible pane. Local requests are
    /// cheap; a remote one opens an SSH control channel, so it is asked less
    /// often. A pane whose program reports progress is asked at the faster
    /// progress cadence. Requests run on the control queue, never on the main
    /// thread.
    private func startPaneInfoPolling() {
        guard paneInfoTimer == nil else { return }
        let interval = endpoint == .local
            ? DesignTokens.Poll.paneInfoLocal
            : DesignTokens.Poll.paneInfoRemote
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPaneInfo() }
        }
        timer.tolerance = interval * 0.3
        RunLoop.main.add(timer, forMode: .common)
        paneInfoTimer = timer
        refreshPaneInfo()
    }

    /// A batch session without a window server cannot make its window visible,
    /// so an occlusion-gated poll would never run. This debug-only override
    /// lets the headless live evidence poll the same panes a visible window
    /// would. Release builds always follow occlusion.
    #if DEBUG
    private static let pollsWithoutWindowServer =
        ProcessInfo.processInfo.environment["DAVINCI_POLL_WHEN_OCCLUDED"] == "1"
    #else
    private static let pollsWithoutWindowServer = false
    #endif

    /// `only` limits a fast progress poll to the panes that reported progress.
    /// The base poll skips them, so no pane is asked twice per turn.
    private func refreshPaneInfo(only: Set<String>? = nil) {
        guard paneInfoSupported, !paneInfoInFlight,
              Self.pollsWithoutWindowServer
                || window?.occlusionState.contains(.visible) != false,
              let workspace = selectedWorkspaceView
        else { return }
        checkSessionConnection()
        let visible = workspace.splitLayout.paneIDs.map(\.description)
        let paneIDs: [String]
        if let only {
            paneIDs = visible.filter(only.contains)
        } else {
            paneIDs = visible.filter { paneInfo[$0]?.progress == nil }
        }
        guard !paneIDs.isEmpty else {
            updateProgressPolling()
            return
        }
        paneInfoInFlight = true
        let client = self.client
        controlQueue.async { [weak self] in
            var answers: [String: PaneProgramInfo] = [:]
            var unsupported = false
            for paneID in paneIDs {
                do {
                    let result = try client.request(method: "pane.info", params: ["pane_id": paneID], timeout: 2)
                    answers[paneID] = PaneProgramInfo(result: result)
                } catch let DavinciClientError.daemon(code, _) where code == "unsupported" {
                    unsupported = true
                    break
                } catch {
                    continue
                }
            }
            Task { @MainActor in
                self?.applyPaneInfo(answers, unsupported: unsupported)
            }
        }
    }

    /// Run the fast timer only while at least one visible program reports
    /// progress. Every other pane stays on the base cadence.
    private func updateProgressPolling() {
        let hasProgress = selectedWorkspaceView?.splitLayout.paneIDs.contains {
            paneInfo[$0.description]?.progress != nil
        } ?? false
        guard hasProgress, paneInfoSupported else {
            paneProgressTimer?.invalidate()
            paneProgressTimer = nil
            return
        }
        guard paneProgressTimer == nil else { return }
        let interval = DesignTokens.Poll.paneProgress
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let workspace = self.selectedWorkspaceView else { return }
                let progressPanes = Set(workspace.splitLayout.paneIDs.map(\.description).filter {
                    self.paneInfo[$0]?.progress != nil
                })
                self.refreshPaneInfo(only: progressPanes)
            }
        }
        timer.tolerance = interval * 0.3
        RunLoop.main.add(timer, forMode: .common)
        paneProgressTimer = timer
    }

    private func applyPaneInfo(_ answers: [String: PaneProgramInfo], unsupported: Bool) {
        paneInfoInFlight = false
        if unsupported {
            paneInfoSupported = false
            paneInfoTimer?.invalidate()
            paneInfoTimer = nil
            paneProgressTimer?.invalidate()
            paneProgressTimer = nil
        }
        var answered = false
        for (paneID, info) in answers {
            // A failed or empty answer keeps the last name and title. Only a
            // real foreground answer replaces them, so the header never drops
            // back to an empty title once it knows one.
            let previousProgress = paneInfo[paneID]?.progress
            let next = paneInfo[paneID]?.merged(with: info) ?? info
            // The answer sequence counts every poll, including one that
            // repeats the same facts: the header needs the next answer to
            // confirm a new mark kind.
            paneInfoAnswerID[paneID, default: 0] += 1
            answered = true
            if paneInfo[paneID] != next {
                paneInfo[paneID] = next
            }
            if previousProgress != next.progress, let uuid = UUID(uuidString: paneID) {
                ActivityNotificationCenter.shared.noteProgress(
                    pane: PaneID(uuid),
                    title: next.title ?? next.name ?? "",
                    progress: next.progress
                )
            }
        }
        let live = Set(tabs.flatMap(\.paneIDs))
        for paneID in paneInfo.keys where !live.contains(paneID) {
            paneInfo[paneID] = nil
            paneInfoAnswerID[paneID] = nil
            liveTitles[paneID] = nil
            if let uuid = UUID(uuidString: paneID) {
                ActivityNotificationCenter.shared.forget(PaneID(uuid))
            }
        }
        updateProgressPolling()
        if answered {
            selectedWorkspaceView?.refreshHeaders()
        }
    }

    private func performHeaderCommand(_ command: WorkspacePaneHeaderCommand) {
        guard let workspace = selectedWorkspaceView else { return }
        switch command {
        case .splitRight: splitFocusedPane(.right)
        case .splitDown: splitFocusedPane(.down)
        case .close: closeFocusedPane()
        case .newWindow:
            let item = NSMenuItem()
            item.representedObject = MenuCommand.newWindow.rawValue
            NSApp.sendAction(#selector(AppDelegate.performMenuCommand(_:)), to: nil, from: item)
        case .toggleZoom:
            workspace.setZoom(!workspace.splitLayout.zoomed)
            workspace.flushResizes()
            workspace.refreshHeaders()
        }
        notifyUpdate()
    }

    // MARK: - Daemon preparation

    private enum SetupResult: Sendable {
        case ready(DaemonTabLayout)
        case failure(SetupFailure)
    }

    private enum SetupFailure: Sendable {
        case daemon(String)
        case unreachable(String)
        case versionMismatch(String)
        case unsupported(String)
        case invalidLayout(String)

        var title: String {
            switch self {
            case .daemon: return "The daemon is not available"
            case .unreachable: return "The machine could not be reached"
            case .versionMismatch: return "The daemon uses a different terminal engine"
            case .unsupported: return "The daemon cannot attach a terminal"
            case .invalidLayout: return "The daemon returned no terminal pane"
            }
        }

        var detail: String {
            switch self {
            case .daemon(let detail), .unreachable(let detail),
                 .versionMismatch(let detail), .unsupported(let detail),
                 .invalidLayout(let detail):
                return detail
            }
        }

        var isRetryable: Bool { true }

        var terminalFailure: TerminalFailure {
            switch self {
            case .daemon:
                return .daemonDown
            case .unreachable(let detail):
                return .remoteUnreachable(detail: detail)
            case .versionMismatch(let detail):
                return .versionMismatch(detail: detail)
            case .unsupported(let detail):
                return .unsupported(detail: detail)
            case .invalidLayout(let detail):
                return .invalidLayout(detail: detail)
            }
        }
    }

    private struct ControlFailure: Sendable {
        let title: String
        let detail: String
        let code: String?
    }

    private enum CreateOutcome: Sendable {
        case created(TerminalTab, revision: UInt64)
        case failed(ControlFailure)
    }

    private enum CloseOutcome: Sendable {
        case closed(revision: UInt64)
        case failed(ControlFailure)
    }

    private enum LayoutOutcome: Sendable {
        case layout(DaemonTabLayout)
        case failed(ControlFailure)
    }

    nonisolated private static func prepare(
        client: DavinciClient,
        endpoint: Endpoint,
        socketPath: String?,
        forceNewWindow: Bool
    ) -> SetupResult {
        let isRemote: Bool
        switch endpoint {
        case .local:
            isRemote = false
            let path = socketPath ?? TerminalDaemonLocator.selectedSocketPath()
            do {
                try TerminalDaemonLocator.ensureDaemon(at: path)
            } catch {
                return .failure(.daemon("daVinci could not start the local daemon."))
            }

            do {
                try client.connect(socketPath: path)
            } catch let error as DavinciClientError {
                if case .status(DAVINCI_NOT_CONNECTED.rawValue) = error {
                    // A retry reuses the client that is already connected.
                } else {
                    return .failure(.daemon(describe(error)))
                }
            } catch {
                return .failure(.daemon("The local method could not connect to the daemon."))
            }
        case let .remote(host):
            isRemote = true
            do {
                try client.connectRemote(destination: host.sshDestination, port: host.port)
            } catch let error as DavinciClientError {
                if case .status(DAVINCI_NOT_CONNECTED.rawValue) = error {
                    // A retry reuses the SSH connection the client already owns.
                } else {
                    return .failure(.unreachable(describeRemote(error)))
                }
            } catch {
                return .failure(.unreachable("The SSH transport could not start."))
            }
        }

        if !forceNewWindow {
            let list: [String: Any]
            do {
                list = try client.request(method: "window.list")
            } catch let error as DavinciClientError {
                if isRemote { return .failure(.unreachable(describeRemote(error))) }
                if case let .daemon(code, _) = error, code == "unsupported" {
                    return .failure(.unsupported(describe(error)))
                }
                return .failure(.daemon(describe(error)))
            } catch {
                if isRemote {
                    return .failure(.unreachable("The machine did not answer the daemon request."))
                }
                return .failure(.daemon("The daemon did not answer window.list."))
            }

            if let failure = handshakeFailure(client: client, isRemote: isRemote) {
                return failure
            }

            let preferredPaneID = ProcessInfo.processInfo.environment["DAVINCI_PANE"]
            if let layout = DaemonTabLayout.parse(
                windowList: list,
                preferredPaneID: preferredPaneID
            ) {
                return .ready(layout)
            }
        }

        let created: [String: Any]
        do {
            // Titles are optional in the protocol. A new tab has no fixed
            // name; its label comes from the pane's live program or cwd.
            created = try client.request(method: "window.create", params: [:])
        } catch let error as DavinciClientError {
            if isRemote { return .failure(.unreachable(describeRemote(error))) }
            if case let .daemon(code, _) = error, code == "unsupported" {
                return .failure(.unsupported(describe(error)))
            }
            return .failure(.invalidLayout(describe(error)))
        } catch {
            if isRemote {
                return .failure(.unreachable("The machine could not create a terminal."))
            }
            return .failure(.invalidLayout("The first terminal pane could not be created."))
        }

        if forceNewWindow, let failure = handshakeFailure(client: client, isRemote: isRemote) {
            return failure
        }

        guard let layout = DaemonTabLayout.parseCreation(created) else {
            return .failure(.invalidLayout("The daemon returned no terminal pane."))
        }
        return .ready(layout)
    }

    /// A first request triggers the daemon handshake. Report an engine or
    /// transport mismatch before attaching anything.
    nonisolated private static func handshakeFailure(
        client: DavinciClient,
        isRemote: Bool
    ) -> SetupResult? {
        let deadline = Date().addingTimeInterval(3)
        var state = client.connectionState
        while state == 0, Date() < deadline {
            usleep(50_000)
            state = client.connectionState
        }
        if state == 2 {
            return .failure(.versionMismatch(
                "This app and the running daemon were built with different terminal engines. Quit the daemon or restart it with this build before attaching."
            ))
        }
        if isRemote, state == 3 {
            return .failure(.unreachable(
                "The machine answered SSH but not the daemon handshake. Check Remote Login and that davincid is installed there."
            ))
        }
        return nil
    }

    nonisolated private static func loadLayout(
        client: DavinciClient,
        preferredPaneID: String?,
        preferredWindowID: String?
    ) -> LayoutOutcome {
        do {
            let list = try client.request(method: "window.list")
            guard let layout = DaemonTabLayout.parse(
                windowList: list,
                preferredPaneID: preferredPaneID
            ) else {
                return .failed(ControlFailure(
                    title: "The tabs could not be refreshed",
                    detail: "The daemon returned no terminal tabs.",
                    code: nil
                ))
            }
            if let preferredWindowID, layout.windowID != preferredWindowID {
                return .failed(ControlFailure(
                    title: "The tabs could not be refreshed",
                    detail: "The daemon no longer has this window.",
                    code: nil
                ))
            }
            return .layout(layout)
        } catch {
            return .failed(controlFailure("The tabs could not be refreshed", error))
        }
    }

    /// Remote failures name the cause without repeating the host, which is
    /// already in the window title. The transport keeps host-key and auth
    /// details; the window only needs to say what to check.
    nonisolated private static func describeRemote(_ error: DavinciClientError) -> String {
        switch error {
        case .status(DAVINCI_INVALID_ARGUMENT.rawValue):
            return "The machine name is not a valid SSH destination."
        case .status(DAVINCI_NOT_CONNECTED.rawValue), .status(DAVINCI_IO_ERROR.rawValue):
            return "The SSH connection could not be started. Check the host, the user name and Remote Login."
        case .status(DAVINCI_OUT_OF_MEMORY.rawValue):
            return "daVinci ran out of memory before it could open the SSH connection."
        default:
            return "The machine could not be reached over SSH. Check Remote Login and the user name, then try again."
        }
    }

    nonisolated private static func createTab(
        client: DavinciClient,
        windowID: String,
        index: Int,
        directory: String?
    ) -> CreateOutcome {
        do {
            var params: [String: Any] = [
                "window_id": windowID,
                "index": index,
            ]
            if let directory {
                params["new_pane"] = ["cwd": directory]
            }
            let result = try client.request(method: "tab.create", params: params)
            guard let tabID = result["tab_id"] as? String,
                  let paneID = result["pane_id"] as? String,
                  let tab = TerminalTab(daemonTabID: tabID, paneID: paneID)
            else {
                return .failed(ControlFailure(
                    title: "The tab could not be created",
                    detail: "The daemon returned an invalid tab.",
                    code: nil
                ))
            }
            let revision = (result["revision"] as? NSNumber)?.uint64Value ?? 0
            return .created(tab, revision: revision)
        } catch {
            return .failed(controlFailure("The tab could not be created", error))
        }
    }

    nonisolated private static func createWindow(
        client: DavinciClient,
        directory: String?
    ) -> LayoutOutcome {
        do {
            var params: [String: Any] = [:]
            if let directory {
                params["new_pane"] = ["cwd": directory]
            }
            let result = try client.request(method: "window.create", params: params)
            guard let layout = DaemonTabLayout.parseCreation(result) else {
                return .failed(ControlFailure(
                    title: "The tab could not be created",
                    detail: "The daemon returned an invalid window.",
                    code: nil
                ))
            }
            return .layout(layout)
        } catch {
            return .failed(controlFailure("The tab could not be created", error))
        }
    }

    nonisolated private static func closeTab(
        client: DavinciClient,
        tabID: String,
        revision: UInt64
    ) -> CloseOutcome {
        do {
            let result = try client.request(
                method: "tab.close",
                params: ["tab_id": tabID, "expected_revision": revision]
            )
            let revision = (result["revision"] as? NSNumber)?.uint64Value ?? revision
            return .closed(revision: revision)
        } catch {
            return .failed(controlFailure("The tab could not be closed", error))
        }
    }

    /// `pane.close` requires the revision read in the same model turn. If
    /// another client changed the layout, refresh once and try the current
    /// revision before reporting the failure.
    nonisolated private static func closePane(
        _ client: DavinciClient,
        paneID: String,
        expectedRevision: UInt64
    ) throws -> [String: Any] {
        do {
            return try client.request(
                method: "pane.close",
                params: [
                    "pane_id": paneID,
                    "expected_revision": expectedRevision,
                ]
            )
        } catch let error as DavinciClientError {
            guard case let .daemon(code, _) = error, code == "revision_conflict" else {
                throw error
            }
        }
        let list = try client.request(method: "window.list")
        let revision = (list["revision"] as? NSNumber)?.uint64Value ?? expectedRevision
        return try client.request(
            method: "pane.close",
            params: [
                "pane_id": paneID,
                "expected_revision": revision,
            ]
        )
    }

    nonisolated private static func controlFailure(
        _ title: String,
        _ error: Error
    ) -> ControlFailure {
        var code: String?
        if let error = error as? DavinciClientError,
           case let .daemon(daemonCode, _) = error
        {
            code = daemonCode
        }
        return ControlFailure(
            title: title,
            detail: describe(error),
            code: code
        )
    }

    nonisolated private static func describe(_ error: Error) -> String {
        guard let error = error as? DavinciClientError else {
            return "The request could not be completed."
        }

        switch error {
        case .status(let code):
            return "The client library returned status \(code)."
        case let .daemon(code, message):
            return "\(message) (\(code))"
        case .invalidFrame:
            return "The daemon returned a response this app could not read."
        case .invalidPaneID:
            return "The daemon returned an invalid pane ID."
        case .responseTooLarge:
            return "The daemon response was larger than the control limit."
        }
    }
}

/// One tab's split mirror. The workspace owns the geometry and its pane
/// content views; the session owns the clients and streams behind them.
@MainActor
private final class TabSplitWorkspace {
    let daemonTabID: String
    let view: SplitWorkspaceView

    init(daemonTabID: String, view: SplitWorkspaceView) {
        self.daemonTabID = daemonTabID
        self.view = view
    }
}

/// Keeps every pane view the same size as the body. Background sessions stay
/// in the hierarchy so their mirror, renderer and scroll position survive a
/// switch; only `isHidden` changes.
@MainActor
private final class PaneContentView: NSView {
    override func layout() {
        super.layout()
        for subview in subviews {
            subview.frame = bounds
        }
    }
}

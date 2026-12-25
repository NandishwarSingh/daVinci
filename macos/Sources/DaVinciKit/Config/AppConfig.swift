import AppKit
import TerminalView

/// How daVinci's own windows and menus follow the system appearance. Terminal
/// palettes and color-scheme reporting are a separate theme concern (P13.2).
public enum AppearanceMode: String, CaseIterable, Sendable {
    case system
    case light
    case dark

    /// `nil` asks AppKit to follow the system, which is the only correct
    /// default for an app that has no required configuration.
    public var nsAppearance: NSAppearance? {
        switch self {
        case .system: nil
        case .light: NSAppearance(named: .aqua)
        case .dark: NSAppearance(named: .darkAqua)
        }
    }
}

/// How the terminal cursor is filled. `text` uses the terminal foreground;
/// `accent` uses the system accent colour.
public enum CursorColorMode: String, Sendable {
    case text
    case accent
}

/// How a pane's paper is drawn. Glass lets the window material through;
/// Paper is opaque. Reduce Transparency always falls back to paper.
public enum PaneMaterial: String, CaseIterable, Sendable {
    case glass
    case paper
}

/// When a pane shows its header controls. `focused` shows them on the focused
/// pane and while the pointer is over any pane; `always` shows them on every
/// pane.
public enum PaneHeaderControls: String, CaseIterable, Sendable {
    case focused
    case always
}

/// Where `ssh` finds keys. `system` keeps the socket launchd handed the app,
/// `none` removes the agent so only key files are used, and `custom` uses one
/// socket path. The choice becomes `SSH_AUTH_SOCK` for every ssh process the
/// app starts.
public enum SSHAgentChoice: String, CaseIterable, Sendable {
    case system
    case none
    case custom

    public var settingsTitle: String {
        switch self {
        case .system: "System"
        case .none: "None"
        case .custom: "Custom"
        }
    }
}

/// How daVinci routes web links opened from a terminal or `davinci open`.
/// `loopback` keeps only local dev servers inside a browser pane; `all` sends
/// every valid `http` or `https` link to a browser pane.
public enum BrowserOpenLinks: String, CaseIterable, Sendable {
    case loopback
    case all
}

/// How panes are separated. `comfortable` keeps the shipped single gap around
/// rounded cards. `compact` is flush: the cards meet the window edge and each
/// other, separated by the one device-pixel `Line.compactDivider` hairline.
public enum PaneSpacing: String, CaseIterable, Sendable {
    case comfortable
    case compact

    /// The comfortable gap, or zero in compact where the cards are flush and
    /// the split view draws its own compact divider.
    public var gap: CGFloat {
        switch self {
        case .comfortable: DesignTokens.Space.paneGap
        case .compact: DesignTokens.Space.paneGapCompact
        }
    }
}

/// The app-owned preferences in `config.toml`. Every property is optional on
/// disk; `default` is what an absent file means.
public struct AppConfig: Equatable, Sendable {
    public var appearance: AppearanceMode
    public var restoreWindowFrames: Bool
    public var terminalFontFamily: String
    public var terminalFontSize: Double
    public var terminalFontWeight: TerminalFontWeight
    /// The face within the family, by PostScript name or font-panel label.
    /// Empty lets `terminalFontWeight` pick it.
    public var terminalFontStyle: String
    /// A percentage adjustment to the face's own line, −20 through +100.
    public var terminalFontLineHeight: Double
    /// A percentage of the drawn glyph ink, 60 through 140. 100 keeps the
    /// face's own mask; the default draws a little lighter.
    public var terminalFontThickness: Double
    /// The theme that paints the light appearance. A custom theme name is
    /// resolved against the themes directory; a missing name falls back to
    /// the shipped Daylight palette.
    public var themeLight: String
    /// The theme that paints the dark appearance. The fallback is Midnight.
    public var themeDark: String
    /// Derive the 256-colour grey ramp (indices 232...255) from the theme's
    /// background and foreground so grey prompt segments follow the
    /// appearance. False keeps the fixed xterm greys; a theme file that
    /// defines an entry always wins.
    public var adaptiveGreys: Bool
    public var historySave: Bool
    public var showWindowOnLaunch: Bool
    public var copyOnSelect: Bool
    public var paneDimInactive: Bool
    /// How far an inactive pane recedes, from 0 through 0.6.
    public var paneDimAmount: Double
    public var paneMaterial: PaneMaterial
    public var paneHeaderControls: PaneHeaderControls
    public var paneSpacing: PaneSpacing
    /// Which web links stay inside a browser pane instead of opening in the
    /// system default browser.
    public var browserOpenLinks: BrowserOpenLinks
    /// Tint the chrome with the active terminal theme's background. Off uses
    /// the neutral system surfaces instead.
    public var tintWithTheme: Bool
    public var cursorColor: CursorColorMode
    public var cursorStyle: TerminalCursorStyle
    public var cursorBlinkSpeed: TerminalCursorBlinkSpeed
    public var cursorForceStyle: Bool
    public var minimumTextContrast: Bool
    public var displayP3: Bool
    public var hideMouseWhileTyping: Bool
    public var sshAgent: SSHAgentChoice
    public var sshAgentSocket: String
    public var developerMode: Bool
    /// Toast position, the activity channel switches and their sound volume.
    public var notifications: NotificationPreferences
    public var shortcuts: ShortcutRegistry
    public var agentEndpoint: Bool
    public var agentAutoSetup: Bool
    public var agentCommands: [String: String]

    /// The old boolean spelling of `terminal.cursor.blink`: true is Normal
    /// and false is Off. Settings and the loader use the speed.
    public var cursorBlink: Bool {
        get { cursorBlinkSpeed != .off }
        set { cursorBlinkSpeed = newValue ? .normal : .off }
    }

    /// The pre-v2 `pane.translucent` spelling: Glass is the translucent
    /// material. Existing call sites read this while they move to
    /// `paneMaterial`.
    public var paneTranslucent: Bool { paneMaterial == .glass }

    /// The accepted `pane.dimAmount` range: no veil through a strong one, kept
    /// below half so inactive text never loses its contrast.
    public static let paneDimAmountRange: ClosedRange<Double> = 0...0.6

    public static let `default` = AppConfig(
        appearance: .system,
        restoreWindowFrames: true,
        terminalFontFamily: TerminalFont.defaultFamily,
        terminalFontSize: Double(DesignTokens.Font.monoSize),
        terminalFontWeight: .automatic,
        terminalFontStyle: "",
        terminalFontLineHeight: 0,
        terminalFontThickness: Double(TerminalFontThickness.defaultPercent),
        themeLight: BuiltInThemes.defaultLightName,
        themeDark: BuiltInThemes.defaultDarkName,
        adaptiveGreys: true,
        historySave: true,
        showWindowOnLaunch: true,
        copyOnSelect: false,
        paneDimInactive: true,
        paneDimAmount: Double(DesignTokens.Focus.inactiveDim),
        paneMaterial: .glass,
        paneHeaderControls: .focused,
        paneSpacing: .comfortable,
        browserOpenLinks: .loopback,
        tintWithTheme: true,
        cursorColor: .text,
        cursorStyle: .block,
        cursorBlinkSpeed: .normal,
        cursorForceStyle: false,
        minimumTextContrast: false,
        displayP3: false,
        hideMouseWhileTyping: true,
        sshAgent: .system,
        sshAgentSocket: "",
        developerMode: false,
        notifications: .default,
        shortcuts: .defaults,
        agentEndpoint: true,
        agentAutoSetup: true,
        agentCommands: [
            "claude": "claude {task}",
            "codex": "codex {task}",
            "opencode": "opencode --prompt {task}",
        ]
    )

    public init(
        appearance: AppearanceMode = .system,
        restoreWindowFrames: Bool = true,
        terminalFontFamily: String = TerminalFont.defaultFamily,
        terminalFontSize: Double = Double(DesignTokens.Font.monoSize),
        terminalFontWeight: TerminalFontWeight = .automatic,
        terminalFontStyle: String = "",
        terminalFontLineHeight: Double = 0,
        terminalFontThickness: Double = Double(TerminalFontThickness.defaultPercent),
        themeLight: String = BuiltInThemes.defaultLightName,
        themeDark: String = BuiltInThemes.defaultDarkName,
        adaptiveGreys: Bool = true,
        historySave: Bool = true,
        showWindowOnLaunch: Bool = true,
        copyOnSelect: Bool = false,
        paneDimInactive: Bool = true,
        paneDimAmount: Double = Double(DesignTokens.Focus.inactiveDim),
        paneMaterial: PaneMaterial = .glass,
        paneHeaderControls: PaneHeaderControls = .focused,
        paneSpacing: PaneSpacing = .comfortable,
        browserOpenLinks: BrowserOpenLinks = .loopback,
        tintWithTheme: Bool = true,
        cursorColor: CursorColorMode = .text,
        cursorStyle: TerminalCursorStyle = .block,
        cursorBlinkSpeed: TerminalCursorBlinkSpeed = .normal,
        cursorForceStyle: Bool = false,
        minimumTextContrast: Bool = false,
        displayP3: Bool = false,
        hideMouseWhileTyping: Bool = true,
        sshAgent: SSHAgentChoice = .system,
        sshAgentSocket: String = "",
        developerMode: Bool = false,
        notifications: NotificationPreferences = .default,
        shortcuts: ShortcutRegistry = .defaults,
        agentEndpoint: Bool = true,
        agentAutoSetup: Bool = true,
        agentCommands: [String: String] = [
            "claude": "claude {task}",
            "codex": "codex {task}",
            "opencode": "opencode --prompt {task}",
        ]
    ) {
        self.appearance = appearance
        self.restoreWindowFrames = restoreWindowFrames
        self.terminalFontFamily = terminalFontFamily
        self.terminalFontSize = terminalFontSize
        self.terminalFontWeight = terminalFontWeight
        self.terminalFontStyle = terminalFontStyle
        self.terminalFontLineHeight = terminalFontLineHeight
        self.terminalFontThickness = terminalFontThickness
        self.themeLight = themeLight
        self.themeDark = themeDark
        self.adaptiveGreys = adaptiveGreys
        self.historySave = historySave
        self.showWindowOnLaunch = showWindowOnLaunch
        self.copyOnSelect = copyOnSelect
        self.paneDimInactive = paneDimInactive
        self.paneDimAmount = paneDimAmount
        self.paneMaterial = paneMaterial
        self.paneHeaderControls = paneHeaderControls
        self.paneSpacing = paneSpacing
        self.browserOpenLinks = browserOpenLinks
        self.tintWithTheme = tintWithTheme
        self.cursorColor = cursorColor
        self.cursorStyle = cursorStyle
        self.cursorBlinkSpeed = cursorBlinkSpeed
        self.cursorForceStyle = cursorForceStyle
        self.minimumTextContrast = minimumTextContrast
        self.displayP3 = displayP3
        self.hideMouseWhileTyping = hideMouseWhileTyping
        self.sshAgent = sshAgent
        self.sshAgentSocket = sshAgentSocket
        self.developerMode = developerMode
        self.notifications = notifications
        self.shortcuts = shortcuts
        self.agentEndpoint = agentEndpoint
        self.agentAutoSetup = agentAutoSetup
        self.agentCommands = agentCommands
    }
}

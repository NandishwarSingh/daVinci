import Foundation
import TerminalView

/// The type a setting's value has in the schema (docs/protocol.md#app-methods).
public enum ConfigValueType: String, Sendable {
    case bool
    case int
    case double
    case string
    case enumeration = "enum"
}

/// One setting the loader accepts: its key, type, allowed values or range,
/// default, whether it applies live, its one-line description and whether
/// only the person may change it (from Settings or a hand edit).
public struct ConfigSchemaEntry: Sendable {
    public let key: String
    public let type: ConfigValueType
    public let values: [String]?
    public let minimum: Double?
    public let maximum: Double?
    public let defaultValue: JSONValue
    public let live: Bool
    public let description: String
    public let personOnly: Bool
    let read: @Sendable (AppConfig) -> JSONValue
    let apply: @Sendable (inout AppConfig, String, String, Int) throws -> Void

    public var json: JSONValue {
        var entry: [String: JSONValue] = [
            "key": .string(key),
            "type": .string(type.rawValue),
            "default": defaultValue,
            "live": .bool(live),
            "description": .string(description),
            "personOnly": .bool(personOnly),
        ]
        if let values { entry["values"] = .array(values.map { .string($0) }) }
        if let minimum { entry["min"] = .number(minimum) }
        if let maximum { entry["max"] = .number(maximum) }
        return .object(entry)
    }
}

/// The single table of config keys. The loader reads it, `config.schema`
/// exports it, and `config.get`/`config.set` read and validate through it.
public enum ConfigSchema {
    /// The live value of one fixed key from a parsed configuration.
    public static func read(_ key: String, from config: AppConfig) -> JSONValue? {
        if let entry = entriesByKey[key] { return entry.read(config) }
        if key.hasPrefix("agents.") && key.hasSuffix(".command") {
            let name = String(key.dropFirst("agents.".count).dropLast(".command".count))
            return config.agentCommands[name].map { .string($0) }
        }
        return nil
    }

    /// Every value for `config.get`, including agent commands present in the
    /// file beyond the three defaults.
    public static func values(for config: AppConfig) -> [String: JSONValue] {
        var values: [String: JSONValue] = [:]
        for entry in entries {
            values[entry.key] = entry.read(config)
        }
        for name in config.agentCommands.keys.sorted() {
            let key = "agents.\(name).command"
            if values[key] == nil, let command = config.agentCommands[name] {
                values[key] = .string(command)
            }
        }
        return values
    }

    public static func entry(for key: String) -> ConfigSchemaEntry? {
        entriesByKey[key]
    }

    /// Whether `key` is a valid setting name, including a custom agent's
    /// `agents.<name>.command`.
    public static func isKnownKey(_ key: String) -> Bool {
        if entriesByKey[key] != nil { return true }
        guard key.hasPrefix("agents."), key.hasSuffix(".command") else { return false }
        let name = String(key.dropFirst("agents.".count).dropLast(".command".count))
        return !name.isEmpty
            && !name.contains(".")
            && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    /// Renders a JSON value in `config.toml` syntax for `ConfigWriter`.
    public static func render(_ value: JSONValue) -> String? {
        switch value {
        case .bool(let flag):
            return flag ? "true" : "false"
        case .number(let number):
            guard number.isFinite else { return nil }
            if number == number.rounded(), abs(number) < 9_007_199_254_740_992 {
                return String(Int64(number))
            }
            return String(number)
        case .string(let text):
            return ConfigEdit.quote(text)
        case .null, .array, .object:
            return nil
        }
    }

    /// The Settings controls, by their raw names, and the one schema key each
    /// reads and writes.
    public static let settingsControlKeys: [String: String] = [
        "appearance": "appearance",
        "tintWithTheme": "window.tintWithTheme",
        "restoreWindowFrames": "window.restoreFrames",
        "dimInactivePanes": "pane.dimInactive",
        "paneDimAmount": "pane.dimAmount",
        "paneMaterial": "pane.material",
        "paneHeaderControls": "pane.headerControls",
        "paneSpacing": "pane.spacing",
        "fontFamily": "terminal.font.family",
        "fontStyle": "terminal.font.style",
        "fontSize": "terminal.font.size",
        "fontLineHeight": "terminal.font.lineHeight",
        "fontThickness": "terminal.font.thickness",
        "copyOnSelect": "terminal.copyOnSelect",
        "saveHistory": "history.save",
        "cursorColor": "terminal.cursor.color",
        "cursorStyle": "terminal.cursor.style",
        "cursorBlink": "terminal.cursor.blink",
        "cursorForceStyle": "terminal.cursor.forceStyle",
        "minimumContrast": "terminal.colors.minimumContrast",
        "displayP3": "terminal.colors.displayP3",
        "hidePointerWhileTyping": "terminal.mouse.hideWhileTyping",
        "sshAgent": "ssh.agent",
        "showWindowOnLaunch": "window.showOnLaunch",
        "developerMode": "developer.mode",
        "notificationPosition": "notifications.position",
        "notificationSystem": "notifications.system",
        "notificationBadge": "notifications.badge",
        "notificationSounds": "notifications.sound",
        "notificationVolume": "notifications.volume",
        "agentsAutoSetup": "agents.autoSetup",
    ]

    public static let entries: [ConfigSchemaEntry] = makeEntries()

    private static let entriesByKey: [String: ConfigSchemaEntry] = Dictionary(
        uniqueKeysWithValues: entries.map { ($0.key, $0) }
    )

    // MARK: - Entry builders

    private static func numberText(_ value: Double) -> String {
        value == value.rounded() ? String(Int(value)) : String(value)
    }

    private static func quotedList(_ values: [String]) -> String {
        let quoted = values.map { "\"\($0)\"" }
        guard let last = quoted.last else { return "" }
        if quoted.count == 1 { return last }
        return quoted.dropLast().joined(separator: ", ") + " or " + last
    }

    private static func boolEntry(
        _ key: String,
        _ defaultValue: Bool,
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        read: @escaping @Sendable (AppConfig) -> Bool,
        apply: @escaping @Sendable (inout AppConfig, Bool) -> Void
    ) -> ConfigSchemaEntry {
        ConfigSchemaEntry(
            key: key,
            type: .bool,
            values: nil,
            minimum: nil,
            maximum: nil,
            defaultValue: .bool(defaultValue),
            live: live,
            description: description,
            personOnly: personOnly,
            read: { .bool(read($0)) },
            apply: { config, raw, key, line in
                let parsed = try ConfigLoader.booleanValue(raw, key: key, line: line)
                apply(&config, parsed)
            }
        )
    }

    private static func doubleEntry(
        _ key: String,
        _ defaultValue: Double,
        _ range: ClosedRange<Double>,
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        read: @escaping @Sendable (AppConfig) -> Double,
        apply: @escaping @Sendable (inout AppConfig, Double) -> Void
    ) -> ConfigSchemaEntry {
        let reason =
            "\(key) must be a number from \(numberText(range.lowerBound)) through \(numberText(range.upperBound))"
        return ConfigSchemaEntry(
            key: key,
            type: .double,
            values: nil,
            minimum: range.lowerBound,
            maximum: range.upperBound,
            defaultValue: .number(defaultValue),
            live: live,
            description: description,
            personOnly: personOnly,
            read: { .number(read($0)) },
            apply: { config, raw, key, line in
                guard let value = Double(raw), value.isFinite, range.contains(value) else {
                    throw ConfigError(line: line, reason: reason)
                }
                apply(&config, value)
            }
        )
    }

    private static func intEntry(
        _ key: String,
        _ defaultValue: Int,
        _ range: ClosedRange<Int>,
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        read: @escaping @Sendable (AppConfig) -> Int,
        apply: @escaping @Sendable (inout AppConfig, Int) -> Void
    ) -> ConfigSchemaEntry {
        let reason =
            "\(key) must be a whole number from \(range.lowerBound) through \(range.upperBound)"
        return ConfigSchemaEntry(
            key: key,
            type: .int,
            values: nil,
            minimum: Double(range.lowerBound),
            maximum: Double(range.upperBound),
            defaultValue: .number(Double(defaultValue)),
            live: live,
            description: description,
            personOnly: personOnly,
            read: { .number(Double(read($0))) },
            apply: { config, raw, key, line in
                guard let number = Double(raw), number.isFinite,
                      number.rounded() == number,
                      range.contains(Int(number))
                else {
                    throw ConfigError(line: line, reason: reason)
                }
                apply(&config, Int(number))
            }
        )
    }

    private static func stringEntry(
        _ key: String,
        _ defaultValue: String,
        limit: Int,
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        allowEmpty: Bool = true,
        read: @escaping @Sendable (AppConfig) -> String,
        apply: @escaping @Sendable (inout AppConfig, String) -> Void
    ) -> ConfigSchemaEntry {
        ConfigSchemaEntry(
            key: key,
            type: .string,
            values: nil,
            minimum: nil,
            maximum: nil,
            defaultValue: .string(defaultValue),
            live: live,
            description: description,
            personOnly: personOnly,
            read: { .string(read($0)) },
            apply: { config, raw, key, line in
                let text = try ConfigLoader.shortString(raw, key: key, line: line, limit: limit)
                if !allowEmpty, text.isEmpty {
                    throw ConfigError(line: line, reason: "\(key) must not be empty")
                }
                apply(&config, text)
            }
        )
    }

    private static func enumEntry(
        _ key: String,
        _ defaultValue: String,
        _ values: [String],
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        invalidReason: String? = nil,
        read: @escaping @Sendable (AppConfig) -> String,
        apply: @escaping @Sendable (inout AppConfig, String) -> Void
    ) -> ConfigSchemaEntry {
        let reason = invalidReason ?? "\(key) must be \(quotedList(values))"
        return ConfigSchemaEntry(
            key: key,
            type: .enumeration,
            values: values,
            minimum: nil,
            maximum: nil,
            defaultValue: .string(defaultValue),
            live: live,
            description: description,
            personOnly: personOnly,
            read: { .string(read($0)) },
            apply: { config, raw, key, line in
                let name = try ConfigLoader.stringValue(raw, key: key, line: line)
                guard values.contains(name) else {
                    throw ConfigError(line: line, reason: reason)
                }
                apply(&config, name)
            }
        )
    }

    private static func rawEntry(
        _ key: String,
        type: ConfigValueType,
        values: [String]? = nil,
        minimum: Double? = nil,
        maximum: Double? = nil,
        default defaultValue: JSONValue,
        _ description: String,
        live: Bool = true,
        personOnly: Bool = false,
        read: @escaping @Sendable (AppConfig) -> JSONValue,
        apply: @escaping @Sendable (inout AppConfig, String, String, Int) throws -> Void
    ) -> ConfigSchemaEntry {
        ConfigSchemaEntry(
            key: key,
            type: type,
            values: values,
            minimum: minimum,
            maximum: maximum,
            defaultValue: defaultValue,
            live: live,
            description: description,
            personOnly: personOnly,
            read: read,
            apply: apply
        )
    }

    // MARK: - The table

    private static func makeEntries() -> [ConfigSchemaEntry] {
        let defaults = AppConfig.default
        var rows: [ConfigSchemaEntry] = []

        // Appearance and window.
        rows.append(
            enumEntry(
                "appearance",
                defaults.appearance.rawValue,
                AppearanceMode.allCases.map(\.rawValue),
                "daVinci's own windows and menus; system follows macOS."
            ) { $0.appearance.rawValue } apply: { config, value in
                if let mode = AppearanceMode(rawValue: value) { config.appearance = mode }
            }
        )
        rows.append(
            boolEntry(
                "window.restoreFrames",
                defaults.restoreWindowFrames,
                "Restore each window's size and position from the last run."
            ) { $0.restoreWindowFrames } apply: { config, value in
                config.restoreWindowFrames = value
            }
        )
        rows.append(
            stringEntry(
                "terminal.font.family",
                defaults.terminalFontFamily,
                limit: 128,
                "The terminal font family; an empty string selects SF Mono."
            ) { $0.terminalFontFamily } apply: { config, value in
                config.terminalFontFamily = value
            }
        )
        rows.append(
            doubleEntry(
                "terminal.font.size",
                defaults.terminalFontSize,
                8...72,
                "Terminal font size in points."
            ) { $0.terminalFontSize } apply: { config, value in
                config.terminalFontSize = value
            }
        )
        rows.append(
            rawEntry(
                "terminal.font.weight",
                type: .string,
                default: .string(""),
                "Terminal font weight from 1 through 1000; empty keeps the chosen face's own weight."
            ) { .string($0.terminalFontWeight.value.map(String.init) ?? "") } apply: { config, raw, key, line in
                config.terminalFontWeight = try ConfigLoader.fontWeight(raw, key: key, line: line)
            }
        )
        rows.append(
            stringEntry(
                "terminal.font.style",
                defaults.terminalFontStyle,
                limit: 128,
                "A face of the family by PostScript name or style name."
            ) { $0.terminalFontStyle } apply: { config, value in
                config.terminalFontStyle = value
            }
        )
        rows.append(
            doubleEntry(
                "terminal.font.lineHeight",
                defaults.terminalFontLineHeight,
                Double(TerminalLineHeight.minimumPercent)...Double(TerminalLineHeight.maximumPercent),
                "A percentage adjustment to the face's own line."
            ) { $0.terminalFontLineHeight } apply: { config, value in
                config.terminalFontLineHeight = value
            }
        )
        rows.append(
            rawEntry(
                "terminal.font.thickness",
                type: .double,
                minimum: 60,
                maximum: 140,
                default: .number(defaults.terminalFontThickness),
                "A percentage of the drawn glyph ink, from 60 through 140."
            ) { .number($0.terminalFontThickness) } apply: { config, raw, key, line in
                guard let thickness = Double(raw), thickness.isFinite else {
                    throw ConfigError(
                        line: line,
                        reason: "terminal.font.thickness must be a number from 60 through 140"
                    )
                }
                config.terminalFontThickness = Double(
                    TerminalFontThickness.clamped(CGFloat(thickness))
                )
                _ = key
            }
        )
        rows.append(
            stringEntry(
                "theme.light",
                defaults.themeLight,
                limit: 128,
                "The theme that paints the light appearance, by its theme name.",
                allowEmpty: false
            ) { $0.themeLight } apply: { config, value in
                config.themeLight = value
            }
        )
        rows.append(
            stringEntry(
                "theme.dark",
                defaults.themeDark,
                limit: 128,
                "The theme that paints the dark appearance, by its theme name.",
                allowEmpty: false
            ) { $0.themeDark } apply: { config, value in
                config.themeDark = value
            }
        )
        rows.append(
            boolEntry(
                "terminal.palette.adaptiveGreys",
                defaults.adaptiveGreys,
                "Derive the 256-colour grey ramp (232-255) from the theme so it follows light and dark."
            ) { $0.adaptiveGreys } apply: { config, value in
                config.adaptiveGreys = value
            }
        )
        rows.append(
            boolEntry(
                "history.save",
                defaults.historySave,
                "Save terminal text between runs so a pane can restore its screen and scrollback."
            ) { $0.historySave } apply: { config, value in
                config.historySave = value
            }
        )
        rows.append(
            boolEntry(
                "window.showOnLaunch",
                defaults.showWindowOnLaunch,
                "Open a window when daVinci starts.",
                live: true
            ) { $0.showWindowOnLaunch } apply: { config, value in
                config.showWindowOnLaunch = value
            }
        )
        rows.append(
            boolEntry(
                "terminal.copyOnSelect",
                defaults.copyOnSelect,
                "Copy text to the clipboard as soon as a mouse selection ends."
            ) { $0.copyOnSelect } apply: { config, value in
                config.copyOnSelect = value
            }
        )
        rows.append(
            boolEntry(
                "pane.dimInactive",
                defaults.paneDimInactive,
                "Dim panes that do not have keyboard focus when two or more are visible."
            ) { $0.paneDimInactive } apply: { config, value in
                config.paneDimInactive = value
            }
        )
        rows.append(
            doubleEntry(
                "pane.dimAmount",
                defaults.paneDimAmount,
                AppConfig.paneDimAmountRange,
                "How far an inactive pane recedes, from 0 through 0.6."
            ) { $0.paneDimAmount } apply: { config, value in
                config.paneDimAmount = value
            }
        )
        rows.append(
            enumEntry(
                "pane.spacing",
                defaults.paneSpacing.rawValue,
                PaneSpacing.allCases.map(\.rawValue),
                "Space between pane cards: comfortable or compact."
            ) { $0.paneSpacing.rawValue } apply: { config, value in
                if let spacing = PaneSpacing(rawValue: value) { config.paneSpacing = spacing }
            }
        )
        rows.append(
            boolEntry(
                "window.tintWithTheme",
                defaults.tintWithTheme,
                "Tint the window and Settings chrome with the active terminal theme's background."
            ) { $0.tintWithTheme } apply: { config, value in
                config.tintWithTheme = value
            }
        )
        rows.append(
            enumEntry(
                "pane.material",
                defaults.paneMaterial.rawValue,
                PaneMaterial.allCases.map(\.rawValue),
                "Draw pane paper as glass over the window material or as opaque paper."
            ) { $0.paneMaterial.rawValue } apply: { config, value in
                if let material = PaneMaterial(rawValue: value) { config.paneMaterial = material }
            }
        )
        rows.append(
            enumEntry(
                "pane.headerControls",
                defaults.paneHeaderControls.rawValue,
                PaneHeaderControls.allCases.map(\.rawValue),
                "Show the pane header controls on the focused pane and hover, or on every pane."
            ) { $0.paneHeaderControls.rawValue } apply: { config, value in
                if let mode = PaneHeaderControls(rawValue: value) {
                    config.paneHeaderControls = mode
                }
            }
        )
        rows.append(
            enumEntry(
                "terminal.cursor.color",
                defaults.cursorColor.rawValue,
                [CursorColorMode.text.rawValue, CursorColorMode.accent.rawValue],
                "Terminal cursor colour: the terminal text colour or the system accent colour."
            ) { $0.cursorColor.rawValue } apply: { config, value in
                if let mode = CursorColorMode(rawValue: value) { config.cursorColor = mode }
            }
        )
        rows.append(
            enumEntry(
                "terminal.cursor.style",
                defaults.cursorStyle.rawValue,
                TerminalCursorStyle.allCases.map(\.rawValue),
                "Cursor shape: block, bar or underline."
            ) { $0.cursorStyle.rawValue } apply: { config, value in
                if let style = TerminalCursorStyle(rawValue: value) { config.cursorStyle = style }
            }
        )
        rows.append(
            rawEntry(
                "terminal.cursor.blink",
                type: .enumeration,
                values: TerminalCursorBlinkSpeed.allCases.map(\.rawValue),
                default: .string(defaults.cursorBlinkSpeed.rawValue),
                "Cursor blink speed: off, slow, normal or fast."
            ) { .string($0.cursorBlinkSpeed.rawValue) } apply: { config, raw, key, line in
                if raw.hasPrefix("\"") {
                    let name = try ConfigLoader.stringValue(raw, key: key, line: line)
                    guard let speed = TerminalCursorBlinkSpeed(rawValue: name) else {
                        throw ConfigError(
                            line: line,
                            reason:
                                "terminal.cursor.blink must be \"off\", \"slow\", \"normal\" or \"fast\""
                        )
                    }
                    config.cursorBlinkSpeed = speed
                } else {
                    config.cursorBlink = try ConfigLoader.booleanValue(raw, key: key, line: line)
                }
            }
        )
        rows.append(
            boolEntry(
                "terminal.cursor.forceStyle",
                defaults.cursorForceStyle,
                "Draw the chosen cursor shape even when a program asks for another one."
            ) { $0.cursorForceStyle } apply: { config, value in
                config.cursorForceStyle = value
            }
        )
        rows.append(
            boolEntry(
                "terminal.colors.minimumContrast",
                defaults.minimumTextContrast,
                "Lift terminal text that fails the readable-contrast floor against its own cell background."
            ) { $0.minimumTextContrast } apply: { config, value in
                config.minimumTextContrast = value
            }
        )
        rows.append(
            boolEntry(
                "terminal.colors.displayP3",
                defaults.displayP3,
                "Interpret theme and program colours in Display P3 instead of sRGB."
            ) { $0.displayP3 } apply: { config, value in
                config.displayP3 = value
            }
        )
        rows.append(
            boolEntry(
                "terminal.mouse.hideWhileTyping",
                defaults.hideMouseWhileTyping,
                "Hide the pointer while typing until the mouse moves."
            ) { $0.hideMouseWhileTyping } apply: { config, value in
                config.hideMouseWhileTyping = value
            }
        )
        rows.append(
            enumEntry(
                "ssh.agent",
                defaults.sshAgent.rawValue,
                SSHAgentChoice.allCases.map(\.rawValue),
                "How ssh finds keys: system, none or custom."
            ) { $0.sshAgent.rawValue } apply: { config, value in
                if let choice = SSHAgentChoice(rawValue: value) { config.sshAgent = choice }
            }
        )
        rows.append(
            rawEntry(
                "ssh.agentSocket",
                type: .string,
                default: .string(defaults.sshAgentSocket),
                "An absolute socket path, used when ssh.agent is custom."
            ) { .string($0.sshAgentSocket) } apply: { config, raw, key, line in
                let path = try ConfigLoader.stringValue(raw, key: key, line: line)
                guard path.isEmpty || SSHAgentEnvironment.isValidSocketPath(path) else {
                    throw ConfigError(
                        line: line,
                        reason: "ssh.agentSocket must be an absolute socket path"
                    )
                }
                config.sshAgentSocket = path
            }
        )
        rows.append(
            boolEntry(
                "developer.mode",
                defaults.developerMode,
                "Show diagnostics in Settings > Developer."
            ) { $0.developerMode } apply: { config, value in
                config.developerMode = value
            }
        )
        rows.append(
            boolEntry(
                "agent.endpoint",
                defaults.agentEndpoint,
                "Let agents drive daVinci over the local app endpoint.",
                personOnly: true
            ) { $0.agentEndpoint } apply: { config, value in
                config.agentEndpoint = value
            }
        )
        rows.append(
            boolEntry(
                "agents.autoSetup",
                defaults.agentAutoSetup,
                "Set up installed agents automatically when daVinci starts."
            ) { $0.agentAutoSetup } apply: { config, value in
                config.agentAutoSetup = value
            }
        )

        // Notifications.
        rows.append(
            enumEntry(
                "notifications.position",
                defaults.notifications.position.rawValue,
                ToastPosition.allCases.map(\.rawValue),
                "Where an in-app toast sits.",
                invalidReason:
                    "notifications.position must name a screen corner such as \"bottom-right\""
            ) { $0.notifications.position.rawValue } apply: { config, value in
                if let position = ToastPosition(rawValue: value) {
                    config.notifications.position = position
                }
            }
        )
        rows.append(
            boolEntry(
                "notifications.system",
                defaults.notifications.systemNotifications,
                "Master switch for program activity notifications."
            ) { $0.notifications.systemNotifications } apply: { config, value in
                config.notifications.systemNotifications = value
            }
        )
        rows.append(
            boolEntry(
                "notifications.badge",
                defaults.notifications.dockBadge,
                "Master switch for program activity Dock badges."
            ) { $0.notifications.dockBadge } apply: { config, value in
                config.notifications.dockBadge = value
            }
        )
        rows.append(
            boolEntry(
                "notifications.sound",
                defaults.notifications.sounds,
                "Master switch for program activity sounds."
            ) { $0.notifications.sounds } apply: { config, value in
                config.notifications.sounds = value
            }
        )
        rows.append(
            intEntry(
                "notifications.volume",
                defaults.notifications.volume,
                0...100,
                "Sound volume for program activity sounds."
            ) { $0.notifications.volume } apply: { config, value in
                config.notifications.setVolume(value)
            }
        )
        for state in ActivityState.allCases {
            let stateDefaults = defaults.notifications.channels(for: state)
            rows.append(
                boolEntry(
                    "notifications.\(state.rawValue).system",
                    stateDefaults.systemNotification,
                    "Notify while a program reports \(state.rawValue) activity."
                ) { config in
                    config.notifications.channels(for: state).systemNotification
                } apply: { config, value in
                    var channels = config.notifications.channels(for: state)
                    channels.systemNotification = value
                    config.notifications.setChannels(channels, for: state)
                }
            )
            rows.append(
                boolEntry(
                    "notifications.\(state.rawValue).badge",
                    stateDefaults.dockBadge,
                    "Badge the Dock while a program reports \(state.rawValue) activity."
                ) { config in
                    config.notifications.channels(for: state).dockBadge
                } apply: { config, value in
                    var channels = config.notifications.channels(for: state)
                    channels.dockBadge = value
                    config.notifications.setChannels(channels, for: state)
                }
            )
            rows.append(
                boolEntry(
                    "notifications.\(state.rawValue).sound",
                    stateDefaults.sound,
                    "Play a sound while a program reports \(state.rawValue) activity."
                ) { config in
                    config.notifications.channels(for: state).sound
                } apply: { config, value in
                    var channels = config.notifications.channels(for: state)
                    channels.sound = value
                    config.notifications.setChannels(channels, for: state)
                }
            )
            rows.append(
                rawEntry(
                    "notifications.\(state.rawValue).soundName",
                    type: .string,
                    default: .string(stateDefaults.soundName),
                    "Sound name for \(state.rawValue) activity."
                ) { .string($0.notifications.channels(for: state).soundName) } apply: { config, raw, key, line in
                    let name = try ConfigLoader.stringValue(raw, key: key, line: line)
                    var channels = config.notifications.channels(for: state)
                    channels.soundName = name
                    config.notifications.setChannels(channels, for: state)
                }
            )
        }

        rows.append(
            enumEntry(
                "browser.openLinks",
                defaults.browserOpenLinks.rawValue,
                BrowserOpenLinks.allCases.map(\.rawValue),
                "Which web links open in a browser pane: loopback or all."
            ) { $0.browserOpenLinks.rawValue } apply: { config, value in
                if let mode = BrowserOpenLinks(rawValue: value) { config.browserOpenLinks = mode }
            }
        )

        // Agent commands: the three defaults, plus any custom agents in the
        // parsed file through `values(for:)`.
        for name in defaults.agentCommands.keys.sorted() {
            let command = defaults.agentCommands[name] ?? ""
            rows.append(
                rawEntry(
                    "agents.\(name).command",
                    type: .string,
                    default: .string(command),
                    "Command line for an agent; {task} is shell-quoted."
                ) { config in
                    .string(config.agentCommands[name] ?? "")
                } apply: { config, raw, key, line in
                    let parsed = try ConfigLoader.stringValue(raw, key: key, line: line)
                    guard !parsed.isEmpty else {
                        throw ConfigError(line: line, reason: "\(key) must not be empty")
                    }
                    config.agentCommands[name] = parsed
                }
            )
        }
        return rows
    }
}

import Foundation
import TerminalView

/// Parses the flat TOML subset that make up `config.toml`: `key = value`
/// lines, `#` comments, quoted strings, booleans and finite numbers. Anything
/// else is rejected with its line so a typo cannot silently do nothing.
public enum ConfigLoader {
    public static let maxBytes = 64 * 1024
    public static let maxFontFamilyBytes = 128

    /// The `config.toml` format generation. The file has no version field, so
    /// this constant is the contract: changing a setting's meaning or removing
    /// an active key increments it and updates `docs/beta.md`. The beta pins
    /// version 1; the first public release freezes it.
    public static let schemaVersion = 1

    /// Written when the file is absent. Every line a user can change is
    /// commented with the reason it exists, and the file as written produces
    /// exactly `AppConfig.default`.
    public static let defaultFile = """
    # daVinci configuration
    #
    # Every setting is optional. Delete this file to restore all defaults.
    # A line that cannot be used is reported with its line number; the last
    # good values stay in effect until the file is fixed.

    # daVinci's own windows and menus. "system" follows macOS (default).
    # "light" or "dark" pins the app because some users keep one appearance.
    appearance = "system"

    # Restore each window's size and position from the last run (default true).
    # Set false when moving between display arrangements and fresh placement
    # is preferable to an old frame.
    window.restoreFrames = true

    # The terminal font family (default "Menlo"). An empty string selects
    # SF Mono, the macOS system monospaced face, so the system choice stays
    # available without a font validation step on a clean install.
    terminal.font.family = "Menlo"

    # Terminal font size in points, from 8 through 72 (default 12). The bound
    # keeps text readable and keeps metrics inside the renderer's budgets.
    terminal.font.size = 12

    # Terminal font weight from 1 through 1000, the scale fonts publish (400
    # is regular, 700 bold). The family face nearest that weight is used, or
    # exactly that weight on a variable face. Empty (default) keeps the
    # chosen face's own weight. Bold text uses the CSS "bolder" weight.
    # terminal.font.weight = 400

    # A face of the family, by its PostScript name or the style name the
    # font shows (default ""). Empty uses the family's normal weight.
    # terminal.font.style = ""

    # A percentage adjustment to the face's own line, from -20 through 100
    # (default 0). Positive opens each row; the program is told the new rows.
    # terminal.font.lineHeight = 0

    # A percentage of the drawn glyph ink, from 60 through 140 (default 85).
    # 100 keeps today's rendering; lower values thin every face's strokes and
    # higher values thicken them. Bold stays bold and colour glyphs never move.
    # terminal.font.thickness = 85
    # The terminal theme that paints each appearance, by its theme name. A
    # custom theme file in the themes folder joins the appearance its
    # background matches. Absent values use Daylight and Midnight.
    # theme.light = "Daylight"
    # theme.dark = "Midnight"

    # Derive the 256-colour grey ramp (indices 232-255) from the theme's
    # background and foreground so grey prompt segments follow light and dark
    # (default true). False restores the fixed xterm greys; a theme file that
    # defines one of those entries always wins.
    # terminal.palette.adaptiveGreys = true

    # Save terminal text between runs so a pane can restore its screen and
    # scrollback (default true). Saved history can contain secrets that were
    # printed on screen, so turn this off to keep a session out of the
    # history directory. A private window never saves regardless of this
    # setting, and turning it off leaves no new files behind.
    history.save = true

    # Open a window when daVinci starts (default true). Set false to start
    # with sessions running in the background; File > New Window opens one.
    window.showOnLaunch = true

    # Copy text to the clipboard as soon as a mouse selection ends
    # (default false), for people used to X11-style selection.
    terminal.copyOnSelect = false

    # Dim panes that do not have keyboard focus when two or more are visible
    # (default true). A focused pane is never dimmed.
    # pane.dimInactive = true

    # Draw pane paper as "glass" over the window material (default) or as
    # opaque "paper". Reduce Transparency always uses paper. An old
    # pane.translucent line is still read: true means glass, false means paper.
    # pane.material = "glass"

    # Show the pane header controls on the focused pane and on hover
    # ("focused", default) or on every pane ("always").
    # pane.headerControls = "focused"

    # Space between pane cards: "comfortable" (default) or "compact".
    # pane.spacing = "comfortable"

    # Which web links open in a daVinci browser pane: "loopback" (default)
    # keeps only local dev servers; "all" opens any valid http or https link.
    # browser.openLinks = "loopback"

    # How far an inactive pane recedes, from 0 through 0.6 (default 0.2).
    # Zero keeps the unfocused pane at full brightness.
    # pane.dimAmount = 0.2

    # Tint the window and Settings chrome with the active terminal theme's
    # background (default true). False uses the neutral system surfaces.
    # window.tintWithTheme = true

    # Terminal cursor colour: "text" uses the terminal text colour (default);
    # "accent" uses the system accent colour.
    # terminal.cursor.color = "text"

    # Cursor shape: "block" (default), "bar" or "underline". A program can
    # still change it unless terminal.cursor.forceStyle is on.
    # terminal.cursor.style = "block"

    # Cursor blink speed: "off", "slow", "normal" (default) or "fast". The
    # old true/false spelling is still read: true is normal and false is off.
    # A program can still ask for a steady cursor.
    # terminal.cursor.blink = "normal"

    # Draw the chosen cursor shape even when a program asks for another one
    # (default false). The request is still parsed; only drawing ignores it.
    # terminal.cursor.forceStyle = false

    # Lift terminal text that fails the readable-contrast floor against its
    # own cell background (default false).
    # terminal.colors.minimumContrast = false

    # Interpret theme and program colours in Display P3 instead of sRGB
    # (default false). Only a wide-gamut display shows the difference.
    # terminal.colors.displayP3 = false

    # Hide the pointer while typing until the mouse moves (default true).
    # terminal.mouse.hideWhileTyping = true

    # How ssh finds keys: "system" keeps the agent launchd handed the app
    # (default), "none" uses key files only, and "custom" uses the socket in
    # ssh.agentSocket. The choice applies to new ssh connections.
    # ssh.agent = "system"

    # An absolute socket path, used when ssh.agent = "custom".
    # ssh.agentSocket = ""

    # Show diagnostics in Settings > Developer (default false).
    developer.mode = false

    # Where an in-app toast sits: "top-left", "top-centre", "top-right",
    # "bottom-left", "bottom-centre" or "bottom-right" (default). Every toast
    # follows it, and the stack grows away from that edge.
    # notifications.position = "bottom-right"

    # Master switches for program activity. A state fires only when its own
    # channel is on as well. Sound volume is 0 through 100 (default 70).
    # notifications.system = true
    # notifications.badge = true
    # notifications.sound = true
    # notifications.volume = 70

    # Activity channels per state: "working" while a program reports OSC 9;4
    # progress, "failed" while it reports an error, "done" when a report that
    # lasted ten seconds clears. Each state has its own switches and sound.
    # notifications.working.system = false
    # notifications.working.badge = false
    # notifications.working.sound = false
    # notifications.working.soundName = "Glass"
    # notifications.failed.system = true
    # notifications.failed.badge = true
    # notifications.failed.sound = true
    # notifications.failed.soundName = "Glass"
    # notifications.done.system = true
    # notifications.done.badge = true
    # notifications.done.sound = false
    # notifications.done.soundName = "Glass"

    # agent.endpoint: let agents drive daVinci over the local app endpoint (default true).
    # agent.endpoint = true
    # agents.autoSetup: set up installed agents automatically (default true).
    # agents.autoSetup = true

    # agents.<name>.command: command line for an agent; {task} is shell-quoted.
    # agents.claude.command = "claude {task}"
    # agents.codex.command = "codex {task}"
    # agents.opencode.command = "opencode --prompt {task}"

    # Shortcuts are named actions, not key positions from one keyboard layout.
    # Write modifiers and the key that a US keyboard prints there; the binding
    # follows the physical key on every layout. Each action can be rebound once.
    # Conflicting chords are rejected with both action names, and "none" frees
    # a chord so the program receives it again. Settings > Shortcuts lists
    # every action.
    #
    # shortcut.finder = "cmd+k"
    # shortcut.settings = "cmd+,"
    # shortcut.help = "cmd+shift+/"
    # shortcut.check-for-updates = "none"
    # shortcut.new-window = "cmd+shift+n"
    # shortcut.close-window = "cmd+w"
    # shortcut.minimize-window = "cmd+m"
    # shortcut.toggle-full-screen = "cmd+ctrl+f"
    # shortcut.new-tab = "cmd+n"
    # shortcut.close-session = "cmd+shift+w"
    # shortcut.rename-session = "none"
    # shortcut.next-tab = "ctrl+tab"
    # shortcut.previous-tab = "ctrl+shift+tab"
    # shortcut.go-to-directory = "cmd+shift+o"
    # shortcut.add-remote-host = "none"
    # shortcut.split-right = "cmd+d"
    # shortcut.split-down = "cmd+shift+d"
    # shortcut.close-pane = "cmd+opt+w"
    # shortcut.reopen-closed-pane = "cmd+shift+t"
    # shortcut.zoom-pane = "cmd+shift+return"
    # shortcut.equalize-panes = "cmd+ctrl+="
    # shortcut.focus-left = "cmd+opt+left"
    # shortcut.focus-right = "cmd+opt+right"
    # shortcut.focus-up = "cmd+opt+up"
    # shortcut.focus-down = "cmd+opt+down"
    # shortcut.focus-next-pane = "cmd+]"
    # shortcut.focus-previous-pane = "cmd+["
    # shortcut.resize-pane-left = "cmd+ctrl+left"
    # shortcut.resize-pane-right = "cmd+ctrl+right"
    # shortcut.resize-pane-up = "cmd+ctrl+up"
    # shortcut.resize-pane-down = "cmd+ctrl+down"
    # shortcut.find = "cmd+f"
    # shortcut.find-next = "cmd+g"
    # shortcut.find-previous = "cmd+shift+g"
    # shortcut.use-selection-for-find = "cmd+e"
    # shortcut.increase-font-size = "cmd+="
    # shortcut.decrease-font-size = "cmd+-"
    # shortcut.reset-font-size = "cmd+0"
    # shortcut.about = "none"
    # shortcut.show-main-window = "none"
    # shortcut.hide = "cmd+h"
    # shortcut.hide-others = "cmd+opt+h"
    # shortcut.show-all = "none"
    # shortcut.quit = "cmd+q"
    # shortcut.zoom-window = "none"
    # shortcut.bring-all-to-front = "none"
    # shortcut.next-window = "cmd+`"
    # shortcut.previous-window = "cmd+shift+`"
    # shortcut.minimize-all-windows = "none"
    # shortcut.first-session = "none"
    # shortcut.last-session = "none"
    # shortcut.open-session-1 = "cmd+1"
    # shortcut.open-session-2 = "cmd+2"
    # shortcut.open-session-3 = "cmd+3"
    # shortcut.open-session-4 = "cmd+4"
    # shortcut.open-session-5 = "cmd+5"
    # shortcut.open-session-6 = "cmd+6"
    # shortcut.open-session-7 = "cmd+7"
    # shortcut.open-session-8 = "cmd+8"
    # shortcut.open-session-9 = "cmd+9"
    # shortcut.split-left = "none"
    # shortcut.split-up = "none"
    # shortcut.toggle-dim-inactive-panes = "none"
    # shortcut.toggle-glass-panes = "none"
    # shortcut.toggle-pane-header-controls = "none"
    # shortcut.copy = "cmd+c"
    # shortcut.paste = "cmd+v"
    # shortcut.select-all = "cmd+a"
    # shortcut.scroll-to-top = "cmd+up"
    # shortcut.scroll-to-bottom = "cmd+down"
    # shortcut.scroll-page-up = "opt+page-up"
    # shortcut.scroll-page-down = "opt+page-down"
    # shortcut.settings-server = "none"
    # shortcut.settings-general = "none"
    # shortcut.settings-interface = "none"
    # shortcut.settings-terminal = "none"
    # shortcut.settings-shortcuts = "none"
    # shortcut.settings-notifications = "none"
    # shortcut.settings-remote-hosts = "none"
    # shortcut.settings-developer = "none"
    # shortcut.keyboard-shortcuts = "none"
    # shortcut.diagnostics = "none"
    # shortcut.agents-settings = "none"

    """ + "\n"

    public static func parse(_ data: Data) throws -> AppConfig {
        guard data.count <= maxBytes else {
            throw ConfigError(line: 1, reason: "file is larger than \(maxBytes) bytes")
        }
        guard var text = String(data: data, encoding: .utf8) else {
            throw ConfigError(line: 1, reason: "file is not valid UTF-8")
        }
        // A byte-order mark is not part of the first setting's name. Some
        // editors add one, so accept it instead of reporting line 1 forever.
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }

        var config = AppConfig.default
        var shortcuts = ShortcutRegistry.defaults
        var seen = Set<String>()
        var sawPaneMaterial = false
        // Swift treats CRLF as one grapheme cluster, so split after making the
        // line endings uniform. Counting stays correct for error line numbers.
        let normalized =
            text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        for (offset, rawLine) in lines.enumerated() {
            let lineNumber = offset + 1
            let line = String(rawLine).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }

            guard let equals = line.firstIndex(of: "=") else {
                throw ConfigError(line: lineNumber, reason: "expected key = value")
            }
            let key = String(line[..<equals]).trimmingCharacters(in: .whitespaces)
            guard isValidKey(key) else {
                throw ConfigError(line: lineNumber, reason: "invalid setting name")
            }
            guard seen.insert(key).inserted else {
                throw ConfigError(line: lineNumber, reason: "duplicate setting \"\(key)\"")
            }

            let rawValue = String(line[line.index(after: equals)...])
            let value = stripComment(rawValue).trimmingCharacters(in: .whitespaces)

            if key.split(separator: ".").first == "ask" {
                // Ask daVinci was removed for now (D104). Old files may still
                // hold its keys; ignore them so the rest of the file loads.
                continue
            }
            if key == "pane.translucent" {
                // The pre-v2 key. An explicit pane.material line always wins,
                // in either order; existing files keep their meaning.
                let translucent = try booleanValue(value, key: key, line: lineNumber)
                if !sawPaneMaterial {
                    config.paneMaterial = translucent ? .glass : .paper
                }
                continue
            }
            if let entry = ConfigSchema.entry(for: key) {
                try entry.apply(&config, value, key, lineNumber)
                if key == "pane.material" { sawPaneMaterial = true }
                continue
            }
            if key.hasPrefix("agents.") && key.hasSuffix(".command") {
                let name = String(
                    key.dropFirst("agents.".count).dropLast(".command".count)
                )
                guard !name.isEmpty else {
                    throw ConfigError(
                        line: lineNumber,
                        reason: "agents.<name>.command needs an agent name"
                    )
                }
                let command = try stringValue(value, key: key, line: lineNumber)
                guard !command.isEmpty else {
                    throw ConfigError(
                        line: lineNumber,
                        reason: "\(key) must not be empty"
                    )
                }
                config.agentCommands[name] = command
                continue
            }
            guard key.hasPrefix("shortcut.") else {
                throw ConfigError(line: lineNumber, reason: "unknown setting \"\(key)\"")
            }
            let name = String(key.dropFirst("shortcut.".count))
            guard let action = ShortcutAction(rawValue: name) else {
                // Ask daVinci was removed for now (D104); old bindings are
                // ignored so the rest of the file still loads.
                if name == "ask" || name == "settings-ask" { continue }
                throw ConfigError(line: lineNumber, reason: "unknown action \"\(name)\"")
            }
            let binding: ShortcutBinding?
            do {
                binding = try ShortcutFile.binding(from: value)
            } catch let error as ShortcutBindingError {
                throw ConfigError(
                    line: lineNumber,
                    reason: "shortcut.\(name) \(error.description)"
                )
            }
            let load = shortcuts.applying([
                ShortcutOverride(line: lineNumber, action: action, binding: binding)
            ])
            if let error = load.errors.first {
                throw ConfigError(line: lineNumber, reason: error.reason)
            }
            shortcuts = load.registry
        }

        config.shortcuts = shortcuts
        return config
    }

    private static func isValidKey(_ key: String) -> Bool {
        let segments = key.split(separator: ".", omittingEmptySubsequences: false)
        guard !segments.isEmpty else { return false }
        for segment in segments {
            guard !segment.isEmpty else { return false }
            for scalar in segment.unicodeScalars {
                let value = scalar.value
                let isAllowed =
                    (value >= 0x41 && value <= 0x5A)
                    || (value >= 0x61 && value <= 0x7A)
                    || (value >= 0x30 && value <= 0x39)
                    || value == 0x5F
                    || value == 0x2D
                if !isAllowed { return false }
            }
        }
        return true
    }

    /// A whole number from 1 through 1000, or a quoted string: empty for the
    /// face's own weight, or a name older files wrote.
    static func fontWeight(_ value: String, key: String, line: Int) throws -> TerminalFontWeight {
        let reason = "\(key) must be a whole number from 1 through 1000, or \"\""
        if value.hasPrefix("\"") {
            let text = try stringValue(value, key: key, line: line)
            if text.isEmpty { return .automatic }
            if let legacy = TerminalFontWeight(legacyName: text) { return legacy }
            throw ConfigError(line: line, reason: reason)
        }
        guard let number = Int(value), (1...1000).contains(number) else {
            throw ConfigError(line: line, reason: reason)
        }
        return TerminalFontWeight(number)
    }

    static func shortString(
        _ value: String,
        key: String,
        line: Int,
        limit: Int
    ) throws -> String {
        let text = try stringValue(value, key: key, line: line)
        guard text.utf8.count <= limit else {
            throw ConfigError(line: line, reason: "\(key) is longer than \(limit) bytes")
        }
        guard !text.unicodeScalars.contains(where: { $0.value < 0x20 || $0.value == 0x7F })
        else {
            throw ConfigError(line: line, reason: "\(key) contains a control character")
        }
        return text
    }

    static func booleanValue(_ value: String, key: String, line: Int) throws -> Bool {
        switch value {
        case "true": return true
        case "false": return false
        default:
            throw ConfigError(line: line, reason: "\(key) must be true or false")
        }
    }

    static func stringValue(_ value: String, key: String, line: Int) throws -> String {
        guard value.count >= 2, value.hasPrefix("\""), value.hasSuffix("\"") else {
            throw ConfigError(line: line, reason: "\(key) must be a quoted string")
        }

        var result = ""
        var escaped = false
        for character in value.dropFirst().dropLast() {
            if escaped {
                switch character {
                case "\\": result.append("\\")
                case "\"": result.append("\"")
                default:
                    throw ConfigError(
                        line: line,
                        reason: "\(key) has an unsupported escape sequence"
                    )
                }
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "\"" {
                throw ConfigError(line: line, reason: "\(key) has an unescaped quote")
            } else {
                result.append(character)
            }
        }
        guard !escaped else {
            throw ConfigError(line: line, reason: "\(key) ends with an incomplete escape")
        }
        return result
    }

    private static func stripComment(_ value: String) -> String {
        var inString = false
        var escaped = false
        for (offset, character) in value.enumerated() {
            if inString {
                if escaped {
                    escaped = false
                } else if character == "\\" {
                    escaped = true
                } else if character == "\"" {
                    inString = false
                }
            } else if character == "\"" {
                inString = true
            } else if character == "#" {
                return String(value.prefix(offset))
            }
        }
        return value
    }
}

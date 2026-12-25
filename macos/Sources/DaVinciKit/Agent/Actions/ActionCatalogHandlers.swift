import AppKit
import Foundation
import Workspace

enum ActionCatalogHandlers {
    @MainActor
    static func register(into router: AgentRouter) {
        router.register(ActionsListHandler())
        router.register(ActionsInvokeHandler())
        router.register(AppStateHandler())
        AgentPaneTabHandlers.register(into: router)
        AgentMachineHandlers.register(into: router)
        AgentFileHandlers.register(into: router)
    }
}

/// The action catalogue (docs/agents.md#the-action-registry), derived from
/// `ShortcutAction` and the same menu validation that enables a menu item.
@MainActor
enum AgentActionCatalog {
    static func menuItem(for action: ShortcutAction, in menu: NSMenu? = NSApp.mainMenu) -> NSMenuItem? {
        guard let menu else { return nil }
        for item in menu.items {
            if item.identifier?.rawValue == action.rawValue { return item }
            if let submenu = item.submenu, let found = menuItem(for: action, in: submenu) {
                return found
            }
        }
        return nil
    }

    static func context(
        session: TerminalWindowSession?,
        window: NSWindow?,
        config: AppConfig
    ) -> MenuContext {
        MenuContext(
            hasWindow: window != nil,
            hasPane: session?.selectedPaneView != nil,
            canPaste: NSPasteboard.general.string(forType: .string)?.isEmpty == false,
            hasSelection: session?.selectedPaneView?.hasSelection ?? false,
            canReopen: session != nil,
            isZoomed: session?.selectedWorkspaceView?.splitLayout.zoomed ?? false,
            isFullScreen: window?.styleMask.contains(.fullScreen) ?? false,
            appearance: config.appearance,
            paneDimInactive: config.paneDimInactive,
            paneMaterial: config.paneMaterial,
            paneHeaderControls: config.paneHeaderControls,
            fontSize: config.terminalFontSize,
            hasUpdates: UpdateConfiguration.current() != nil
        )
    }

    /// The same decision that enables the action's menu item for the target
    /// window: menu commands go through `MenuValidation`, responder commands
    /// through the target window's responder chain and its validators.
    static func isAvailable(
        _ action: ShortcutAction,
        session: TerminalWindowSession?,
        window: NSWindow?
    ) -> Bool {
        if let number = action.sessionNumber {
            return (session?.tabs.count ?? 0) >= number
        }
        let config = AgentWindowRegistry.shared.configuration()
        if let item = menuItem(for: action) {
            if let raw = item.representedObject as? String, let command = MenuCommand(rawValue: raw) {
                if command == .goToDirectory && session == nil { return false }
                return MenuValidation.isEnabled(
                    command,
                    in: context(session: session, window: window, config: config)
                )
            }
            if let selector = item.action {
                if let validator = responderValidator(for: selector, window: window) {
                    if let menuValidator = validator as? NSMenuItemValidation {
                        return menuValidator.validateMenuItem(item)
                    }
                    if let userValidator = validator as? NSUserInterfaceValidations {
                        return userValidator.validateUserInterfaceItem(item)
                    }
                }
                return item.isEnabled
            }
        }
        if action.settingsSection != nil { return true }
        return session?.selectedPaneView != nil
    }

    private static func responderValidator(for selector: Selector, window: NSWindow?) -> NSResponder? {
        if let window, !(window === NSApp.keyWindow) {
            var responder: NSResponder? = window.firstResponder
            while let current = responder {
                if current.responds(to: selector) { return current }
                responder = current.nextResponder
            }
        }
        return NSApp.target(forAction: selector, to: nil, from: nil) as? NSResponder
    }

    private static func settingsCommand(for action: ShortcutAction) -> MenuCommand? {
        switch action {
        case .settingsServer: .settings
        case .settingsGeneral: .settingsGeneral
        case .settingsInterface: .settingsInterface
        case .settingsTerminal: .settingsTerminal
        case .settingsShortcuts: .settingsShortcuts
        case .settingsNotifications: .settingsNotifications
        case .agentsSettings: .agentsSettings
        case .settingsRemoteHosts: .settingsRemoteHosts
        case .settingsDeveloper: .settingsDeveloper
        default: nil
        }
    }

    static func binding(for action: ShortcutAction) -> String? {
        FinderPanelController.shared.shortcuts.binding(for: action)?.display
    }

    /// Runs one action the way its menu item or shortcut does. Pane and
    /// window commands act on the resolved target session and window; menu
    /// commands go through the installed menu item.
    static func invoke(
        _ action: ShortcutAction,
        session: TerminalWindowSession?,
        window: NSWindow?
    ) -> Bool {
        if let number = action.sessionNumber {
            guard let session, number <= session.tabs.count else { return false }
            session.selectTab(at: number - 1)
            return true
        }
        switch action {
        case .splitRight, .splitDown, .splitLeft, .splitUp, .closePane,
             .focusLeft, .focusRight, .focusUp, .focusDown,
             .focusNextPane, .focusPreviousPane,
             .resizeLeft, .resizeRight, .resizeUp, .resizeDown:
            guard let session else { return false }
            NotificationCenter.default.post(
                name: .davinciShortcutAction,
                object: action,
                userInfo: ["agentTarget": ObjectIdentifier(session)]
            )
            return true
        case .zoomPane, .equalizePanes:
            guard let session else { return false }
            let command: MenuCommand = action == .zoomPane ? .zoomPane : .equalizePanes
            NotificationCenter.default.post(
                name: .davinciMenuCommand,
                object: command.rawValue,
                userInfo: ["agentTarget": ObjectIdentifier(session)]
            )
            return true
        case .findNext:
            guard let view = session?.selectedPaneView else { return false }
            view.findNext(nil)
            return true
        case .findPrevious:
            guard let view = session?.selectedPaneView else { return false }
            view.findPrevious(nil)
            return true
        case .useSelectionForFind:
            guard let view = session?.selectedPaneView else { return false }
            view.useSelectionForFind(nil)
            return true
        case .copy:
            guard let view = session?.selectedPaneView else { return false }
            view.copy(nil)
            return true
        case .paste:
            guard let view = session?.selectedPaneView else { return false }
            view.paste(nil)
            return true
        case .selectAll:
            guard let view = session?.selectedPaneView else { return false }
            view.selectAll(nil)
            return true
        case .scrollToTop:
            guard let view = session?.selectedPaneView else { return false }
            view.scrollToTop()
            return true
        case .scrollToBottom:
            guard let view = session?.selectedPaneView else { return false }
            view.scrollToBottom()
            return true
        case .scrollPageUp:
            guard let view = session?.selectedPaneView else { return false }
            view.scrollPage(up: true)
            return true
        case .scrollPageDown:
            guard let view = session?.selectedPaneView else { return false }
            view.scrollPage(up: false)
            return true
        case .minimizeWindow:
            window?.performMiniaturize(nil)
            return window != nil
        case .zoomWindow:
            window?.performZoom(nil)
            return window != nil
        case .toggleFullScreen:
            window?.toggleFullScreen(nil)
            return window != nil
        case .closeWindow:
            window?.performClose(nil)
            return window != nil
        case .minimizeAllWindows:
            for (candidate, _) in AgentWindowRegistry.shared.entries where candidate.isVisible {
                candidate.performMiniaturize(nil)
            }
            return true
        case .bringAllToFront:
            NSApp.arrangeInFront(nil)
            return true
        default:
            break
        }
        if let command = settingsCommand(for: action) {
            let item = NSMenuItem()
            item.representedObject = command.rawValue
            return NSApp.sendAction(
                #selector(AppDelegate.performMenuCommand(_:)),
                to: NSApp.delegate,
                from: item
            )
        }
        guard let item = menuItem(for: action), let selector = item.action else { return false }
        return NSApp.sendAction(selector, to: item.target, from: item)
    }
}

@MainActor
private struct ActionsListHandler: AgentHandler {
    let method = "actions.list"
    let effect: AgentEffect = .read

    func handle(_ params: JSONValue, _ context: AgentCallContext) async throws -> JSONValue {
        var groupFilter: String?
        var query: String?
        var pane: String?
        if let raw = params["group"] {
            guard case .string(let value) = raw else {
                throw AgentError(code: "invalid_params", message: "group must be a string")
            }
            groupFilter = value
        }
        if let raw = params["query"] {
            guard case .string(let value) = raw else {
                throw AgentError(code: "invalid_params", message: "query must be a string")
            }
            query = value
        }
        if let raw = params["pane"] {
            guard case .string(let value) = raw, WorkspaceID(value) != nil else {
                throw AgentError(code: "invalid_params", message: "pane must be a 32-digit id")
            }
            pane = value
        }

        let registry = AgentWindowRegistry.shared
        let targetWindow: NSWindow?
        let targetSession: TerminalWindowSession?
        if let pane {
            guard let host = registry.host(ofPane: pane) else {
                throw AgentError(code: "not_found", message: "no such pane")
            }
            targetWindow = host.window
            targetSession = host.session
        } else {
            targetWindow = NSApp.keyWindow ?? registry.entries.first?.window
            targetSession = targetWindow.flatMap { registry.session(for: $0) }
        }

        var entries: [JSONValue] = []
        for action in ShortcutAction.allCases {
            if let groupFilter, !groupFilter.isEmpty {
                guard action.group.rawValue.caseInsensitiveCompare(groupFilter) == .orderedSame else {
                    continue
                }
            }
            if let query, !query.isEmpty {
                let needle = query.lowercased()
                let haystack = "\(action.rawValue) \(action.title) \(action.detail)".lowercased()
                guard haystack.contains(needle) else { continue }
            }
            let available = AgentActionCatalog.isAvailable(
                action,
                session: targetSession,
                window: targetWindow
            )
            var parameterSchema: [String: JSONValue] = [
                "pane": .object([
                    "type": .string("id"),
                    "required": .bool(false),
                    "description": .string("Target pane ID"),
                ]),
            ]
            for param in action.catalogParams where param.name != "pane" {
                parameterSchema[param.name] = .object([
                    "type": .string(param.type),
                    "required": .bool(param.required),
                ])
            }
            var object: [String: JSONValue] = [
                "id": .string(action.rawValue),
                "title": .string(action.title),
                "group": .string(action.group.rawValue),
                "effect": .string(action.effect.rawValue),
                "params": .array(action.catalogParams.map(\.json)),
                "input_schema": .object([
                    "type": .string("object"),
                    "properties": .object(parameterSchema),
                ]),
                "available": .bool(available),
            ]
            if let shortcut = AgentActionCatalog.binding(for: action) {
                object["shortcut"] = .string(shortcut)
            }
            if let undo = action.undo {
                object["undo"] = .string(undo)
            }
            entries.append(.object(object))
        }
        return .object(["actions": .array(entries)])
    }
}

@MainActor
private struct ActionsInvokeHandler: AgentHandler {
    let method = "actions.invoke"
    let effect: AgentEffect = .change

    func handle(_ params: JSONValue, _ context: AgentCallContext) async throws -> JSONValue {
        guard let id = params["action"]?.stringValue, !id.isEmpty else {
            throw AgentError(code: "invalid_params", message: "action is required")
        }
        guard let action = ShortcutAction(rawValue: id) else {
            throw AgentError(code: "invalid_params", message: "unknown action \"\(id)\"")
        }
        var pane: String?
        if let raw = params["pane"] {
            guard case .string(let value) = raw, WorkspaceID(value) != nil else {
                throw AgentError(code: "invalid_params", message: "pane must be a 32-digit id")
            }
            pane = value
        }
        if let raw = params["params"], case .object = raw {
            // Reserved for parameters; no action takes any beyond the target pane.
        } else if params["params"] != nil {
            throw AgentError(code: "invalid_params", message: "params must be an object")
        }

        let registry = AgentWindowRegistry.shared
        let targetWindow: NSWindow?
        let targetSession: TerminalWindowSession?
        if let pane {
            guard let host = registry.host(ofPane: pane) else {
                throw AgentError(code: "not_found", message: "no such pane")
            }
            targetWindow = host.window
            targetSession = host.session
            let window = host.window
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            if let index = host.session.tabs.firstIndex(where: { $0.paneIDs.contains(pane) }) {
                if index != host.session.selectedTabIndex {
                    host.session.selectTab(at: index)
                }
            }
            host.session.focusPane(pane)
            if let view = host.session.paneView(forPaneID: pane) {
                window.makeFirstResponder(view)
            }
        } else {
            targetWindow = NSApp.keyWindow ?? registry.entries.first?.window
            targetSession = targetWindow.flatMap { registry.session(for: $0) }
        }

        guard AgentActionCatalog.isAvailable(
            action,
            session: targetSession,
            window: targetWindow
        ) else {
            return .object(["ran": .bool(false)])
        }

        let ran = AgentActionCatalog.invoke(action, session: targetSession, window: targetWindow)
        var result: [String: JSONValue] = ["ran": .bool(ran)]
        let focusedWindow: NSWindow? = targetWindow ?? NSApp.keyWindow
        if let window = focusedWindow,
           let session = registry.session(for: window),
           let focused = session.selectedPaneID
        {
            result["focused_pane"] = .string(focused)
        } else if let focused = context.pane {
            result["focused_pane"] = .string(focused)
        }
        if ran {
            AppEndpoint.publish(kind: "action", data: .object([
                "action": .string(action.rawValue),
                "pane": result["focused_pane"] ?? .null,
            ]))
        }
        return .object(result)
    }
}

@MainActor
private struct AppStateHandler: AgentHandler {
    let method = "app.state"
    let effect: AgentEffect = .read

    func handle(_ params: JSONValue, _ context: AgentCallContext) async throws -> JSONValue {
        guard params.objectValue != nil else {
            throw AgentError(code: "invalid_params", message: "params must be an object")
        }
        return AgentAppState.snapshot()
    }
}

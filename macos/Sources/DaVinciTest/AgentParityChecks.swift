import AppKit
@testable import DaVinciKit
import Foundation

/// P19.9 parity gate: every ShortcutAction, Settings control and config key
/// has its agent path (`actions.list`, `config.schema` and MCP), and the MCP
/// tool table carries the full action and setting enums.
@MainActor
enum AgentParityChecks {
    static func run(_ check: (String, Bool) -> Void) {
        catalogChecks(check)
        mcpChecks(check)
        AgentFocusEventBridge.shared.stop()
        AppEndpoint.stop()
    }

    private static func handle(
        _ method: String,
        _ params: JSONValue,
        _ context: AgentCallContext = AgentCallContext(clientKind: "test")
    ) -> Result<JSONValue, AgentError>? {
        runMainTask {
            await AgentRouter.shared.handle(method: method, params: params, context: context)
        }
    }

    // MARK: - actions.list and config.schema

    private static func catalogChecks(_ check: (String, Bool) -> Void) {
        guard case .success(let list)? = handle("actions.list", .object([:])),
              let actions = list["actions"]?.arrayValue
        else {
            check("agent parity: actions.list answers the registry", false)
            return
        }
        let allActions = ShortcutAction.allCases
        let actionIDs = actions.compactMap { $0["id"]?.stringValue }
        check(
            "agent parity: every ShortcutAction has an actions.list entry",
            actionIDs.count == allActions.count
                && Set(actionIDs) == Set(allActions.map(\.rawValue))
        )
        let complete = actions.allSatisfy { entry in
            guard let id = entry["id"]?.stringValue,
                  let action = ShortcutAction(rawValue: id)
            else { return false }
            return entry["title"]?.stringValue == action.title
                && entry["group"]?.stringValue == action.group.rawValue
                && entry["effect"]?.stringValue == action.effect.rawValue
                && entry["params"]?.arrayValue != nil
                && entry["available"]?.boolValue != nil
        }
        check("agent parity: every ShortcutAction entry carries title, group, effect, params and available", complete)

        guard case .success(let schema)? = handle("config.schema", .object([:])),
              let entries = schema["keys"]?.arrayValue
        else {
            check("agent parity: config.schema answers the table", false)
            return
        }
        let schemaKeys = Set(entries.compactMap { $0["key"]?.stringValue })
        let allKeys = Set(ConfigSchema.entries.map(\.key))
        check(
            "agent parity: every config key has a config.schema entry",
            schemaKeys == allKeys && entries.count == ConfigSchema.entries.count
        )
        let schemaComplete = entries.allSatisfy { entry in
            guard let key = entry["key"]?.stringValue else { return false }
            return entry["type"]?.stringValue != nil
                && entry["default"] != nil
                && entry["live"]?.boolValue != nil
                && entry["description"]?.stringValue?.isEmpty == false
                && ConfigSchema.isKnownKey(key)
        }
        check("agent parity: every config.schema entry carries type, default, live and description", schemaComplete)

        let controls = SettingsControl.allCases.map(\.rawValue)
        let map = ConfigSchema.settingsControlKeys
        check(
            "agent parity: every Settings control has a config.schema path",
            controls.allSatisfy { control in
                guard let key = map[control] else { return false }
                return schemaKeys.contains(key)
            }
                && map.count == controls.count
                && Set(map.values).count == controls.count
        )
        var reported = Set<String>()
        for section in SettingsView.sectionNames {
            reported.formUnion(SettingsView.controls(in: section))
        }
        check(
            "agent parity: every Settings UI control maps to a schema key",
            reported.allSatisfy { control in
                guard let key = map[control] else { return false }
                return schemaKeys.contains(key)
            }
        )
        let endpoints = [
            handle("config.get", .object(["keys": .number(1)])),
            handle("config.set", .object([:])),
            handle("actions.invoke", .object([:])),
            handle("app.state", .object([:])),
        ]
        check(
            "agent parity: the actions and settings endpoints are registered",
            endpoints.allSatisfy { result in
                if case .failure(let error)? = result { return error.code != "unknown_method" }
                return true
            }
        )
    }

    // MARK: - MCP

    private static func mcpChecks(_ check: (String, Bool) -> Void) {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let cli = root.appendingPathComponent("zig-out/bin/davinci").path
        guard FileManager.default.isExecutableFile(atPath: cli) else {
            check("agent parity: the MCP tool table lists actions and settings (davinci missing; run zig build)", false)
            return
        }

        AppEndpoint.stop()
        let socket = AgentTestSocket.fresh("parity")
        let previousAppSocket = getenv("DAVINCI_APP_SOCKET").map { String(cString: $0) }
        defer {
            AppEndpoint.stop()
            try? FileManager.default.removeItem(atPath: socket.directory)
            if let previousAppSocket {
                setenv("DAVINCI_APP_SOCKET", previousAppSocket, 1)
            } else {
                unsetenv("DAVINCI_APP_SOCKET")
            }
        }
        guard AppEndpoint.start(socketPath: socket.path) else {
            check("agent parity: the endpoint starts for the MCP check", false)
            return
        }

        let input =
            "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}\n"
            + "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n"
        let produced: Data?? = completeOnMain(timeout: 20) { () -> Data? in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: cli)
            process.arguments = ["mcp"]
            var env = ProcessInfo.processInfo.environment
            env["DAVINCI_APP_SOCKET"] = socket.path
            process.environment = env
            let inputPipe = Pipe()
            let outputPipe = Pipe()
            process.standardInput = inputPipe
            process.standardOutput = outputPipe
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
            } catch {
                return nil
            }
            inputPipe.fileHandleForWriting.write(Data(input.utf8))
            try? inputPipe.fileHandleForWriting.close()
            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return data
        }

        guard let output = produced ?? nil,
              let text = String(data: output, encoding: .utf8),
              let tools = parseTools(from: text)
        else {
            check("agent parity: davinci mcp answers initialize and tools/list", false)
            return
        }

        let expectedTools: Set<String> = [
            "davinci_state", "davinci_actions", "davinci_do", "davinci_settings",
            "davinci_pane", "davinci_send", "davinci_read", "davinci_wait",
            "davinci_open", "davinci_agent_spawn", "davinci_agent_message",
            "davinci_agents", "davinci_worktree", "davinci_find", "davinci_image",
            "davinci_tab", "davinci_window", "davinci_machine",
        ]
        let toolNames = Set(tools.keys)
        check(
            "agent parity: davinci mcp answers initialize and lists every documented tool",
            expectedTools.isSubset(of: toolNames)
        )

        let descriptions = tools.values.allSatisfy {
            ($0["description"] as? String)?.hasPrefix("daVinci:") == true
        }
        check(
            "agent parity: every MCP tool description starts with daVinci: and names its subject",
            descriptions
        )
        let paneOps = enumValues(tool: "davinci_pane", property: "op", tools: tools)
        check(
            "agent parity: davinci_pane exposes every pane operation including count, ratio, swap, move, zoom and equalize",
            Set(["new", "split", "close", "focus", "resize", "swap", "move", "zoom", "equalize", "rename", "undo"]).isSubset(of: paneOps)
                && toolPropertyNames(tool: "davinci_pane", tools: tools).isSuperset(of: ["count", "ratio", "host", "machine", "command", "cwd"])
        )
        check(
            "agent parity: the file drop target has an MCP path, and so do downloads",
            Set(["drop", "download"]).isSubset(of: paneOps)
                && toolPropertyNames(tool: "davinci_pane", tools: tools)
                    .isSuperset(of: ["pane", "files", "directory", "paths", "folder", "overwrite"])
        )
        let tabOps = enumValues(tool: "davinci_tab", property: "op", tools: tools)
        check(
            "agent parity: davinci_tab exposes sessions new, close, rename, select, move and list",
            Set(["new", "close", "rename", "select", "move", "list"]).isSubset(of: tabOps)
        )
        let machineOps = enumValues(tool: "davinci_machine", property: "op", tools: tools)
        check(
            "agent parity: davinci_machine exposes list, add, remove, connect, disconnect and open",
            Set(["list", "add", "remove", "connect", "disconnect", "open"]).isSubset(of: machineOps)
        )

        let actionEnum = enumValues(tool: "davinci_do", property: "action", tools: tools)
        let allActions = Set(ShortcutAction.allCases.map(\.rawValue))
        check(
            "agent parity: every ShortcutAction has an MCP path in davinci_do",
            actionEnum == allActions
        )
        let keyEnum = enumValues(tool: "davinci_settings", property: "key", tools: tools)
        let allKeys = Set(ConfigSchema.entries.map(\.key))
        check(
            "agent parity: every config key has an MCP path in davinci_settings",
            keyEnum == allKeys
        )
        let map = ConfigSchema.settingsControlKeys
        check(
            "agent parity: every Settings control has an MCP path through its schema key",
            SettingsControl.allCases.allSatisfy { control in
                guard let key = map[control.rawValue] else { return false }
                return keyEnum.contains(key)
            }
        )
        check(
            "agent parity: the find and image MCP tools are present for the extras",
            toolNames.contains("davinci_find") && toolNames.contains("davinci_image")
        )
    }

    private static func parseTools(from output: String) -> [String: [String: Any]]? {
        for line in output.split(separator: "\n") {
            guard let data = String(line).data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = object["id"] as? Int, id == 2,
                  let result = object["result"] as? [String: Any],
                  let entries = result["tools"] as? [[String: Any]]
            else { continue }
            var tools: [String: [String: Any]] = [:]
            for entry in entries {
                guard let name = entry["name"] as? String else { continue }
                tools[name] = entry
            }
            return tools
        }
        return nil
    }

    private static func enumValues(
        tool: String,
        property: String,
        tools: [String: [String: Any]]
    ) -> Set<String> {
        guard let entry = tools[tool],
              let schema = entry["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any],
              let prop = properties[property] as? [String: Any],
              let values = prop["enum"] as? [String]
        else { return [] }
        return Set(values)
    }

    private static func toolPropertyNames(
        tool: String,
        tools: [String: [String: Any]]
    ) -> Set<String> {
        guard let entry = tools[tool],
              let schema = entry["inputSchema"] as? [String: Any],
              let properties = schema["properties"] as? [String: Any]
        else { return [] }
        return Set(properties.keys)
    }
}

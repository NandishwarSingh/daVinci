import AppKit
@testable import DaVinciKit
import Foundation
@testable import Workspace

@MainActor
enum McpChecks {
    static func run(_ check: (String, Bool) -> Void) {
        routerChecks(check)
        layoutChecks(check)
        machineChecks(check)
        consentChecks(check)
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

    private static func routerChecks(_ check: (String, Bool) -> Void) {
        let methods = [
            "app.sync", "pane.focus", "pane.resize", "pane.zoom", "pane.equalize",
            "pane.swap", "pane.move", "session.select", "session.rename", "tab.close",
            "window.new", "window.select", "window.close", "window.rename",
            "machine.list", "machine.add", "machine.remove", "machine.connect",
            "machine.disconnect", "machine.open", "pane.drop", "pane.download",
        ]
        check(
            "mcp: every pane, tab, window and machine endpoint method is registered",
            methods.allSatisfy { AgentRouter.shared.handles($0) }
        )
        if case .success(let value)? = handle("app.sync", .object([:])),
           value["synced"]?.numberValue != nil
        {
            check("mcp: app.sync refreshes the app mirrors", true)
        } else {
            check("mcp: app.sync refreshes the app mirrors", false)
        }
        let bad: [(String, JSONValue)] = [
            ("pane.resize", .object(["pane": .string("bad")])),
            ("pane.focus", .object(["pane": .string("bad")])),
            ("pane.swap", .object(["pane": .string("bad")])),
            ("pane.move", .object(["pane": .string("bad")])),
            ("session.rename", .object([:])),
            ("session.select", .object([:])),
            ("tab.close", .object([:])),
            ("window.select", .object(["window_id": .string("bad")])),
            ("window.rename", .object([:])),
            ("machine.add", .object(["host": .string("-bad host")])),
            ("machine.remove", .object([:])),
            ("machine.open", .object([:])),
        ]
        let rejected = bad.allSatisfy { method, params in
            guard case .failure(let error)? = handle(method, params) else { return false }
            return error.code != "unknown_method"
        }
        check("mcp: pane, tab, window and machine methods reject bad parameters", rejected)

        if case .success(let value)? = handle("actions.list", .object([:])),
           let actions = value["actions"]?.arrayValue,
           !actions.isEmpty
        {
            let schemas = actions.allSatisfy { entry in
                guard let schema = entry["input_schema"]?.objectValue,
                      schema["type"]?.stringValue == "object",
                      let properties = schema["properties"]?.objectValue
                else { return false }
                if let params = entry["params"]?.arrayValue,
                   params.contains(where: { $0["name"]?.stringValue == "pane" })
                {
                    return properties["pane"] != nil
                }
                return true
            }
            check(
                "mcp: davinci_actions returns each action's arguments schema",
                schemas
            )
        } else {
            check("mcp: davinci_actions returns each action's arguments schema", false)
        }
    }

    private static func layoutChecks(_ check: (String, Bool) -> Void) {
        let a = WorkspaceID(high: 0, low: 1)
        let b = WorkspaceID(high: 0, low: 2)
        let c = WorkspaceID(high: 0, low: 3)
        var layout = SplitLayout(pane: a)
        try? layout.split(a, direction: .right, newPane: b, splitID: WorkspaceID(high: 0, low: 10))
        try? layout.split(b, direction: .down, newPane: c, splitID: WorkspaceID(high: 0, low: 11))
        let original = layout.paneIDs
        try? layout.swapPanes(a, c)
        let swapped = layout.paneIDs == [c, b, a]
        try? layout.movePane(c, beside: b, direction: .right)
        let moved = layout.paneIDs.count == original.count
            && layout.contains(a) && layout.contains(b) && layout.contains(c)
            && layout.focus == c
        check("mcp: pane swap and move rearrange the split layout", swapped && moved)
    }

    private static func machineChecks(_ check: (String, Bool) -> Void) {
        let previousStateDir = getenv("DAVINCI_STATE_DIR").map { String(cString: $0) }
        let stateDir = NSTemporaryDirectory() + "davinci-agent-mcp-\(getpid())"
        try? FileManager.default.removeItem(atPath: stateDir)
        try? FileManager.default.createDirectory(atPath: stateDir, withIntermediateDirectories: true)
        setenv("DAVINCI_STATE_DIR", stateDir, 1)
        defer {
            if let previousStateDir {
                setenv("DAVINCI_STATE_DIR", previousStateDir, 1)
            } else {
                unsetenv("DAVINCI_STATE_DIR")
            }
            try? FileManager.default.removeItem(atPath: stateDir)
        }

        let empty = handle("machine.list", .object([:]))
        var listOK = false
        if case .success(let value)? = empty,
           let machines = value["machines"]?.arrayValue,
           let saved = value["saved"]?.arrayValue,
           machines.contains(where: { $0["local"]?.boolValue == true }),
           saved.isEmpty
        {
            listOK = true
        }
        check("mcp: machine.list reports the local machine and saved hosts", listOK)

        let host = "fake-e2e@example.invalid"
        let added = handle("machine.add", .object(["host": .string(host)]))
        check(
            "mcp: machine.add saves an SSH host and returns its id",
            added?.resultValue?["saved"]?.boolValue == true
                && added?.resultValue?["host"]?.stringValue == host
        )
        let savedFile = SavedMachineStore.defaultURL()
        let text = (try? String(contentsOf: savedFile, encoding: .utf8)) ?? ""
        check(
            "mcp: machine.add writes machines.toml beside config.toml",
            text.contains("address = \"example.invalid\"")
                && text.contains("user = \"fake-e2e\"")
                && savedFile.path.hasPrefix(stateDir)
        )
        let listed = handle("machine.list", .object([:]))
        check(
            "mcp: machine.list shows the saved host",
            listed?.resultValue?["saved"]?.arrayValue?.contains(where: {
                $0["host"]?.stringValue == host
            }) == true
        )
        let removed = handle("machine.remove", .object(["host": .string(host)]))
        let after = handle("machine.list", .object([:]))
        check(
            "mcp: machine.remove deletes the saved host",
            removed?.resultValue?["removed"]?.boolValue == true
                && after?.resultValue?["saved"]?.arrayValue?.isEmpty == true
        )
        let missing = handle("machine.remove", .object(["host": .string(host)]))
        check(
            "mcp: machine.remove with no saved host answers not_found",
            missing?.errorValue?.code == "not_found"
        )

        let fields = handle(
            "machine.add",
            .object([
                "address": .string("mac.local"),
                "user": .string("builder"),
                "port": .string("2222"),
                "identity": .string("/tmp/id_ed25519"),
            ])
        )
        let fieldListed = handle("machine.list", .object([:]))
        let savedText = fieldListed?.resultValue?["saved"]?.arrayValue?.contains(where: {
            $0["host"]?.stringValue == "builder@mac.local:2222"
        }) == true
        check(
            "mcp: machine.add accepts address, user, port and identity",
            fields?.resultValue?["saved"]?.boolValue == true && savedText
        )
        _ = handle("machine.remove", .object(["host": .string("builder@mac.local:2222")]))
    }

    private static func consentChecks(_ check: (String, Bool) -> Void) {
        let context = AgentCallContext(clientKind: "mcp", agentName: "test-agent")
        AgentConsentGate.shared.reset()
        let box = PromptBox()
        AgentConsentGate.shared.answerPrompt = { prompt in
            box.prompts.append(prompt.message)
            return box.answer
        }
        defer {
            AgentConsentGate.shared.answerPrompt = nil
            AgentConsentGate.shared.reset()
        }
        let denied = runMainTask {
            await AgentConsentGate.shared.refusal(
                method: "machine.connect",
                params: .object(["host": .string("someone@example.invalid")]),
                context: context
            )
        }
        let deniedOK: Bool
        if case .some(.some(let error)) = denied {
            deniedOK = error.code == "denied" && error.message == "needs_person"
        } else {
            deniedOK = false
        }
        check(
            "consent: connecting to a remote machine asks the person and is refused when declined",
            deniedOK && box.prompts.last?.contains("someone@example.invalid") == true
        )
        box.answer = true
        let allowed = runMainTask {
            await AgentConsentGate.shared.refusal(
                method: "machine.open",
                params: .object([
                    "host": .string("someone@example.invalid"),
                    "kind": .string("pane"),
                ]),
                context: context
            )
        }
        let allowedOK: Bool
        if case .some(.none) = allowed { allowedOK = true } else { allowedOK = false }
        check("consent: opening a pane on a remote machine asks the person and allows on Allow", allowedOK)

        let count = box.prompts.count
        let savedAdd = runMainTask {
            await AgentConsentGate.shared.refusal(
                method: "machine.add",
                params: .object(["host": .string("someone@example.invalid")]),
                context: context
            )
        }
        let savedAddOK: Bool
        if case .some(.none) = savedAdd { savedAddOK = true } else { savedAddOK = false }
        let disconnect = runMainTask {
            await AgentConsentGate.shared.refusal(
                method: "machine.disconnect",
                params: .object(["host": .string("someone@example.invalid")]),
                context: context
            )
        }
        let disconnectOK: Bool
        if case .some(.none) = disconnect { disconnectOK = true } else { disconnectOK = false }
        check(
            "consent: saving or disconnecting a machine prompt no one, while remote connect and open do",
            savedAddOK && disconnectOK && box.prompts.count == count
        )
        let personOnly = runMainTask {
            await AgentConsentGate.shared.refusal(
                method: "config.set",
                params: .object(["key": .string("agent.endpoint"), "value": .bool(false)]),
                context: context
            )
        }
        let personOnlyOK: Bool
        if case .some(.some(let error)) = personOnly {
            personOnlyOK = error.code == "denied" && error.message == "person_only"
        } else {
            personOnlyOK = false
        }
        check(
            "consent: person-only settings stay refused with a person_only reason",
            personOnlyOK && box.prompts.count == count
        )
    }
}

@MainActor
private final class PromptBox {
    var prompts: [String] = []
    var answer = false
}

private extension Result where Success == JSONValue, Failure == AgentError {
    var resultValue: JSONValue? {
        if case .success(let value) = self { return value }
        return nil
    }

    var errorValue: AgentError? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

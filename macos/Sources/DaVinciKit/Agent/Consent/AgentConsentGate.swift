import AppKit
import Foundation

/// The consent gate for app calls (docs/agents.md#consent-and-safety). It
/// runs in the router before a handler body: reading and viewing are free,
/// change is free and undoable, input into a pane the agent did not create
/// needs one grant per pane per session, and a person must confirm the few
/// calls that can lose work or reach outside daVinci.
///
/// Nothing an agent reads from a pane can grant anything. Grants change only
/// when the person answers a native confirmation.
@MainActor
public final class AgentConsentGate {
    public static let shared = AgentConsentGate()

    public struct Prompt: Equatable, Sendable {
        public let agent: String
        public let message: String
        public let pane: String?

        public init(agent: String, message: String, pane: String?) {
            self.agent = agent
            self.message = message
            self.pane = pane
        }
    }

    public enum ConfirmResult: Sendable {
        case allowed
        case denied
        case cancelled
        case timedOut
    }

    /// Tests and preview checks replace the native confirmation. `nil` uses
    /// an `NSAlert` sheet asking the person Allow or Don't Allow.
    public var answerPrompt: (@MainActor (Prompt) async -> Bool)?

    private struct Pending {
        let agentKey: String
        let resolve: @MainActor (ConfirmResult) -> Void
    }

    private var createdPanes: [String: Set<String>] = [:]
    private var inputGrants: Set<String> = []
    private var contentGrants: Set<String> = []
    private var pending: [UUID: Pending] = [:]

    private init() {}

    /// How long an unanswered confirmation stays open before it is denied.
    public static let promptTimeout: Duration = .seconds(60)

    // MARK: - Identity

    public static func agentLabel(_ context: AgentCallContext) -> String {
        if let name = context.agentName, !name.isEmpty { return name }
        if let pane = context.pane, !pane.isEmpty { return "Agent in \(String(pane.prefix(8)))" }
        return context.clientKind
    }

    static func agentKey(_ context: AgentCallContext) -> String {
        if let name = context.agentName, !name.isEmpty { return "name:\(name)" }
        if let pane = context.pane, !pane.isEmpty { return "pane:\(pane)" }
        return "kind:\(context.clientKind)"
    }

    /// An agent owns the pane it runs in and every pane it creates.
    public func noteAgentContext(_ context: AgentCallContext) {
        if let pane = context.pane, !pane.isEmpty {
            createdPanes[Self.agentKey(context), default: []].insert(pane)
        }
    }

    public func noteCreatedPanes(_ panes: [String], for context: AgentCallContext) {
        guard !panes.isEmpty else { return }
        createdPanes[Self.agentKey(context), default: []].formUnion(panes)
    }

    public func createdPanes(for context: AgentCallContext) -> Set<String> {
        createdPanes[Self.agentKey(context)] ?? []
    }

    public func hasInputGrant(pane: String, context: AgentCallContext) -> Bool {
        inputGrants.contains(grantKey(pane: pane, context: context))
    }

    private func grantKey(pane: String, context: AgentCallContext) -> String {
        "\(Self.agentKey(context))|\(pane)"
    }

    // MARK: - The gate

    /// Returns the refusal for a call, or nil when it may run. A prompt that
    /// the person answers Allow records the grant and lets this call run.
    public func refusal(
        method: String,
        params: JSONValue,
        context: AgentCallContext
    ) async -> AgentError? {
        noteAgentContext(context)
        switch method {
        case "actions.invoke":
            guard let id = params["action"]?.stringValue,
                  let action = ShortcutAction(rawValue: id)
            else { return nil }
            switch action.effect {
            case .read, .view, .change, .destructive:
                return nil
            case .input:
                let target = params["pane"]?.stringValue ?? focusedPaneID()
                guard let target, !target.isEmpty else { return nil }
                return await requireInputGrant(
                    pane: target,
                    context: context,
                    verb: action == .paste ? "paste into" : "type in"
                )
            case .readContent:
                let target = params["pane"]?.stringValue ?? focusedPaneID()
                guard let target, !target.isEmpty else { return nil }
                return await requireContentGrant(pane: target, context: context)
            case .needsPerson:
                let label = Self.agentLabel(context)
                let what =
                    action == .quit
                    ? "quit daVinci"
                    : action == .addRemoteHost
                    ? "add a remote host"
                    : action.title.lowercased()
                let result = await ask(
                    Prompt(
                        agent: label,
                        message: "Allow \(label) to \(what)?",
                        pane: nil
                    ),
                    context: context
                )
                return result == .allowed ? nil : refuse(result, reason: "needs_person")
            }
        case "config.set":
            guard let key = params["key"]?.stringValue else { return nil }
            if ConfigSchema.entry(for: key)?.personOnly == true {
                return AgentError(code: "denied", message: "person_only")
            }
            if key == "history.save" {
                let label = Self.agentLabel(context)
                let result = await ask(
                    Prompt(
                        agent: label,
                        message: "Allow \(label) to change what history is saved?",
                        pane: nil
                    ),
                    context: context
                )
                return result == .allowed ? nil : refuse(result, reason: "needs_person")
            }
            return nil
        case "machine.connect", "machine.open":
            let label = Self.agentLabel(context)
            let host = params["host"]?.stringValue ?? "a remote machine"
            let what =
                method == "machine.connect"
                ? "connect to \(host)"
                : "open a pane on \(host)"
            let result = await ask(
                Prompt(agent: label, message: "Allow \(label) to \(what)?", pane: nil),
                context: context
            )
            return result == .allowed ? nil : refuse(result, reason: "needs_person")
        case "ui.find", "pane.image":
            guard let target = params["pane"]?.stringValue, !target.isEmpty else { return nil }
            return await requireContentGrant(pane: target, context: context)
        case "consent.input":
            return nil
        default:
            return nil
        }
    }

    private func refuse(_ result: ConfirmResult, reason: String) -> AgentError {
        switch result {
        case .cancelled:
            AgentError(code: "cancelled", message: "Stop ended this call.")
        case .allowed:
            AgentError(code: "denied", message: reason)
        case .denied, .timedOut:
            AgentError(code: "denied", message: reason)
        }
    }

    // MARK: - Grants

    /// True when the agent created the pane in this session or the person
    /// already granted typing into it.
    public func allowsInput(pane: String, context: AgentCallContext) -> Bool {
        if context.pane == pane { return true }
        if createdPanes[Self.agentKey(context)]?.contains(pane) == true { return true }
        return inputGrants.contains(grantKey(pane: pane, context: context))
    }

    /// Asks for an input grant on `pane` and waits up to 60 s for the person.
    /// Returns nil when allowed, otherwise `denied` with `needs_grant` or
    /// `cancelled` after Stop.
    public func requireInputGrant(
        pane: String,
        context: AgentCallContext,
        verb: String = "type in"
    ) async -> AgentError? {
        noteAgentContext(context)
        if allowsInput(pane: pane, context: context) { return nil }
        let label = Self.agentLabel(context)
        let title = paneTitle(pane)
        let result = await ask(
            Prompt(agent: label, message: "Allow \(label) to \(verb) \(title)?", pane: pane),
            context: context
        )
        switch result {
        case .allowed:
            inputGrants.insert(grantKey(pane: pane, context: context))
            return nil
        case .denied, .timedOut:
            return AgentError(code: "denied", message: "needs_grant")
        case .cancelled:
            return AgentError(code: "cancelled", message: "Stop ended this call.")
        }
    }

    /// Copying files between this Mac and another machine reaches further than
    /// typing in the pane, so the person confirms every call.
    public func requireCopyConsent(
        _ copy: String,
        pane: String,
        context: AgentCallContext
    ) async -> AgentError? {
        let label = Self.agentLabel(context)
        let result = await ask(
            Prompt(agent: label, message: "Allow \(label) to \(copy)?", pane: pane),
            context: context
        )
        return result == .allowed ? nil : refuse(result, reason: "needs_person")
    }

    /// Reading pane text or an image sends it to the model provider, so it
    /// needs one grant per pane per session.
    public func requireContentGrant(
        pane: String,
        context: AgentCallContext
    ) async -> AgentError? {
        noteAgentContext(context)
        let key = grantKey(pane: pane, context: context)
        if contentGrants.contains(key) { return nil }
        // The person only needs to allow reading a pane the agent did not start.
        if context.pane == pane || createdPanes[Self.agentKey(context)]?.contains(pane) == true {
            return nil
        }
        let label = Self.agentLabel(context)
        let title = paneTitle(pane)
        let result = await ask(
            Prompt(agent: label, message: "Allow \(label) to read \(title)?", pane: pane),
            context: context
        )
        switch result {
        case .allowed:
            contentGrants.insert(key)
            return nil
        case .denied, .timedOut:
            return AgentError(code: "denied", message: "needs_grant")
        case .cancelled:
            return AgentError(code: "cancelled", message: "Stop ended this call.")
        }
    }

    public func hasContentGrant(pane: String, context: AgentCallContext) -> Bool {
        contentGrants.contains(grantKey(pane: pane, context: context))
    }

    /// Stop: cancels pending confirmations for one agent, or for all agents
    /// when `agent` is nil. Waiting calls answer `cancelled`.
    public func stop(agent context: AgentCallContext? = nil) {
        let key = context.map(Self.agentKey)
        let ids = pending.compactMap { id, entry in
            key == nil || entry.agentKey == key ? id : nil
        }
        for id in ids {
            finish(id, .cancelled)
        }
    }

    /// Clears every grant and pending prompt. Tests call this between cases;
    /// grants never outlive the app session.
    public func reset() {
        stop()
        createdPanes.removeAll()
        inputGrants.removeAll()
        contentGrants.removeAll()
    }

    // MARK: - Confirmation

    private func ask(_ prompt: Prompt, context: AgentCallContext) async -> ConfirmResult {
        let id = UUID()
        let agentKey = Self.agentKey(context)
        return await withCheckedContinuation { continuation in
            pending[id] = Pending(agentKey: agentKey) { result in
                continuation.resume(returning: result)
            }
            Task { @MainActor in
                let allowed = await self.present(prompt)
                self.finish(id, allowed ? .allowed : .denied)
            }
            Task { @MainActor in
                try? await Task.sleep(for: Self.promptTimeout)
                self.finish(id, .timedOut)
            }
        }
    }

    private func finish(_ id: UUID, _ result: ConfirmResult) {
        guard let entry = pending.removeValue(forKey: id) else { return }
        entry.resolve(result)
    }

    private func present(_ prompt: Prompt) async -> Bool {
        if let answerPrompt {
            return await answerPrompt(prompt)
        }
        let alert = NSAlert()
        alert.messageText = prompt.message
        alert.informativeText = "An agent is acting in daVinci. Only you can allow it."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")
        let window = AgentWindowRegistry.shared.targetWindow(forPane: prompt.pane)
        guard let window else {
            return alert.runModal() == .alertFirstButtonReturn
        }
        return await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { response in
                continuation.resume(returning: response == .alertFirstButtonReturn)
            }
        }
    }

    private func focusedPaneID() -> String? {
        if let key = NSApp.keyWindow, let session = AgentWindowRegistry.shared.session(for: key) {
            return session.selectedPaneID
        }
        return AgentWindowRegistry.shared.entries.first?.session.selectedPaneID
    }

    private func paneTitle(_ paneID: String) -> String {
        if let host = AgentWindowRegistry.shared.host(ofPane: paneID),
           let details = host.session.agentPaneDetails(paneID: paneID),
           !details.title.isEmpty
        {
            return details.title
        }
        return "pane \(String(paneID.prefix(8)))"
    }
}

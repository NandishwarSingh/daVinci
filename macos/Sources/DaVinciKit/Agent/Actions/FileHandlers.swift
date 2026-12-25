import AppKit
import Foundation

enum AgentFileHandlers {
    @MainActor
    static func register(into router: AgentRouter) {
        router.register(PaneDropHandler())
        router.register(PaneDownloadHandler())
    }
}

/// What the file calls take from the app, and their parameter rules.
@MainActor
enum AgentFileAccess {
    /// The question names every path, so a call takes no more than a person
    /// reads. A folder is one path.
    static let maximumPaths = 10
    /// Files and folders in one call. Each file is its own SFTP run, so more
    /// than this could not finish in time.
    nonisolated static let maximumEntries = 2_000

    /// How much one call may copy. A download also leaves `reservedBytes` free,
    /// so a machine can't fill this Mac's disk.
    static var maximumBytes: Int64 = 10_000_000_000
    static var reservedBytes: Int64 = 1_000_000_000

    /// How long one call may copy files. `davinci mcp` waits a little longer,
    /// so the agent always gets the app's answer.
    static var timeout: Duration = .seconds(600)

    /// How long a stopped client may take to exit before the agent is answered.
    static var grace: Duration = .seconds(5)

    /// Nil when the disk doesn't say; `maximumBytes` still holds then.
    nonisolated static func freeBytes(on folder: URL) -> Int64? {
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return values?.volumeAvailableCapacity.map { Int64($0) }
    }

    /// The machine a session's panes run on, or nil for this Mac. Checks
    /// replace this and `launcher` to use a local SFTP server.
    static var remoteHost: (TerminalWindowSession) -> MachineHost? = { session in
        guard case let .remote(host) = session.endpoint else { return nil }
        return host
    }

    static var launcher: (MachineHost) -> any RemoteSFTPLaunching = { host in
        ProcessRemoteSFTPLauncher(port: host.port)
    }

    static func path(_ raw: JSONValue?, name: String) throws -> String {
        guard let text = raw?.stringValue, text.hasPrefix("/"), !text.utf8.contains(0) else {
            throw AgentError(code: "invalid_params", message: "\(name) must be an absolute path")
        }
        return text
    }

    static func paths(_ raw: JSONValue?, name: String) throws -> [String] {
        guard let values = raw?.arrayValue, (1...maximumPaths).contains(values.count) else {
            throw AgentError(
                code: "invalid_params",
                message: "\(name) must list 1 to \(maximumPaths) absolute paths"
            )
        }
        return try values.map { try path($0, name: name) }
    }

    static func overwrite(_ raw: JSONValue?) throws -> Bool {
        guard let raw else { return false }
        guard let value = raw.boolValue else {
            throw AgentError(code: "invalid_params", message: "overwrite must be true or false")
        }
        return value
    }

    /// Paths for the confirmation. The agent wrote them, so none may break the
    /// line, turn the text around or end its own quotes.
    static func shown(_ paths: [String]) -> String {
        let unsafe = CharacterSet.controlCharacters.union(.newlines)
            .union(CharacterSet(charactersIn: "“”"))
        return paths.map { path in
            let plain = String(String.UnicodeScalarView(
                path.unicodeScalars.map { unsafe.contains($0) ? "?" : $0 }
            ))
            return plain.count > 120 ? "“\(plain.prefix(60))…\(plain.suffix(59))”" : "“\(plain)”"
        }.joined(separator: ", ")
    }

    /// Follows the links in a path on this Mac, so the question names the
    /// place that is really read or written.
    nonisolated static func real(_ path: String) -> String {
        guard let resolved = realpath(path, nil) else { return path }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// `pane.drop {pane, files, directory?, overwrite?}` does what dropping files
/// on the pane does: it pastes their quoted paths. A path on this Mac means
/// nothing to a remote shell, so on a remote pane the files are uploaded first
/// and the remote paths are pasted. Focus stays where the person has it.
@MainActor
private struct PaneDropHandler: AgentHandler {
    let method = "pane.drop"
    let effect: AgentEffect = .input

    func handle(_ params: JSONValue, _ context: AgentCallContext) async throws -> JSONValue {
        let object = try AgentPaneTabAccess.object(params)
        let files = try AgentFileAccess.paths(object["files"], name: "files")
        let overwrite = try AgentFileAccess.overwrite(object["overwrite"])
        let given = try object["directory"].map { try AgentFileAccess.path($0, name: "directory") }
        let target = try AgentPaneTabAccess.paneTarget(object["pane"])
        guard let host = AgentFileAccess.remoteHost(target.session) else {
            guard given == nil else {
                throw AgentError(
                    code: "invalid_params",
                    message: "directory is only for a pane on a remote machine"
                )
            }
            if let refusal = await AgentConsentGate.shared.requireInputGrant(
                pane: target.paneID,
                context: context
            ) {
                throw refusal
            }
            guard paste(files, into: target) else {
                throw AgentError(code: "error", message: "the pane is not connected")
            }
            return .object([
                "pane_id": .string(target.paneID),
                "paths": .array(files.map { .string($0) }),
                "pasted": .bool(true),
            ])
        }

        let transfer = try AgentFileTransfer(host: host, pane: target.paneID, context: context)
        var directory = given
        if directory == nil { directory = await currentDirectory(of: target.paneID, in: target.session) }
        guard let directory, directory.hasPrefix("/") else {
            throw AgentError(
                code: "invalid_params",
                message: "directory is required: the pane's directory is not known"
            )
        }
        let plan = try await transfer.upload(files, to: directory, overwrite: overwrite)
        let paths = plan.roots.map {
            RemoteUploadPlanner.join(directory: plan.remoteDirectory, relative: $0)
        }
        // The files are there either way, so a pane that closed meanwhile is
        // reported and not an error.
        return transfer.result(
            plan,
            paths: paths,
            extra: ["pasted": .bool(paste(paths, into: target))]
        )
    }

    /// Asks the pane's daemon. The app only follows panes that are on screen,
    /// so the directory it holds for another one may be old.
    private func currentDirectory(of pane: String, in session: TerminalWindowSession) async -> String? {
        guard let params = try? JSONSerialization.data(withJSONObject: ["pane_id": pane]),
              let reply = try? await session.agentRequest(method: "pane.info", paramsJSON: params),
              let info = try? JSONSerialization.jsonObject(with: reply) as? [String: Any]
        else { return nil }
        return info["cwd"] as? String
    }

    private func paste(
        _ paths: [String],
        into target: (window: NSWindow, session: TerminalWindowSession, index: Int, paneID: String)
    ) -> Bool {
        let view = target.session.paneView(forPaneID: target.paneID)
        return (view?.insertPasteText(ShellQuoting.joined(paths)) ?? 0) > 0
    }
}

/// `pane.download {pane, paths, folder, overwrite?}` copies files and folders
/// from the machine a remote pane runs on into a folder on this Mac. Nothing
/// it fetches is opened, and `skipped` counts what it left out.
@MainActor
private struct PaneDownloadHandler: AgentHandler {
    let method = "pane.download"
    let effect: AgentEffect = .needsPerson

    func handle(_ params: JSONValue, _ context: AgentCallContext) async throws -> JSONValue {
        let object = try AgentPaneTabAccess.object(params)
        let paths = try AgentFileAccess.paths(object["paths"], name: "paths")
        let folder = try AgentFileAccess.path(object["folder"], name: "folder")
        let overwrite = try AgentFileAccess.overwrite(object["overwrite"])
        let target = try AgentPaneTabAccess.paneTarget(object["pane"])
        guard let host = AgentFileAccess.remoteHost(target.session) else {
            throw AgentError(code: "invalid_params", message: "the pane is on this Mac")
        }
        let transfer = try AgentFileTransfer(host: host, pane: target.paneID, context: context)
        let (plan, names, skipped) = try await transfer.download(
            paths,
            into: folder,
            overwrite: overwrite
        )
        let root = plan.localFolder?.path ?? folder
        return transfer.result(
            plan,
            paths: names.map { RemoteUploadPlanner.join(directory: root, relative: $0) },
            extra: ["skipped": .number(Double(skipped))]
        )
    }
}

/// One call's copy to or from one machine, with the planners and sessions in
/// `Remote/`. Every step ends when the person presses Stop or time runs out.
@MainActor
private struct AgentFileTransfer {
    private let host: MachineHost
    private let pane: String
    private let context: AgentCallContext
    private let machine: RemoteSSHHost
    private let launcher: any RemoteSFTPLaunching
    private let activity: UUID?
    private let deadline: ContinuousClock.Instant

    /// Make this before the call's first `await`. After one, the pane's latest
    /// activity can be another call's, and its end would look like Stop.
    init(host: MachineHost, pane: String, context: AgentCallContext) throws {
        guard let machine = RemoteSSHHost(host.sshDestination) else {
            throw AgentError(code: "error", message: "the pane's machine has no SSH address")
        }
        activity = AgentActivityCenter.shared.activity(forPane: pane)?.id
        self.host = host
        self.pane = pane
        self.context = context
        self.machine = machine
        launcher = AgentFileAccess.launcher(host)
        deadline = .now + AgentFileAccess.timeout
    }

    private func ask(_ copy: String) async throws {
        if let refusal = await AgentConsentGate.shared.requireCopyConsent(
            copy,
            pane: pane,
            context: context
        ) {
            throw refusal
        }
    }

    func upload(
        _ paths: [String],
        to directory: String,
        overwrite: Bool
    ) async throws -> RemoteTransferPlan {
        // A link named directly keeps its name here, and the planner refuses it.
        let files = try await reading {
            paths.map { path in
                let url = URL(fileURLWithPath: path)
                return URL(fileURLWithPath: AgentFileAccess.real(url.deletingLastPathComponent().path))
                    .appendingPathComponent(url.lastPathComponent)
            }
        }
        try await ask(
            "upload \(AgentFileAccess.shown(files.map(\.path))) from this Mac to "
                + "\(AgentFileAccess.shown([directory])) on \(host)"
                + (overwrite ? ", replacing files there," : "")
                + " and paste the paths in the pane"
        )
        let listing = try await list(directory)
        let machine = machine
        let existing = Set(listing.entries.map(\.name))
        let plan = try await reading {
            try RemoteUploadPlanner().plan(
                localItems: files,
                machine: machine,
                remoteDirectory: directory,
                existingRemoteNames: existing,
                overwrite: overwrite,
                maximumEntries: AgentFileAccess.maximumEntries
            )
        }
        try await copy(plan)
        return plan
    }

    func download(
        _ paths: [String],
        into path: String,
        overwrite: Bool
    ) async throws -> (plan: RemoteTransferPlan, names: [String], skipped: Int) {
        let (directory, wanted) = try split(paths)
        let folder = try await reading {
            URL(fileURLWithPath: AgentFileAccess.real(path), isDirectory: true)
        }
        try await ask(
            "download \(AgentFileAccess.shown(paths)) from \(host) into "
                + "\(AgentFileAccess.shown([folder.path])) on this Mac"
                + (overwrite ? ", replacing files there" : "")
        )
        let listing = try await list(directory)
        var names: [String] = []
        var entries: [RemoteDownloadEntry] = []
        var skipped = 0
        for name in wanted {
            guard let entry = listing.entries.first(where: { $0.name == name }) else {
                throw AgentError(code: "not_found", message: "no readable \(name) in \(directory) on \(host)")
            }
            names.append(entry.name)
            switch entry.kind {
            case .file:
                entries.append(RemoteDownloadEntry(
                    relativePath: entry.name,
                    byteSize: entry.byteSize ?? 0,
                    isDirectory: false
                ))
            case .directory:
                entries.append(RemoteDownloadEntry(relativePath: entry.name, isDirectory: true))
                let found = try await walk(
                    RemoteUploadPlanner.join(directory: directory, relative: entry.name),
                    room: AgentFileAccess.maximumEntries - entries.count
                )
                skipped += found.skipped
                entries += found.entries.map {
                    RemoteDownloadEntry(
                        relativePath: "\(entry.name)/\($0.relativePath)",
                        byteSize: $0.byteSize,
                        isDirectory: $0.isDirectory
                    )
                }
            case .symlink, .other:
                throw AgentError(code: "invalid_params", message: "\(name) is not a regular file or folder")
            }
        }
        let machine = machine
        let (planned, roots) = (entries, names)
        let plan = try await reading {
            // The planner looks at files. A folder that is there would be
            // merged into, and an upload doesn't do that either.
            let there = roots.filter {
                FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path)
            }
            guard overwrite || there.isEmpty else {
                throw RemoteFilePlanError.destinationExists(there.sorted())
            }
            return try RemoteDownloadPlanner().plan(
                entries: planned,
                machine: machine,
                remoteDirectory: directory,
                into: folder,
                overwrite: overwrite
            )
        }
        try await copy(plan)
        return (plan, names, skipped)
    }

    func result(
        _ plan: RemoteTransferPlan,
        paths: [String],
        extra: [String: JSONValue] = [:]
    ) -> JSONValue {
        let result: [String: JSONValue] = [
            "pane_id": .string(pane),
            "host": .string(host.rawValue),
            "paths": .array(paths.map { .string($0) }),
            "files": .number(Double(plan.totalFiles)),
            "bytes": .number(Double(plan.totalBytes)),
        ]
        return .object(result.merging(extra) { first, _ in first })
    }

    /// The folder every path is in, and the names inside it. One folder per
    /// call keeps two files with the same name from meeting in one download.
    private func split(_ paths: [String]) throws -> (directory: String, names: [String]) {
        var directories: Set<String> = []
        var names: [String] = []
        for path in paths {
            guard let clean = try? RemoteFilePath.normalizedDirectory(path),
                  let slash = clean.lastIndex(of: "/"),
                  let name = RemoteFilePath.safeName(String(clean[clean.index(after: slash)...]))
            else {
                throw AgentError(code: "invalid_params", message: "\(path) can't name a remote file")
            }
            directories.insert(slash == clean.startIndex ? "/" : String(clean[..<slash]))
            if !names.contains(name) { names.append(name) }
        }
        guard let directory = directories.first, directories.count == 1 else {
            throw AgentError(code: "invalid_params", message: "paths must all be in one folder on the machine")
        }
        return (directory, names)
    }

    private func list(_ directory: String) async throws -> RemoteFolderListing {
        let lister = RemoteFolderLister(launcher: launcher)
        return try await step(cancel: lister.cancel) { done in
            lister.list(machine: machine, directory: directory, completion: done)
        }
    }

    private func walk(
        _ directory: String,
        room: Int
    ) async throws -> (entries: [RemoteDownloadEntry], skipped: Int) {
        let walker = RemoteFolderWalker(
            lister: RemoteFolderLister(launcher: launcher),
            maximumEntries: room
        )
        let entries = try await step(cancel: walker.cancel) { done in
            walker.walk(machine: machine, directory: directory, completion: done)
        }
        return (entries, walker.skipped)
    }

    private func copy(_ plan: RemoteTransferPlan) async throws {
        var limit = AgentFileAccess.maximumBytes
        if let folder = plan.localFolder {
            let free = try await reading { AgentFileAccess.freeBytes(on: folder) }
            if let free { limit = min(limit, max(0, free - AgentFileAccess.reservedBytes)) }
        }
        guard plan.totalBytes <= limit else {
            throw AgentError(
                code: "limit_exceeded",
                message: "too large: \(plan.totalBytes) bytes, and one call can copy \(limit) now"
            )
        }
        let session = RemoteFileTransferSession(plan: plan, launcher: launcher, maximumBytes: limit)
        do {
            _ = try await step(cancel: session.cancel, start: session.start)
        } catch let error as AgentError {
            let done = session.progress
            throw AgentError(
                code: error.code,
                message: "\(error.message) \(done.completedFiles) of \(done.totalFiles) files were copied."
            )
        }
    }

    /// Reads this Mac's disk on another thread. A large folder takes a while,
    /// and a network disk that is gone may never answer.
    private func reading<Value: Sendable>(
        _ read: @escaping @Sendable () throws -> Value
    ) async throws -> Value {
        try await step(cancel: {}) { done in
            Task.detached(priority: .userInitiated) {
                let result = Result { try read() }
                await done(result)
            }
        }
    }

    /// Runs one step. Stop and the deadline count while it runs and once it is
    /// done, and a step that doesn't end when told to is left behind.
    private func step<Value: Sendable, Failure: Error>(
        cancel: @escaping @MainActor () -> Void,
        start: (@escaping @MainActor (Result<Value, Failure>) -> Void) -> Void
    ) async throws -> Value {
        let answer = AgentFileAnswer<Value>()
        let watch = Task { @MainActor in
            while !Task.isCancelled {
                if let reason = interruption() {
                    cancel()
                    try? await Task.sleep(for: AgentFileAccess.grace)
                    answer.resolve(.failure(reason))
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
        defer { watch.cancel() }
        let result = await withCheckedContinuation { continuation in
            answer.continuation = continuation
            start { answer.resolve($0.mapError { $0 }) }
        }
        if let reason = interruption() { throw reason }
        do {
            return try result.get()
        } catch {
            throw describe(error)
        }
    }

    /// Stop clears the activity the endpoint recorded for this call.
    private func interruption() -> AgentError? {
        if let activity, !AgentActivityCenter.shared.activities.contains(where: { $0.id == activity }) {
            return AgentError(code: "cancelled", message: "Stop ended this call.")
        }
        if ContinuousClock.now >= deadline {
            return AgentError(code: "timeout", message: "The copy took too long.")
        }
        return nil
    }

    private func describe(_ error: any Error) -> AgentError {
        switch error {
        case RemoteFilePlanError.destinationExists(let names):
            let shown = names.prefix(5).joined(separator: ", ")
            let more = names.count > 5 ? " and \(names.count - 5) more" : ""
            return AgentError(
                code: "exists",
                message: "already there: \(shown)\(more). Pass overwrite to replace."
            )
        case RemoteFilePlanError.unsafeLocalFolder:
            return AgentError(code: "not_found", message: "folder must be a folder on this Mac")
        case RemoteFilePlanError.symbolicLink(let name):
            return AgentError(code: "invalid_params", message: "\(name) is a symbolic link")
        case RemoteFilePlanError.cannotRead(let name):
            return AgentError(code: "not_found", message: "\(name) is missing or can't be read")
        case RemoteFilePlanError.notAFile(let name):
            return AgentError(code: "invalid_params", message: "\(name) can't be copied")
        case RemoteFilePlanError.tooManyItems, RemoteFolderListFailure.tooManyEntries:
            return AgentError(
                code: "invalid_params",
                message: "too many files: one call copies up to \(AgentFileAccess.maximumEntries), "
                    + "from folders with up to \(RemoteFolderListingParser.maximumEntries)"
            )
        case RemoteFilePlanError.sameName(let name):
            return AgentError(
                code: "invalid_params",
                message: "\(name) has the same name as another file here on a Mac disk"
            )
        case is RemoteFilePlanError, is RemoteFilePathError, RemoteFolderListFailure.unsafeDirectory:
            return AgentError(code: "invalid_params", message: "a path is not safe to copy")
        case RemoteTransferFailure.tooLarge:
            return AgentError(code: "limit_exceeded", message: "\(host) sent more than one call can copy now.")
        case is RemoteFolderListFailure:
            return AgentError(
                code: "error",
                message: "could not list the folder on \(host): it may not exist, or SSH needs a password"
            )
        default:
            return AgentError(code: "error", message: "The copy with \(host) failed.")
        }
    }
}

/// Hands the first answer to a waiting step and ignores a later one.
@MainActor
private final class AgentFileAnswer<Value: Sendable> {
    var continuation: CheckedContinuation<Result<Value, any Error>, Never>?

    func resolve(_ result: Result<Value, any Error>) {
        continuation?.resume(returning: result)
        continuation = nil
    }
}

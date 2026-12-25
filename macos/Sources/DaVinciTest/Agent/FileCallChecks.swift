import AppKit
@testable import DaVinciKit
import Foundation

/// `pane.drop` and `pane.download` over the app endpoint. The remote side is
/// the system's own `sftp-server` on a local folder, so the real client, batch
/// files and listings run without SSH.
@MainActor
enum FileCallChecks {
    static func run(_ check: (String, Bool) -> Void) {
        launcherChecks(check)
        plannerChecks(check)
        endpointChecks(check)
    }

    private static func launcherChecks(_ check: (String, Bool) -> Void) {
        check(
            "files: the machine's port reaches sftp",
            ProcessRemoteSFTPLauncher(port: 2222).options.suffix(2) == ["-P", "2222"]
                && !ProcessRemoteSFTPLauncher().options.contains("-P")
        )
        let host = MachineHost(rawValue: "dev@example.test:2222")
        let session = host.flatMap { try? TerminalWindowSession(endpoint: .remote($0)) }
        check(
            "files: a remote session names its machine and a local one does not",
            session.map(AgentFileAccess.remoteHost) == host
                && (try? TerminalWindowSession()).map(AgentFileAccess.remoteHost) == .some(nil)
        )
    }

    private static func plannerChecks(_ check: (String, Bool) -> Void) {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("davinci-files-many-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for index in 0..<3 {
            FileManager.default.createFile(atPath: folder.path + "/\(index)", contents: nil)
        }
        func upload(limit: Int) throws -> Int {
            try RemoteUploadPlanner().plan(
                localItems: [folder],
                machine: RemoteSSHHost("dev")!,
                remoteDirectory: "/srv",
                maximumEntries: limit
            ).totalFiles
        }
        var refused: RemoteFilePlanError?
        do { _ = try upload(limit: 3) } catch { refused = error as? RemoteFilePlanError }
        check(
            "files: an upload stops at its entry limit",
            (try? upload(limit: 4)) == 3 && refused == .tooManyItems
        )
        let listing = RemoteFolderListingParser.parse(
            """
            drwxr-xr-x    ? ann staff       96 Dec  4 17:06 .
            -rw-r--r--    ? ann staff        1 Dec  4 17:06 \\360\\237.txt
            -rw-r--r--    ? ann staff        1 Dec  4 17:06 \u{e9}
            -rw-r--r--    ? ann staff        1 Dec  4 17:06 e\u{301}
            """,
            directory: "/srv"
        )
        check(
            "files: a listing counts the names it leaves out",
            listing.entries.map(\.name) == ["\u{e9}"] && listing.unreadable == 2
        )
    }

    private static func endpointChecks(_ check: (String, Bool) -> Void) {
        guard let fixture = FileCallFixture() else {
            check("files: the endpoint, pane and folders are ready", false)
            return
        }
        defer { fixture.stop() }
        localChecks(fixture, check)
        uploadChecks(fixture, check)
        downloadChecks(fixture, check)
        sizeChecks(fixture, check)
        parameterChecks(fixture, check)
        endingChecks(fixture, check)
    }

    // MARK: - A pane on this Mac

    private static func localChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        fixture.host = nil
        fixture.answer = false
        let file = fixture.write("a b's.txt", "one")
        let denied = fixture.drop([file])
        check(
            "files: a drop on a pane the agent did not start asks first",
            denied?.errorCode == "denied" && denied?.errorReason == "needs_grant"
                && fixture.prompts.last?.hasPrefix("Allow claude to type in ") == true
                && fixture.pastes.isEmpty
        )
        fixture.answer = true
        let responder = fixture.window.firstResponder
        let dropped = fixture.drop([file, file])
        let quoted = ShellQuoting.quote(file)
        check(
            "files: a local drop pastes the quoted paths and copies nothing",
            dropped?.result?["pasted"]?.boolValue == true
                && fixture.pasted("\(quoted) \(quoted)")
                && fixture.remoteNames.isEmpty
        )
        check("files: a drop leaves the focus alone", fixture.window.firstResponder === responder)
        check(
            "files: a local pane has no directory and nothing to download",
            fixture.drop([file], ["directory": .string("/tmp")])?.errorCode == "invalid_params"
                && fixture.download([file])?.errorCode == "invalid_params"
        )
    }

    // MARK: - Uploads

    private static func uploadChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        fixture.host = MachineHost(rawValue: "dev@stub:2222")
        fixture.answer = false
        let file = fixture.write("a b's.txt", "one")
        let into: [String: JSONValue] = ["directory": .string(fixture.remote.path)]
        let before = fixture.pastes.count
        let denied = fixture.drop([file], into)
        check(
            "files: a grant to type doesn't cover an upload, and a refusal sends nothing",
            denied?.errorCode == "denied" && denied?.errorReason == "needs_person"
                && fixture.prompts.last?.hasPrefix("Allow claude to upload ") == true
                && fixture.prompts.last?.contains("/a b's.txt” from this Mac to “") == true
                && fixture.prompts.last?.hasSuffix("” on dev@stub:2222 and paste the paths in the pane?") == true
                && fixture.launches == 0 && fixture.remoteNames.isEmpty
        )
        fixture.answer = true
        check(
            "files: a remote pane with no known directory needs one",
            fixture.drop([file])?.errorCode == "invalid_params" && fixture.launches == 0
        )

        _ = fixture.write("src/deep/one.txt", "deep")
        let accented = fixture.write("é ü.txt", "new")
        let folder = fixture.local.appendingPathComponent("src").path
        let sent = fixture.drop([folder, file, accented], into)
        let remotePaths = ["src", "a b's.txt", "é ü.txt"].map { fixture.remote.path + "/" + $0 }
        check(
            "files: an upload copies files and folders to the machine",
            sent?.result?["files"]?.numberValue == 3 && sent?.result?["bytes"]?.numberValue == 10
                && fixture.readRemote("a b's.txt") == "one"
                && fixture.readRemote("src/deep/one.txt") == "deep"
                && fixture.readRemote("é ü.txt") == "new"
                && fixture.lastPort == 2222
        )
        check(
            "files: the pane gets the remote paths in the order given, never the local ones",
            sent?.result?["paths"]?.arrayValue == remotePaths.map { .string($0) }
                && fixture.pasted(ShellQuoting.joined(remotePaths))
                && fixture.pastes.count == before + 1
        )

        _ = fixture.write("é ü.txt", "newer")
        let refused = fixture.drop([accented], into)
        check(
            "files: an upload refuses a name that is there, also outside ASCII with no locale",
            refused?.errorCode == "exists" && refused?.errorMessage?.contains("é ü.txt") == true
                && fixture.readRemote("é ü.txt") == "new"
                && fixture.pastes.count == before + 1
        )
        let prompts = fixture.prompts.count
        let replaced = fixture.drop([accented], into.merging(["overwrite": .bool(true)]) { $1 })
        check(
            "files: overwrite replaces it after asking again, and no staging name is left",
            replaced?.result?["files"]?.numberValue == 1
                && fixture.prompts.count == prompts + 1
                && fixture.prompts.last?.contains(", replacing files there,") == true
                && fixture.readRemote("é ü.txt") == "newer"
                && !fixture.remoteNames.contains { $0.hasPrefix(".davinci-part-") }
        )
        let home = fixture.write("home.txt", "home")
        fixture.movePane(to: fixture.remote.path)
        check(
            "files: an upload goes to the pane's own directory when none is given",
            fixture.drop([home])?.result?["files"]?.numberValue == 1
                && fixture.readRemote("home.txt") == "home"
        )
        let alias = fixture.local.appendingPathComponent("alias").path
        try? FileManager.default.createSymbolicLink(atPath: alias, withDestinationPath: folder)
        let behind = fixture.drop([alias + "/deep"], into)
        check(
            "files: the question names the real place of a file behind a link",
            behind?.result?["files"]?.numberValue == 1
                && fixture.prompts.last?.contains("/local side/src/deep” from") == true
                && fixture.prompts.last?.contains("alias") == false
        )
        let link = fixture.local.appendingPathComponent("link").path
        try? FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: file)
        check(
            "files: a symbolic link, a missing file and a missing remote folder are refused",
            fixture.drop([link], into)?.errorCode == "invalid_params"
                && fixture.drop([file + ".no"], into)?.errorCode == "not_found"
                && fixture.drop([file], ["directory": .string("/no/such/folder")])?.errorCode == "error"
        )
    }

    // MARK: - Downloads

    private static func downloadChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        let remote = fixture.remote.path
        fixture.writeRemote("logs/día.txt", "log")
        fixture.writeRemote("[x]*.txt", "glob")
        fixture.writeRemote("logs/.hidden", "dot")
        fixture.writeRemote("x1.txt", "other")
        try? FileManager.default.createSymbolicLink(
            atPath: remote + "/logs/link",
            withDestinationPath: "/etc/hosts"
        )
        fixture.answer = false
        let launches = fixture.launches
        let denied = fixture.download([remote + "/x1.txt"])
        check(
            "files: a download asks first, with the machine and the folder",
            denied?.errorReason == "needs_person" && fixture.launches == launches
                && fixture.prompts.last?.contains("/x1.txt” from dev@stub:2222 into “") == true
                && fixture.prompts.last?.hasSuffix("/downloads” on this Mac?") == true
        )
        fixture.answer = true
        let got = fixture.download([remote + "/logs", remote + "/[x]*.txt"])
        check(
            "files: a download copies files and folders, and reads a name as a name",
            got?.result?["files"]?.numberValue == 3
                && fixture.readDownload("logs/día.txt") == "log"
                && fixture.readDownload("logs/.hidden") == "dot"
                && fixture.readDownload("[x]*.txt") == "glob"
                && fixture.downloadedNames == ["[x]*.txt", "logs"]
        )
        check(
            "files: a download says how many entries it left out",
            got?.result?["skipped"]?.numberValue == 1
        )
        fixture.writeRemote("proj/new.txt", "new")
        fixture.makeDownload("proj/mine.txt", "mine")
        check(
            "files: a folder that is there is not merged into",
            fixture.download([remote + "/proj"])?.errorCode == "exists"
                && fixture.readDownload("proj/new.txt") == nil
        )
        fixture.removeDownload("proj")
        fixture.writeRemote("[x]*.txt", "changed")
        let again = fixture.download([remote + "/[x]*.txt"])
        let kept = fixture.readDownload("[x]*.txt")
        let replaced = fixture.download([remote + "/[x]*.txt"], ["overwrite": .bool(true)])
        check(
            "files: a download keeps a file that is there unless overwrite is set",
            again?.errorCode == "exists" && kept == "glob"
                && replaced?.result?["files"]?.numberValue == 1
                && fixture.readDownload("[x]*.txt") == "changed"
        )
        try? FileManager.default.createSymbolicLink(
            atPath: remote + "/link",
            withDestinationPath: "/etc/hosts"
        )
        check(
            "files: a remote link, a missing file and two folders in one call are refused",
            fixture.download([remote + "/link"])?.errorCode == "invalid_params"
                && fixture.download([remote + "/none"])?.errorCode == "not_found"
                && fixture.download([remote + "/x1.txt", "/etc/hosts"])?.errorCode == "invalid_params"
                && fixture.downloadedNames == ["[x]*.txt", "logs"]
        )
    }

    private static func sizeChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        let (maximum, reserved) = (AgentFileAccess.maximumBytes, AgentFileAccess.reservedBytes)
        defer { (AgentFileAccess.maximumBytes, AgentFileAccess.reservedBytes) = (maximum, reserved) }
        let names = fixture.downloadedNames
        fixture.writeRemote("size.bin", "12345")
        let path = [fixture.remote.path + "/size.bin"]
        let launches = fixture.launches

        AgentFileAccess.maximumBytes = 4
        let listed = fixture.download(path)
        let sent = fixture.drop([fixture.write("size up.bin", "12345")])
        check(
            "files: a copy that is too large is refused before it starts",
            listed?.errorCode == "limit_exceeded" && sent?.errorCode == "limit_exceeded"
                && fixture.launches == launches + 2 && fixture.readRemote("size up.bin") == nil
        )
        AgentFileAccess.maximumBytes = 5
        fixture.onLaunch = { if !$0.capturesOutput { fixture.writeRemote("size.bin", "123456") } }
        let grown = fixture.download(path)
        fixture.onLaunch = nil
        check(
            "files: a machine that sends more than it listed is stopped at the limit",
            grown?.errorCode == "limit_exceeded"
                && grown?.errorMessage?.hasSuffix("0 of 1 files were copied.") == true
                && fixture.downloadedNames == names
        )
        AgentFileAccess.maximumBytes = maximum
        AgentFileAccess.reservedBytes = .max
        let full = fixture.download(path)
        check("files: a download leaves room on the disk", full?.errorCode == "limit_exceeded")
        AgentFileAccess.reservedBytes = 0
        AgentFileAccess.maximumBytes = 6
        check(
            "files: a copy of exactly the limit is fine",
            fixture.download(path)?.result?["files"]?.numberValue == 1
                && fixture.readDownload("size.bin") == "123456"
        )
        fixture.removeDownload("size.bin")
    }

    // MARK: - Parameters

    private static func parameterChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        let launches = fixture.launches
        let file = fixture.write("a b's.txt", "one")
        let many = [JSONValue](repeating: .string(file), count: AgentFileAccess.maximumPaths + 1)
        let lists: [JSONValue?] = [
            nil, .string(file), .array([]), .array(many), .array([.number(1)]),
            .array([.string("")]), .array([.string("relative")]), .array([.string("/a\0b")]),
        ]
        let folder = JSONValue.string(fixture.downloads.path)
        let refused = lists.allSatisfy { list in
            fixture.call("pane.drop", ["files": list])?.errorCode == "invalid_params"
                && fixture.call("pane.download", ["paths": list, "folder": folder])?.errorCode
                    == "invalid_params"
        }
        check("files: a bad list of paths is refused", refused)
        check(
            "files: a bad folder, directory, overwrite, path or pane is refused",
            fixture.download(["/etc/hosts"], ["folder": .string("here")])?.errorCode == "invalid_params"
                && fixture.drop([file], ["directory": .string("~")])?.errorCode == "invalid_params"
                && fixture.drop([file], ["directory": .string("/a/../b")])?.errorCode == "invalid_params"
                && fixture.drop([file], ["overwrite": .string("yes")])?.errorCode == "invalid_params"
                && fixture.download(["/"])?.errorCode == "invalid_params"
                && fixture.download(["/a/.."])?.errorCode == "invalid_params"
                && fixture.drop([file], ["pane": .string("bad")])?.errorCode == "invalid_params"
                && fixture.drop([file], ["pane": .string(String(repeating: "a", count: 32))])?.errorCode
                    == "not_found"
        )
        check("files: a refused call never reaches the machine", fixture.launches == launches)
        let long = "/tmp/" + String(repeating: "x", count: 4_000)
        check(
            "files: a path can't reshape the question about it",
            AgentFileAccess.shown(["/a\nb\u{202E}c\u{2028}d”e", "/2"]) == "“/a?b?c?d?e”, “/2”"
                && AgentFileAccess.shown([long]).count == 122
        )
    }

    // MARK: - Stop and time

    private static func endingChecks(_ fixture: FileCallFixture, _ check: (String, Bool) -> Void) {
        let file = fixture.write("slow.txt", "slow")
        let into: [String: JSONValue] = ["directory": .string(fixture.remote.path)]
        let pastes = fixture.pastes.count
        let stopped = StuckSFTPProcess()
        stopped.onStart = { AgentActivityCenter.shared.stop() }
        fixture.stuck = stopped
        let cancelled = fixture.drop([file], into)
        check(
            "files: Stop ends a copy that is running and pastes nothing",
            cancelled?.errorCode == "cancelled" && stopped.terminated
                && cancelled?.errorMessage?.hasSuffix("0 of 1 files were copied.") == true
                && fixture.readRemote("slow.txt") == nil && fixture.pastes.count == pastes
        )
        fixture.stuck = nil
        fixture.onLaunch = { if $0.capturesOutput { AgentActivityCenter.shared.stop() } }
        let launches = fixture.launches
        let between = fixture.drop([file], into)
        fixture.onLaunch = nil
        check(
            "files: Stop between two steps starts nothing more",
            between?.errorCode == "cancelled" && fixture.launches == launches + 1
        )
        let deaf = StuckSFTPProcess()
        deaf.ignoresTerminate = true
        deaf.onStart = { AgentActivityCenter.shared.stop() }
        fixture.stuck = deaf
        let grace = AgentFileAccess.grace
        AgentFileAccess.grace = .milliseconds(200)
        let answered = fixture.drop([file], into)
        AgentFileAccess.grace = grace
        check(
            "files: a client that ignores Stop doesn't keep the agent waiting",
            answered?.errorCode == "cancelled" && deaf.terminated
        )
        let slow = StuckSFTPProcess()
        fixture.stuck = slow
        let limit = AgentFileAccess.timeout
        AgentFileAccess.timeout = .milliseconds(400)
        let late = fixture.drop([file], into)
        AgentFileAccess.timeout = limit
        fixture.stuck = nil
        check(
            "files: a copy that takes too long ends with timeout",
            late?.errorCode == "timeout" && slow.terminated && fixture.pastes.count == pastes
        )
        // Another call on the pane starts while the drop asks for the pane's
        // directory, and ends while the drop is still busy.
        var other: UUID?
        fixture.onHost = { pane in
            Task { @MainActor in
                other = AgentActivityCenter.shared.begin(agent: "other", step: "pane.focus", pane: pane)
            }
        }
        fixture.onLaunch = { _ in other.map(AgentActivityCenter.shared.end) }
        let unhurt = fixture.drop([fixture.write("busy.txt", "busy")])
        fixture.onHost = nil
        fixture.onLaunch = nil
        check(
            "files: the end of another call on the pane doesn't look like Stop",
            other != nil && unhurt?.result?["files"]?.numberValue == 1
        )
        check(
            "files: the activity log keeps no paths",
            AgentActivityLog.shared.entries.contains { $0.action == "pane.drop" }
                && !AgentActivityLog.shared.entries.contains { "\($0)".contains("slow.txt") }
        )
    }
}

/// A client that never finishes by itself.
@MainActor
private final class StuckSFTPProcess: RemoteSFTPProcess {
    var isRunning = true
    var onExit: ((Int32) -> Void)?
    let output = Data()
    var terminated = false
    var ignoresTerminate = false
    var onStart: (() -> Void)?

    func terminate() {
        terminated = true
        guard !ignoresTerminate else { return }
        isRunning = false
        onExit?(15)
    }
}

/// A window on the test daemon, an agent connected to the endpoint, and three
/// folders: this Mac's files, the machine's files and the downloads.
@MainActor
private final class FileCallFixture: RemoteSFTPLaunching {
    let window: NSWindow
    let local: URL
    let remote: URL
    let downloads: URL
    var host: MachineHost?
    var answer = false
    var stuck: StuckSFTPProcess?
    var onLaunch: ((RemoteSFTPCommand) -> Void)?
    var onHost: ((String?) -> Void)?
    private(set) var prompts: [String] = []
    private(set) var launches = 0
    private(set) var lastPort: UInt16?

    private let root: URL
    private let daemon: TemporaryDaemon
    private let session: TerminalWindowSession
    private let client: AgentTestClient
    private let socket: (directory: String, path: String)
    private let previousHost = AgentFileAccess.remoteHost
    private let previousLauncher = AgentFileAccess.launcher
    /// No locale, as in an app started from the Finder.
    private let sftp = ProcessRemoteSFTPLauncher(
        options: ["-D", "/usr/libexec/sftp-server"],
        environment: [:]
    )

    init?() {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("davinci-files-\(UUID().uuidString)", isDirectory: true)
        local = root.appendingPathComponent("local side", isDirectory: true)
        remote = root.appendingPathComponent("remote side", isDirectory: true)
        downloads = root.appendingPathComponent("downloads", isDirectory: true)
        for folder in [local, remote, downloads] {
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        socket = AgentTestSocket.fresh("files")
        guard let daemon = try? TemporaryDaemon(),
              let session = try? TerminalWindowSession(socketPath: daemon.path)
        else { return nil }
        self.daemon = daemon
        self.session = session
        window = AppWindow.make(version: "test")
        window.isReleasedWhenClosed = false
        session.attach(to: window)
        window.makeKeyAndOrderFront(nil)
        session.start()
        AppEndpoint.stop()
        AgentConsentGate.shared.reset()
        AgentActivityCenter.shared.reset()
        AgentActivityLog.shared.reset()
        guard AppEndpoint.start(socketPath: socket.path),
              pumpUntil(timeout: 8, { session.isReady && (session.selectedPaneView?.streamID ?? 0) != 0 }),
              let client = AgentTestClient(path: socket.path),
              client.handshake(clientKind: "mcp", agentName: "claude") != nil
        else { return nil }
        self.client = client
        AgentFileAccess.remoteHost = { [unowned self] session in
            onHost?(session.selectedPaneID)
            return host
        }
        AgentFileAccess.launcher = { [unowned self] host in
            lastPort = host.port
            return self
        }
        AgentConsentGate.shared.answerPrompt = { [unowned self] prompt in
            prompts.append(prompt.message)
            return answer
        }
    }

    func stop() {
        client.close()
        AppEndpoint.stop()
        AgentFileAccess.remoteHost = previousHost
        AgentFileAccess.launcher = previousLauncher
        AgentConsentGate.shared.answerPrompt = nil
        AgentConsentGate.shared.reset()
        AgentActivityCenter.shared.reset()
        window.orderOut(nil)
        session.onWindowEmpty = nil
        daemon.stop()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(atPath: socket.directory)
    }

    func launch(_ command: RemoteSFTPCommand) throws -> any RemoteSFTPProcess {
        launches += 1
        onLaunch?(command)
        guard let stuck, !command.capturesOutput else { return try sftp.launch(command) }
        if let onStart = stuck.onStart { Task { @MainActor in onStart() } }
        return stuck
    }

    func movePane(to directory: String) {
        daemon.setPaneInfo("{\"cwd\":\"\(directory)\"}")
    }

    // MARK: - Calls

    func call(_ method: String, _ params: [String: JSONValue?]) -> AgentTestResponse? {
        var object = params.compactMapValues { $0 }
        if object["pane"] == nil { object["pane"] = .string(session.selectedPaneID ?? "") }
        return pumpRequest(client, method, .object(object))
    }

    func drop(_ files: [String], _ extra: [String: JSONValue] = [:]) -> AgentTestResponse? {
        let params: [String: JSONValue] = ["files": .array(files.map { .string($0) })]
        return call("pane.drop", params.merging(extra) { $1 })
    }

    func download(_ paths: [String], _ extra: [String: JSONValue] = [:]) -> AgentTestResponse? {
        let params: [String: JSONValue] = [
            "paths": .array(paths.map { .string($0) }),
            "folder": .string(downloads.path),
        ]
        return call("pane.download", params.merging(extra) { $1 })
    }

    // MARK: - What happened

    var pastes: [Data] { daemon.recorder.orderedPayloads(type: 35) }

    func pasted(_ text: String) -> Bool {
        pumpUntil(timeout: 3) { pastes.last?.suffix(text.utf8.count) == Data(text.utf8) }
    }

    func write(_ name: String, _ text: String) -> String { Self.write(name, text, in: local) }
    func writeRemote(_ name: String, _ text: String) { _ = Self.write(name, text, in: remote) }
    func makeDownload(_ name: String, _ text: String) { _ = Self.write(name, text, in: downloads) }
    func removeDownload(_ name: String) {
        try? FileManager.default.removeItem(at: downloads.appendingPathComponent(name))
    }
    func readRemote(_ name: String) -> String? { Self.read(name, in: remote) }
    func readDownload(_ name: String) -> String? { Self.read(name, in: downloads) }
    var remoteNames: [String] { Self.names(in: remote) }
    var downloadedNames: [String] { Self.names(in: downloads) }

    private static func write(_ name: String, _ text: String, in folder: URL) -> String {
        let url = folder.appendingPathComponent(name)
        try? FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? Data(text.utf8).write(to: url)
        return url.path
    }

    private static func read(_ name: String, in folder: URL) -> String? {
        try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
    }

    private static func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }
}

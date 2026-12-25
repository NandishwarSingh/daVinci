import Foundation

/// One run of the system SFTP client. `batch` is the exact command text that
/// the launcher writes to a private file and passes with `-b`; it is never
/// handed to a shell.
public struct RemoteSFTPCommand: Equatable, Sendable {
    public let machine: RemoteSSHHost
    public let batch: String
    public let capturesOutput: Bool

    public init(machine: RemoteSSHHost, batch: String, capturesOutput: Bool = false) {
        self.machine = machine
        self.batch = batch
        self.capturesOutput = capturesOutput
    }
}

/// A started SFTP client the app can observe and stop.
@MainActor
public protocol RemoteSFTPProcess: AnyObject {
    var isRunning: Bool { get }
    var onExit: ((Int32) -> Void)? { get set }
    /// Standard output collected during the run. Only meaningful when the
    /// command asked to capture output and the process has exited.
    var output: Data { get }
    func terminate()
}

@MainActor
public protocol RemoteSFTPLaunching: AnyObject {
    func launch(_ command: RemoteSFTPCommand) throws -> any RemoteSFTPProcess
}

/// Builds the small batch files used by the system SFTP client.
///
/// Commands are prefixed with `@` so the client does not echo them, and remote
/// directory creation is prefixed with `-` so an existing directory is not a
/// failure. Every path goes through `RemoteFilePath.batchQuoted`, which rejects
/// the control characters that would start a new batch line.
public enum RemoteSFTPBatch {
    public static func directoryListing(_ directory: String) throws -> String {
        let quoted = try quote(directory)
        return "@cd \(quoted)\n@ls -la\n"
    }

    /// The `cd` fails when the directory is neither new nor already there.
    public static func makeDirectory(_ path: String) throws -> String {
        let quoted = try quote(path)
        return "-@mkdir \(quoted)\n@cd \(quoted)\n"
    }

    public static func download(remotePath: String, localURL: URL) throws -> String {
        "@get \(try quote(remotePath)) \(try quote(localURL.path))\n"
    }

    /// Upload to a staging name, then rename only after the put succeeds. The
    /// batch aborts on a failed put, so an interrupted transfer never creates
    /// the final remote name. A plain `rename` replaces a file that is there;
    /// with `-l` the server refuses, whatever a listing showed before.
    public static func upload(
        localURL: URL,
        remoteStagingPath: String,
        remoteFinalPath: String,
        overwrite: Bool = false
    ) throws -> String {
        let local = try quote(localURL.path)
        let staging = try quote(remoteStagingPath)
        let final = try quote(remoteFinalPath)
        let rename = overwrite ? "@rename" : "@rename -l"
        return "@put \(local) \(staging)\n\(rename) \(staging) \(final)\n"
    }

    public static func removeFile(_ path: String) throws -> String {
        "-@rm \(try quote(path))\n"
    }

    public static func cleanup(files: [String]) throws -> String {
        try files.map { "-@rm \(try quote($0))\n" }.joined()
    }

    private static func quote(_ path: String) throws -> String {
        guard let quoted = RemoteFilePath.batchQuoted(path) else {
            throw RemoteFilePathError.controlCharacter
        }
        return quoted
    }
}

public enum RemoteEntryKind: Equatable, Sendable {
    case file
    case directory
    case symlink
    case other
}

public struct RemoteDirectoryEntry: Equatable, Sendable {
    public let name: String
    public let kind: RemoteEntryKind
    public let byteSize: Int64?

    public init(name: String, kind: RemoteEntryKind, byteSize: Int64? = nil) {
        self.name = name
        self.kind = kind
        self.byteSize = byteSize
    }

    public var isDirectory: Bool { kind == .directory }
}

public struct RemoteFolderListing: Equatable, Sendable {
    public let directory: String
    public let entries: [RemoteDirectoryEntry]
    /// Lines with a name that can't be used or that is the same as another
    /// one here, so a caller can say so.
    public let unreadable: Int

    public init(directory: String, entries: [RemoteDirectoryEntry], unreadable: Int = 0) {
        self.directory = directory
        self.entries = entries
        self.unreadable = unreadable
    }

    public var directories: [RemoteDirectoryEntry] {
        entries.filter(\.isDirectory)
    }
}

/// Parses the `ls -l` output of the system SFTP client.
///
/// The server controls every line, so a line that does not have the long
/// listing shape, or whose name is not one safe component, is skipped. The
/// parser is bounded and never trusts the server's count.
public enum RemoteFolderListingParser {
    public static let maximumEntries = 10_000

    public static func parse(
        _ output: String,
        directory: String,
        maximumEntries: Int = maximumEntries
    ) -> RemoteFolderListing {
        var entries: [RemoteDirectoryEntry] = []
        var seen: Set<String> = []
        var unreadable = 0
        let limit = max(0, maximumEntries)

        // Only `\n` ends a line: a name can hold other line separators.
        for rawLine in output.unicodeScalars.split(separator: "\n") {
            if entries.count >= limit { break }
            let line = String(rawLine)
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard !line.hasPrefix("sftp>") else { continue }
            guard let entry = parseLine(line) else {
                if !line.hasSuffix(" .") && !line.hasSuffix(" ..") { unreadable += 1 }
                continue
            }
            guard seen.insert(entry.name).inserted else {
                unreadable += 1
                continue
            }
            entries.append(entry)
        }
        return RemoteFolderListing(
            directory: directory,
            entries: entries,
            unreadable: unreadable
        )
    }

    /// The mode, link count, owner and group, then the size, month, day and
    /// time, then the name. An owner or group can have spaces in it, so the
    /// size is the first number with a month after it.
    private static func parseLine(_ line: String) -> RemoteDirectoryEntry? {
        let fields = line.split(separator: " ", omittingEmptySubsequences: true)
        guard fields.count >= 9, let first = fields[0].first,
              let sizeIndex = (4...(fields.count - 5)).first(where: {
                  Int64(fields[$0]) != nil && fields[$0 + 1].count == 3
                      && fields[$0 + 1].allSatisfy(\.isLetter)
              })
        else { return nil }
        let kind: RemoteEntryKind
        switch first {
        case "-": kind = .file
        case "d": kind = .directory
        case "l": kind = .symlink
        default: kind = .other
        }
        let size = Int64(fields[sizeIndex])
        let rest = line[fields[sizeIndex + 3].endIndex...].dropFirst()
        guard let name = RemoteFilePath.safeName(String(rest)) else {
            return nil
        }
        return RemoteDirectoryEntry(name: name, kind: kind, byteSize: size)
    }
}

public enum RemoteFolderListFailure: Error, Equatable, Sendable {
    case unsafeDirectory
    case launchFailed
    case commandFailed(Int32)
    case cancelled
    case tooManyEntries
}

/// Runs one remote `ls -l` and returns safe entries for a folder picker. It is
/// a folder list, not a file manager: no entry is opened and no path is
/// changed outside the requested directory.
@MainActor
public final class RemoteFolderLister {
    private let launcher: any RemoteSFTPLaunching
    private var process: (any RemoteSFTPProcess)?
    private var completion:
        ((Result<RemoteFolderListing, RemoteFolderListFailure>) -> Void)?

    public init(launcher: any RemoteSFTPLaunching = ProcessRemoteSFTPLauncher()) {
        self.launcher = launcher
    }

    public var isRunning: Bool { completion != nil }

    public func list(
        machine: RemoteSSHHost,
        directory: String,
        completion: @escaping @MainActor (Result<RemoteFolderListing, RemoteFolderListFailure>) -> Void
    ) {
        guard self.completion == nil else { return }
        let normalized: String
        do {
            normalized = try RemoteFilePath.normalizedDirectory(directory)
        } catch {
            completion(.failure(.unsafeDirectory))
            return
        }
        let batch: String
        do {
            batch = try RemoteSFTPBatch.directoryListing(normalized)
        } catch {
            completion(.failure(.unsafeDirectory))
            return
        }
        self.completion = completion
        let command = RemoteSFTPCommand(
            machine: machine,
            batch: batch,
            capturesOutput: true
        )
        let started: any RemoteSFTPProcess
        do {
            started = try launcher.launch(command)
        } catch {
            self.completion = nil
            completion(.failure(.launchFailed))
            return
        }
        process = started
        started.onExit = { [weak self] status in
            guard let self else { return }
            self.finish(
                status: status,
                output: started.output,
                directory: normalized
            )
        }
    }

    public func cancel() {
        guard completion != nil else { return }
        process?.terminate()
        finish(status: nil, output: Data(), directory: "")
    }

    private func finish(status: Int32?, output: Data, directory: String) {
        guard let completion else { return }
        self.completion = nil
        process = nil
        guard let status else {
            completion(.failure(.cancelled))
            return
        }
        guard status == 0 else {
            completion(.failure(.commandFailed(status)))
            return
        }
        let text = String(decoding: output, as: UTF8.self)
        let maximum = RemoteFolderListingParser.maximumEntries
        let listing = RemoteFolderListingParser.parse(
            text,
            directory: directory,
            maximumEntries: maximum + 1
        )
        guard listing.entries.count <= maximum else {
            completion(.failure(.tooManyEntries))
            return
        }
        completion(.success(listing))
    }
}

/// The real launcher. It writes the batch to a private temporary directory and
/// runs `/usr/bin/sftp`; standard output is drained on a background queue so a
/// listing can never fill the pipe and stop the child.
@MainActor
public final class ProcessRemoteSFTPLauncher: RemoteSFTPLaunching {
    public static let maximumOutputBytes = 4 * 1_024 * 1_024

    let options: [String]
    private let environment: [String: String]

    /// `port` is the machine's SSH port, or nil to leave it to the SSH config.
    /// The time limits end a client whose server stopped answering.
    public convenience init(port: UInt16? = nil) {
        self.init(
            options: ["-o", "ConnectTimeout=15", "-o", "ServerAliveInterval=15"]
                + (port.map { ["-P", String($0)] } ?? [])
        )
    }

    /// `sftp` prints a name outside the locale's characters as octal escapes,
    /// which the listing parser drops as unsafe. An app started from the Finder
    /// has no locale, so the client always gets UTF-8.
    init(
        options: [String],
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) {
        self.options = options
        self.environment = environment
            .filter { $0.key != "LC_ALL" }
            .merging(["LC_CTYPE": "UTF-8"]) { _, utf8 in utf8 }
    }

    public func launch(_ command: RemoteSFTPCommand) throws -> any RemoteSFTPProcess {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("davinci-sftp-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let batchURL = directory.appendingPathComponent("commands", isDirectory: false)
        do {
            guard let data = command.batch.data(using: .utf8) else {
                throw RemoteFilePathError.controlCharacter
            }
            try data.write(to: batchURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: batchURL.path
            )
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sftp")
        process.arguments = ["-q", "-b", batchURL.path] + options + ["--", command.machine.value]
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice

        let handle = ProcessRemoteSFTPProcess()
        let pipe: Pipe?
        if command.capturesOutput {
            let output = Pipe()
            process.standardOutput = output
            pipe = output
        } else {
            process.standardOutput = FileHandle.nullDevice
            pipe = nil
        }

        handle.attach(process, batchDirectory: directory)
        if let pipe {
            pipe.fileHandleForReading.readabilityHandler = { fileHandle in
                let data = fileHandle.availableData
                guard !data.isEmpty else { return }
                if handle.append(data) {
                    Task { @MainActor in handle.terminate() }
                }
            }
        }
        process.terminationHandler = { finished in
            if let pipe {
                pipe.fileHandleForReading.readabilityHandler = nil
                let rest = pipe.fileHandleForReading.readDataToEndOfFile()
                if !rest.isEmpty {
                    _ = handle.append(rest)
                }
            }
            let status = finished.terminationStatus
            Task { @MainActor in handle.deliverExit(status) }
        }
        do {
            try process.run()
        } catch {
            pipe?.fileHandleForReading.readabilityHandler = nil
            handle.abandon()
            throw error
        }
        return handle
    }
}

/// Output arrives on a pipe queue, not the main actor. A lock keeps the
/// bounded buffer correct without making every chunk hop to the main thread.
private final class SFTPOutputBuffer: @unchecked Sendable {
    private let lock = NSLock()
    private let maximum: Int
    private var data = Data()

    init(maximum: Int) {
        self.maximum = maximum
    }

    func append(_ chunk: Data) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard data.count < maximum else { return true }
        let room = maximum - data.count
        data.append(chunk.prefix(room))
        return data.count >= maximum
    }

    var value: Data {
        lock.lock()
        defer { lock.unlock() }
        return data
    }
}

@MainActor
final class ProcessRemoteSFTPProcess: RemoteSFTPProcess {
    private var process: Process?
    private var batchDirectory: URL?
    private let buffer = SFTPOutputBuffer(
        maximum: ProcessRemoteSFTPLauncher.maximumOutputBytes
    )
    var onExit: ((Int32) -> Void)?

    init() {}

    func attach(_ process: Process, batchDirectory: URL) {
        self.process = process
        self.batchDirectory = batchDirectory
    }

    var isRunning: Bool {
        process?.isRunning ?? false
    }

    var output: Data {
        buffer.value
    }

    /// Append captured output. Returns true when the bound was reached and the
    /// caller should stop the process.
    nonisolated func append(_ data: Data) -> Bool {
        buffer.append(data)
    }

    func terminate() {
        guard let process, process.isRunning else { return }
        process.terminate()
    }

    func abandon() {
        process = nil
        removeBatchDirectory()
    }

    func deliverExit(_ status: Int32) {
        process = nil
        removeBatchDirectory()
        let callback = onExit
        onExit = nil
        callback?(status)
    }

    private func removeBatchDirectory() {
        guard let directory = batchDirectory else { return }
        batchDirectory = nil
        try? FileManager.default.removeItem(at: directory)
    }
}

/// Walks one remote folder tree with one listing at a time and returns the
/// flattened entries a download plan needs. Paths are relative to `directory`,
/// so the caller passes that same path as the plan's remote directory.
/// Symlinks and other special entries are skipped, the entry count is bounded,
/// and the depth is bounded so a hostile server cannot keep the walk running.
@MainActor
public final class RemoteFolderWalker {
    public static let maximumDepth = 64

    private let lister: RemoteFolderLister
    private let maximumEntries: Int
    private let maximumDepth: Int
    private var pending: [(remote: String, relative: String, depth: Int)] = []
    private var entries: [RemoteDownloadEntry] = []
    private var seen: Set<String> = []
    private var completion:
        ((Result<[RemoteDownloadEntry], RemoteFolderListFailure>) -> Void)?
    /// Links, special files, unusable names and folders that are too deep.
    public private(set) var skipped = 0
    private var cancelled = false
    private var machine: RemoteSSHHost?

    public init(
        lister: RemoteFolderLister = RemoteFolderLister(),
        maximumEntries: Int = RemoteFolderListingParser.maximumEntries,
        maximumDepth: Int = maximumDepth
    ) {
        self.lister = lister
        self.maximumEntries = max(0, maximumEntries)
        self.maximumDepth = max(0, maximumDepth)
    }

    public var isRunning: Bool { completion != nil }

    /// List `directory` and every folder below it. Entries are relative to
    /// `directory`; symlinks below it are not followed.
    public func walk(
        machine: RemoteSSHHost,
        directory: String,
        completion: @escaping @MainActor (Result<[RemoteDownloadEntry], RemoteFolderListFailure>) -> Void
    ) {
        guard self.completion == nil else { return }
        let normalized: String
        do {
            normalized = try RemoteFilePath.normalizedDirectory(directory)
        } catch {
            completion(.failure(.unsafeDirectory))
            return
        }
        self.completion = completion
        self.machine = machine
        pending = [(normalized, "", 0)]
        entries = []
        seen = []
        skipped = 0
        cancelled = false
        startNext()
    }

    public func cancel() {
        guard completion != nil else { return }
        cancelled = true
        if lister.isRunning {
            lister.cancel()
            return
        }
        finish(.failure(.cancelled))
    }

    private func startNext() {
        guard completion != nil else { return }
        guard !cancelled else {
            finish(.failure(.cancelled))
            return
        }
        guard !pending.isEmpty else {
            finish(.success(entries))
            return
        }
        let next = pending.removeFirst()
        guard next.depth < maximumDepth else {
            skipped += 1
            startNext()
            return
        }
        guard let machine else {
            finish(.failure(.unsafeDirectory))
            return
        }
        lister.list(machine: machine, directory: next.remote) { [weak self] result in
            guard let self else { return }
            guard self.completion != nil else { return }
            switch result {
            case let .failure(error):
                self.finish(.failure(error))
            case let .success(listing):
                guard self.accept(listing, parent: next) else { return }
                self.startNext()
            }
        }
    }

    private func accept(
        _ listing: RemoteFolderListing,
        parent: (remote: String, relative: String, depth: Int)
    ) -> Bool {
        skipped += listing.unreadable
        for entry in listing.entries {
            let relative = Self.join(parent.relative, entry.name)
            switch entry.kind {
            case .directory:
                guard seen.insert(relative).inserted else { continue }
                guard entries.count < maximumEntries else {
                    finish(.failure(.tooManyEntries))
                    return false
                }
                entries.append(
                    RemoteDownloadEntry(relativePath: relative, isDirectory: true)
                )
                pending.append(
                    (
                        Self.join(parent.remote, entry.name),
                        relative,
                        parent.depth + 1
                    )
                )
            case .file:
                guard seen.insert(relative).inserted else { continue }
                guard entries.count < maximumEntries else {
                    finish(.failure(.tooManyEntries))
                    return false
                }
                entries.append(
                    RemoteDownloadEntry(
                        relativePath: relative,
                        byteSize: max(0, entry.byteSize ?? 0),
                        isDirectory: false
                    )
                )
            case .symlink, .other:
                skipped += 1
            }
        }
        return true
    }

    private static func join(_ base: String, _ name: String) -> String {
        if base.isEmpty { return name }
        return base.hasSuffix("/") ? base + name : base + "/" + name
    }

    private func finish(_ result: Result<[RemoteDownloadEntry], RemoteFolderListFailure>) {
        guard let completion else { return }
        self.completion = nil
        machine = nil
        pending = []
        completion(result)
    }
}

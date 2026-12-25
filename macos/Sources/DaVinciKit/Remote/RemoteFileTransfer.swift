import Darwin
import Foundation

public enum RemoteFilePlanError: Error, Equatable, Sendable {
    case noItems
    case unsafeLocalFolder
    case destinationExists([String])
    case symbolicLink(String)
    case notAFile(String)
    case cannotRead(String)
    case tooManyItems
    case sameName(String)
}

public enum RemoteTransferDirection: Equatable, Sendable {
    case upload
    case download
}

/// One file in a plan. Uploads keep the local source and a remote staging path;
/// downloads keep the remote source and a local staging URL. The final name is
/// only written by the finalize step.
public struct RemoteTransferItem: Equatable, Sendable {
    public let relativePath: String
    public let byteSize: Int64
    public let remotePath: String
    public let localURL: URL
    public let localStagingURL: URL?
    public let remoteStagingPath: String?

    public init(
        relativePath: String,
        byteSize: Int64,
        remotePath: String,
        localURL: URL,
        localStagingURL: URL? = nil,
        remoteStagingPath: String? = nil
    ) {
        self.relativePath = relativePath
        self.byteSize = byteSize
        self.remotePath = remotePath
        self.localURL = localURL
        self.localStagingURL = localStagingURL
        self.remoteStagingPath = remoteStagingPath
    }
}

public struct RemoteTransferPlan: Equatable, Sendable {
    public let direction: RemoteTransferDirection
    public let machine: RemoteSSHHost
    public let remoteDirectory: String
    public let localFolder: URL?
    public let directories: [String]
    public let items: [RemoteTransferItem]
    public let overwrite: Bool
    /// The names an upload gives the dropped items, in the order they came.
    public let roots: [String]

    public init(
        direction: RemoteTransferDirection,
        machine: RemoteSSHHost,
        remoteDirectory: String,
        localFolder: URL? = nil,
        directories: [String] = [],
        items: [RemoteTransferItem],
        overwrite: Bool,
        roots: [String] = []
    ) {
        self.direction = direction
        self.machine = machine
        self.remoteDirectory = remoteDirectory
        self.localFolder = localFolder
        self.directories = directories
        self.items = items
        self.overwrite = overwrite
        self.roots = roots
    }

    public var totalFiles: Int { items.count }
    public var totalBytes: Int64 { items.reduce(0) { Self.sum($0, $1.byteSize) } }

    /// A server states the sizes, so their sum must not be able to trap.
    static func sum(_ first: Int64, _ second: Int64) -> Int64 {
        let (sum, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : sum
    }
}

public struct RemoteTransferProgress: Equatable, Sendable {
    public var completedFiles: Int
    public var totalFiles: Int
    public var completedBytes: Int64
    public var totalBytes: Int64
    public var currentPath: String?

    public init(
        completedFiles: Int = 0,
        totalFiles: Int,
        completedBytes: Int64 = 0,
        totalBytes: Int64,
        currentPath: String? = nil
    ) {
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.currentPath = currentPath
    }

    public var fractionCompleted: Double {
        if totalBytes > 0 {
            return min(1, max(0, Double(completedBytes) / Double(totalBytes)))
        }
        guard totalFiles > 0 else { return 0 }
        return min(1, max(0, Double(completedFiles) / Double(totalFiles)))
    }
}

/// One entry from a recursive remote listing that the caller wants to fetch.
public struct RemoteDownloadEntry: Equatable, Sendable {
    public let relativePath: String
    public let byteSize: Int64
    public let isDirectory: Bool

    public init(relativePath: String, byteSize: Int64 = 0, isDirectory: Bool) {
        self.relativePath = relativePath
        self.byteSize = byteSize
        self.isDirectory = isDirectory
    }
}

/// Builds an upload that never writes a final name until the whole file has
/// arrived. Local folders are walked here; symlinks are refused rather than
/// followed so a selected folder cannot pull in data outside it.
public struct RemoteUploadPlanner {
    public init() {}

    public func plan(
        localItems: [URL],
        machine: RemoteSSHHost,
        remoteDirectory: String,
        existingRemoteNames: Set<String> = [],
        overwrite: Bool = false,
        maximumEntries: Int = RemoteFolderListingParser.maximumEntries,
        fileManager: FileManager = .default
    ) throws -> RemoteTransferPlan {
        let directory = try RemoteFilePath.normalizedDirectory(remoteDirectory)
        guard !localItems.isEmpty else { throw RemoteFilePlanError.noItems }
        let existing = Set(existingRemoteNames.map { $0.lowercased() })

        var usedTopLevel: Set<String> = []
        var roots: [(name: String, entries: [LocalEntry])] = []
        var collisions: [String] = []

        for url in localItems {
            guard url.isFileURL else { throw RemoteFilePlanError.notAFile(url.lastPathComponent) }
            guard let rawName = Self.remoteName(url) else {
                throw RemoteFilePlanError.notAFile(url.lastPathComponent)
            }
            let name = uniqueName(rawName, used: &usedTopLevel)
            if existing.contains(name.lowercased()) && !overwrite {
                collisions.append(name)
            }
            let entries = try enumerate(
                url: url,
                relativePath: name,
                maximumEntries: maximumEntries,
                fileManager: fileManager
            )
            roots.append((name, entries))
            guard roots.reduce(0, { $0 + $1.entries.count }) <= maximumEntries else {
                throw RemoteFilePlanError.tooManyItems
            }
        }

        guard collisions.isEmpty else {
            throw RemoteFilePlanError.destinationExists(collisions.sorted())
        }

        var directories: [String] = []
        var seenDirectories: Set<String> = []
        for root in roots {
            for entry in root.entries where entry.isDirectory {
                if seenDirectories.insert(entry.relativePath).inserted {
                    directories.append(entry.relativePath)
                }
            }
        }

        var items: [RemoteTransferItem] = []
        for root in roots {
            for entry in root.entries where !entry.isDirectory {
                let components = try RemoteFilePath.relativeComponents(entry.relativePath)
                let relative = components.joined(separator: "/")
                let parent = Self.parentPath(of: relative)
                let stagingName = Self.stagingName()
                let stagingRelative = parent.isEmpty ? stagingName : parent + "/" + stagingName
                items.append(
                    RemoteTransferItem(
                        relativePath: relative,
                        byteSize: max(0, entry.byteSize),
                        remotePath: Self.join(directory: directory, relative: relative),
                        localURL: entry.url,
                        remoteStagingPath: Self.join(
                            directory: directory,
                            relative: stagingRelative
                        )
                    )
                )
            }
        }
        guard !items.isEmpty || !directories.isEmpty else {
            throw RemoteFilePlanError.noItems
        }

        return RemoteTransferPlan(
            direction: .upload,
            machine: machine,
            remoteDirectory: directory,
            directories: directories,
            items: items,
            overwrite: overwrite,
            roots: roots.map(\.name)
        )
    }

    /// A file URL spells `é` as two characters. Linux keeps names as bytes, so
    /// that would be a different file from the one typed or already there.
    private static func remoteName(_ url: URL) -> String? {
        RemoteFilePath.safeName(url.lastPathComponent.precomposedStringWithCanonicalMapping)
    }

    private struct LocalEntry {
        let relativePath: String
        let url: URL
        let isDirectory: Bool
        let byteSize: Int64
    }

    private func enumerate(
        url: URL,
        relativePath: String,
        maximumEntries: Int,
        fileManager: FileManager
    ) throws -> [LocalEntry] {
        let attributes: [FileAttributeKey: Any]
        do {
            attributes = try fileManager.attributesOfItem(atPath: url.path)
        } catch {
            throw RemoteFilePlanError.cannotRead(relativePath)
        }
        guard let type = attributes[.type] as? FileAttributeType else {
            throw RemoteFilePlanError.cannotRead(relativePath)
        }
        switch type {
        case .typeSymbolicLink:
            throw RemoteFilePlanError.symbolicLink(relativePath)
        case .typeDirectory:
            var result = [
                LocalEntry(
                    relativePath: relativePath,
                    url: url,
                    isDirectory: true,
                    byteSize: 0
                )
            ]
            let children: [URL]
            do {
                children = try fileManager.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: []
                )
            } catch {
                throw RemoteFilePlanError.cannotRead(relativePath)
            }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard let childName = Self.remoteName(child) else {
                    throw RemoteFilePlanError.notAFile(child.lastPathComponent)
                }
                result.append(contentsOf: try enumerate(
                    url: child,
                    relativePath: relativePath + "/" + childName,
                    maximumEntries: maximumEntries,
                    fileManager: fileManager
                ))
                guard result.count <= maximumEntries else {
                    throw RemoteFilePlanError.tooManyItems
                }
            }
            return result
        case .typeRegular:
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            return [
                LocalEntry(
                    relativePath: relativePath,
                    url: url,
                    isDirectory: false,
                    byteSize: size
                )
            ]
        default:
            throw RemoteFilePlanError.notAFile(relativePath)
        }
    }

    private func uniqueName(_ suggested: String, used: inout Set<String>) -> String {
        let base = (suggested as NSString).deletingPathExtension
        let extensionName = (suggested as NSString).pathExtension
        var candidate = suggested
        var index = 2
        while used.contains(candidate.lowercased()) {
            candidate = extensionName.isEmpty
                ? "\(base)-\(index)"
                : "\(base)-\(index).\(extensionName)"
            index += 1
        }
        used.insert(candidate.lowercased())
        return candidate
    }

    private static func parentPath(of relative: String) -> String {
        let components = relative.split(separator: "/")
        guard components.count > 1 else { return "" }
        return components.dropLast().joined(separator: "/")
    }

    private static func stagingName() -> String {
        ".davinci-part-\(UUID().uuidString.lowercased())"
    }

    static func join(directory: String, relative: String) -> String {
        guard !relative.isEmpty else { return directory }
        return directory == "/" ? "/" + relative : directory + "/" + relative
    }
}

/// Builds a download into a user-chosen folder. Every relative component is a
/// single safe name, every target is re-checked for containment, and no
/// symlink below the chosen folder is followed.
public struct RemoteDownloadPlanner {
    public init() {}

    public func plan(
        entries: [RemoteDownloadEntry],
        machine: RemoteSSHHost,
        remoteDirectory: String,
        into localFolder: URL,
        overwrite: Bool = false,
        fileManager: FileManager = .default
    ) throws -> RemoteTransferPlan {
        let directory = try RemoteFilePath.normalizedDirectory(remoteDirectory)
        guard !entries.isEmpty else { throw RemoteFilePlanError.noItems }
        guard localFolder.isFileURL else { throw RemoteFilePlanError.unsafeLocalFolder }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(
            atPath: localFolder.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else {
            throw RemoteFilePlanError.unsafeLocalFolder
        }
        let root = localFolder.standardizedFileURL

        var directoryPaths: Set<String> = []
        var items: [RemoteTransferItem] = []
        var collisions: [String] = []

        for entry in entries.sorted(by: { $0.relativePath < $1.relativePath }) {
            let components = try RemoteFilePath.relativeComponents(entry.relativePath)
            let relative = components.joined(separator: "/")
            try RemoteFilePath.rejectSymbolicLinks(
                folder: root,
                relativeComponents: components,
                fileManager: fileManager
            )
            for parent in Self.parentPaths(of: relative) {
                directoryPaths.insert(parent)
            }

            if entry.isDirectory {
                directoryPaths.insert(relative)
                continue
            }

            let localURL = try RemoteFilePath.localURL(
                folder: root,
                relativeComponents: components
            )
            if fileManager.fileExists(atPath: localURL.path) {
                var childIsDirectory: ObjCBool = false
                _ = fileManager.fileExists(
                    atPath: localURL.path,
                    isDirectory: &childIsDirectory
                )
                if childIsDirectory.boolValue {
                    throw RemoteFilePlanError.notAFile(relative)
                }
                if !overwrite {
                    collisions.append(relative)
                    continue
                }
            }

            let stagingURL = localURL.deletingLastPathComponent()
                .appendingPathComponent(Self.stagingName(), isDirectory: false)
            if fileManager.fileExists(atPath: stagingURL.path) {
                throw RemoteFilePlanError.notAFile(stagingURL.lastPathComponent)
            }

            items.append(
                RemoteTransferItem(
                    relativePath: relative,
                    byteSize: max(0, entry.byteSize),
                    remotePath: RemoteUploadPlanner.join(
                        directory: directory,
                        relative: relative
                    ),
                    localURL: localURL,
                    localStagingURL: stagingURL
                )
            )
        }

        // A Mac disk takes `a` and `A` for one name, so one would replace the
        // other here, or two folders would become one.
        var taken: Set<String> = []
        for path in directoryPaths.sorted() + items.map(\.relativePath)
        where !taken.insert(path.lowercased()).inserted {
            throw RemoteFilePlanError.sameName(path)
        }

        guard collisions.isEmpty else {
            throw RemoteFilePlanError.destinationExists(collisions.sorted())
        }
        guard !items.isEmpty || !directoryPaths.isEmpty else {
            throw RemoteFilePlanError.noItems
        }

        return RemoteTransferPlan(
            direction: .download,
            machine: machine,
            remoteDirectory: directory,
            localFolder: root,
            directories: Self.parentFirst(Array(directoryPaths)),
            items: items,
            overwrite: overwrite
        )
    }

    private static func parentPaths(of relative: String) -> [String] {
        let components = relative.split(separator: "/")
        guard components.count > 1 else { return [] }
        var result: [String] = []
        for count in 1..<components.count {
            result.append(components.prefix(count).joined(separator: "/"))
        }
        return result
    }

    private static func parentFirst(_ paths: [String]) -> [String] {
        paths.sorted {
            let left = $0.split(separator: "/").count
            let right = $1.split(separator: "/").count
            return left == right ? $0 < $1 : left < right
        }
    }

    private static func stagingName() -> String {
        ".davinci-part-\(UUID().uuidString.lowercased())"
    }
}

public enum RemoteTransferFailure: Error, Equatable, Sendable {
    case cancelled
    case launchFailed(itemIndex: Int?)
    case commandFailed(itemIndex: Int?, status: Int32)
    case localWriteFailed(itemIndex: Int?)
    case tooLarge(itemIndex: Int)
}

/// Runs one plan. Each file is its own SFTP run, so the caller can see progress
/// between files and cancel the current one. Downloads fetch into a staging
/// URL and only move to the final URL after a zero exit. Uploads put to a
/// remote staging name and rename in the same batch, so an interrupted put
/// never reaches the final name.
@MainActor
public final class RemoteFileTransferSession {
    public let plan: RemoteTransferPlan
    public private(set) var progress: RemoteTransferProgress
    public var onProgress: ((RemoteTransferProgress) -> Void)?

    private let launcher: any RemoteSFTPLaunching
    private var process: (any RemoteSFTPProcess)?
    private var completion:
        ((Result<RemoteTransferPlan, RemoteTransferFailure>) -> Void)?
    private var fileIndex = 0
    private var cancelled = false
    private let maximumBytes: Int64
    private var receivedBytes: Int64 = 0
    private var sizeWatch: Task<Void, Never>?

    /// A download that puts more than `maximumBytes` on this Mac's disk ends
    /// with `tooLarge`. The server states the sizes in the plan and can send
    /// more, so the files themselves are measured.
    public init(
        plan: RemoteTransferPlan,
        launcher: any RemoteSFTPLaunching = ProcessRemoteSFTPLauncher(),
        maximumBytes: Int64 = .max
    ) {
        self.plan = plan
        self.launcher = launcher
        self.maximumBytes = maximumBytes
        self.progress = RemoteTransferProgress(
            totalFiles: plan.totalFiles,
            totalBytes: plan.totalBytes,
            currentPath: plan.items.first?.relativePath
        )
    }

    public var isRunning: Bool { completion != nil }

    public func start(
        completion: @escaping @MainActor (Result<RemoteTransferPlan, RemoteTransferFailure>) -> Void
    ) {
        guard self.completion == nil else { return }
        self.completion = completion
        notifyProgress()
        switch plan.direction {
        case .download:
            do {
                try prepareLocalDirectories()
            } catch {
                finish(.failure(.localWriteFailed(itemIndex: nil)))
                return
            }
            watchSize()
            startNextFile()
        case .upload:
            guard !plan.directories.isEmpty else {
                startNextFile()
                return
            }
            let batch = try? plan.directories.map { relative in
                try RemoteSFTPBatch.makeDirectory(
                    RemoteUploadPlanner.join(
                        directory: plan.remoteDirectory,
                        relative: relative
                    )
                )
            }.joined()
            guard let batch else {
                finish(.failure(.commandFailed(itemIndex: nil, status: -1)))
                return
            }
            launch(
                RemoteSFTPCommand(machine: plan.machine, batch: batch),
                itemIndex: nil
            ) { [weak self] status in
                self?.directoriesFinished(status: status)
            }
        }
    }

    /// Cancel the current run. If a process is alive the result is reported
    /// after it exits, so cleanup never races a still-writing client.
    public func cancel() {
        guard completion != nil else { return }
        cancelled = true
        if process != nil {
            process?.terminate()
            return
        }
        cleanupCurrentFile()
        finish(.failure(.cancelled))
    }

    private func directoriesFinished(status: Int32) {
        guard completion != nil else { return }
        process = nil
        guard !cancelled else {
            finish(.failure(.cancelled))
            return
        }
        guard status == 0 else {
            finish(.failure(.commandFailed(itemIndex: nil, status: status)))
            return
        }
        startNextFile()
    }

    private func startNextFile() {
        guard completion != nil else { return }
        guard !cancelled else {
            finish(.failure(.cancelled))
            return
        }
        guard fileIndex < plan.items.count else {
            progress.currentPath = nil
            notifyProgress()
            finish(.success(plan))
            return
        }
        let item = plan.items[fileIndex]
        let batch: String
        do {
            switch plan.direction {
            case .upload:
                guard let staging = item.remoteStagingPath else {
                    finish(.failure(.commandFailed(itemIndex: fileIndex, status: -1)))
                    return
                }
                batch = try RemoteSFTPBatch.upload(
                    localURL: item.localURL,
                    remoteStagingPath: staging,
                    remoteFinalPath: item.remotePath,
                    overwrite: plan.overwrite
                )
            case .download:
                guard let staging = item.localStagingURL else {
                    finish(.failure(.commandFailed(itemIndex: fileIndex, status: -1)))
                    return
                }
                batch = try RemoteSFTPBatch.download(
                    remotePath: item.remotePath,
                    localURL: staging
                )
            }
        } catch {
            finish(.failure(.commandFailed(itemIndex: fileIndex, status: -1)))
            return
        }
        launch(
            RemoteSFTPCommand(machine: plan.machine, batch: batch),
            itemIndex: fileIndex
        ) { [weak self] status in
            self?.fileFinished(status: status)
        }
    }

    private func launch(
        _ command: RemoteSFTPCommand,
        itemIndex: Int?,
        onExit: @escaping @MainActor (Int32) -> Void
    ) {
        do {
            let started = try launcher.launch(command)
            process = started
            started.onExit = onExit
        } catch {
            process = nil
            finish(.failure(.launchFailed(itemIndex: itemIndex)))
        }
    }

    private func fileFinished(status: Int32) {
        guard completion != nil else { return }
        process = nil
        guard !cancelled else {
            cleanupCurrentFile()
            finish(.failure(.cancelled))
            return
        }
        let received = RemoteTransferPlan.sum(receivedBytes, stagedBytes)
        guard received <= maximumBytes else {
            cleanupCurrentFile()
            finish(.failure(.tooLarge(itemIndex: fileIndex)))
            return
        }
        guard status == 0 else {
            cleanupCurrentFile()
            finish(.failure(.commandFailed(itemIndex: fileIndex, status: status)))
            return
        }
        if plan.direction == .download {
            guard finalizeDownload() else {
                cleanupCurrentFile()
                finish(.failure(.localWriteFailed(itemIndex: fileIndex)))
                return
            }
        }
        receivedBytes = received
        let item = plan.items[fileIndex]
        fileIndex += 1
        progress.completedFiles += 1
        progress.completedBytes = RemoteTransferPlan.sum(progress.completedBytes, item.byteSize)
        progress.currentPath = fileIndex < plan.items.count
            ? plan.items[fileIndex].relativePath
            : nil
        notifyProgress()
        startNextFile()
    }

    private func prepareLocalDirectories() throws {
        guard let root = plan.localFolder else {
            throw RemoteFilePlanError.unsafeLocalFolder
        }
        for relative in plan.directories {
            let components = try RemoteFilePath.relativeComponents(relative)
            try RemoteFilePath.rejectSymbolicLinks(
                folder: root,
                relativeComponents: components
            )
            let url = try RemoteFilePath.localURL(
                folder: root,
                relativeComponents: components
            )
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) {
                guard isDirectory.boolValue else {
                    throw RemoteFilePlanError.notAFile(relative)
                }
            } else {
                try FileManager.default.createDirectory(
                    at: url,
                    withIntermediateDirectories: true
                )
            }
        }
    }

    private func finalizeDownload() -> Bool {
        guard let item = currentItem,
              let staging = item.localStagingURL,
              let root = plan.localFolder else {
            return false
        }
        do {
            let components = try RemoteFilePath.relativeComponents(item.relativePath)
            try RemoteFilePath.rejectSymbolicLinks(
                folder: root,
                relativeComponents: components
            )
            try FileManager.default.createDirectory(
                at: item.localURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            // `rename` swaps a file in one step and refuses a folder;
            // `moveItem` refuses anything that is there.
            if plan.overwrite {
                return rename(staging.path, item.localURL.path) == 0
            }
            try FileManager.default.moveItem(at: staging, to: item.localURL)
            return true
        } catch {
            return false
        }
    }

    /// Bytes of the current download so far, or 0 for an upload.
    private var stagedBytes: Int64 {
        var info = stat()
        guard let staging = currentItem?.localStagingURL, lstat(staging.path, &info) == 0 else { return 0 }
        return info.st_size
    }

    /// Ends the client as soon as the files are too large. `fileFinished`
    /// checks again, so a file that is done before a look isn't missed.
    private func watchSize() {
        guard maximumBytes < .max else { return }
        sizeWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self else { return }
                if RemoteTransferPlan.sum(receivedBytes, stagedBytes) > maximumBytes {
                    process?.terminate()
                }
            }
        }
    }

    private var currentItem: RemoteTransferItem? {
        guard fileIndex < plan.items.count else { return nil }
        return plan.items[fileIndex]
    }

    private func cleanupCurrentFile() {
        guard let item = currentItem else { return }
        switch plan.direction {
        case .download:
            guard let staging = item.localStagingURL else { return }
            try? FileManager.default.removeItem(at: staging)
        case .upload:
            guard let staging = item.remoteStagingPath else { return }
            guard let batch = try? RemoteSFTPBatch.cleanup(files: [staging]) else { return }
            // Best effort: the final name was never touched, so a failed
            // cleanup can only leave a name with the staging prefix.
            _ = try? launcher.launch(
                RemoteSFTPCommand(machine: plan.machine, batch: batch)
            )
        }
    }

    private func notifyProgress() {
        onProgress?(progress)
    }

    private func finish(_ result: Result<RemoteTransferPlan, RemoteTransferFailure>) {
        guard let completion else { return }
        self.completion = nil
        process = nil
        sizeWatch?.cancel()
        completion(result)
    }
}

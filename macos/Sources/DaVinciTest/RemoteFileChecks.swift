@testable import DaVinciKit
import Foundation

/// App-runner checks for P17.9. They use a fake SFTP launcher, or the real
/// client on a local folder, so no SSH server or network is needed.
@MainActor
public enum RemoteFileChecks {
    public static func run(_ check: (String, Bool) -> Void) {
        pathChecks(check)
        listingChecks(check)
        uploadPlanChecks(check)
        downloadPlanChecks(check)
        uploadSessionChecks(check)
        downloadSessionChecks(check)
        folderListChecks(check)
        folderWalkChecks(check)
        realClientChecks(check)
    }

    private static func pathChecks(_ check: (String, Bool) -> Void) {
        func rejectsDirectory(_ text: String) -> Bool {
            do {
                _ = try RemoteFilePath.normalizedDirectory(text)
                return false
            } catch {
                return true
            }
        }

        check(
            "remote path: a trailing slash is removed",
            (try? RemoteFilePath.normalizedDirectory("/Users/guest/dev/")) == "/Users/guest/dev"
        )
        check(
            "remote path: root stays root",
            (try? RemoteFilePath.normalizedDirectory("/")) == "/"
        )
        check("remote path: a relative directory is rejected", rejectsDirectory("Users/guest"))
        check("remote path: a parent component is rejected", rejectsDirectory("/Users/../root"))
        check("remote path: a current component is rejected", rejectsDirectory("/Users/./guest"))
        check("remote path: a control character is rejected", rejectsDirectory("/Users/guest\ndev"))
        check("remote path: an empty path is rejected", rejectsDirectory(""))
        check(
            "remote path: the length bound is enforced",
            rejectsDirectory("/" + String(repeating: "a", count: RemoteFilePath.maximumPathLength))
        )

        check("remote name: a space is allowed", RemoteFilePath.safeName("a file.txt") == "a file.txt")
        check("remote name: a slash is rejected", RemoteFilePath.safeName("a/b") == nil)
        check("remote name: a backslash is rejected", RemoteFilePath.safeName("a\\b") == nil)
        check("remote name: a newline is rejected", RemoteFilePath.safeName("a\nb") == nil)
        check("remote name: a control character is rejected", RemoteFilePath.safeName("a\u{7}b") == nil)
        check("remote name: dot is rejected", RemoteFilePath.safeName(".") == nil)
        check("remote name: dot dot is rejected", RemoteFilePath.safeName("..") == nil)
        check("remote name: blank is rejected", RemoteFilePath.safeName("   ") == nil)
        check(
            "remote name: the length bound is enforced",
            RemoteFilePath.safeName(
                String(repeating: "a", count: RemoteFilePath.maximumNameLength + 1)
            ) == nil
        )

        check(
            "relative path: components split",
            (try? RemoteFilePath.relativeComponents("a/b.txt")) == ["a", "b.txt"]
        )
        func rejectsRelative(_ text: String) -> Bool {
            do {
                _ = try RemoteFilePath.relativeComponents(text)
                return false
            } catch {
                return true
            }
        }
        check("relative path: a parent is rejected", rejectsRelative("../a"))
        check("relative path: a leading slash is rejected", rejectsRelative("/a"))
        check("relative path: an empty component is rejected", rejectsRelative("a//b"))
        check("relative path: a dot component is rejected", rejectsRelative("a/./b"))

        check("sftp quote: a space is quoted", RemoteFilePath.batchQuoted("a b") == "\"a b\"")
        check(
            "sftp quote: a quote is escaped",
            RemoteFilePath.batchQuoted("q\"uote") == "\"q\\\"uote\""
        )
        check(
            "sftp quote: a backslash is escaped",
            RemoteFilePath.batchQuoted("back\\slash") == "\"back\\\\slash\""
        )
        check("sftp quote: a newline is rejected", RemoteFilePath.batchQuoted("a\nb") == nil)

        let root = temporaryDirectory("path")
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = temporaryDirectory("outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)

        check(
            "local path: a child is inside the chosen folder",
            (try? RemoteFilePath.localURL(folder: root, relativeComponents: ["a.txt"]))?
                .lastPathComponent == "a.txt"
        )
        check(
            "local path: a parent component cannot escape",
            (try? RemoteFilePath.localURL(folder: root, relativeComponents: [".."])) == nil
        )
        check(
            "local path: a slash cannot escape",
            (try? RemoteFilePath.localURL(folder: root, relativeComponents: ["a/b"])) == nil
        )

        let link = root.appendingPathComponent("link", isDirectory: false)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        check(
            "local path: a symlink below the folder is refused",
            (try? RemoteFilePath.rejectSymbolicLinks(
                folder: root,
                relativeComponents: ["link"]
            )) == nil
        )
        check(
            "local path: a missing child has no symlink",
            (try? RemoteFilePath.rejectSymbolicLinks(
                folder: root,
                relativeComponents: ["missing.txt"]
            )) != nil
        )
    }

    private static func listingChecks(_ check: (String, Bool) -> Void) {
        let output = """
            sftp> cd "/Users/guest/dev"
            -rw-r--r--    ? bunny    staff          42 Dec  4 17:06 a file.txt
            drwxr-xr-x    ? bunny    staff          96 Dec  4 17:06 sub dir
            lrwxr-xr-x    ? bunny    staff          13 Dec  4 17:06 link
            -rw-r--r--    ? bunny    staff           7 Dec  4 17:06 ../../etc/passwd
            -rw-r--r--    ? bunny    staff           7 Dec  4 17:06 bad\u{7}name
            this line is not a long listing
            """
        let listing = RemoteFolderListingParser.parse(output, directory: "/Users/guest/dev")
        check("remote listing: three safe entries survive", listing.entries.count == 3)
        check(
            "remote listing: a file keeps its spaces and size",
            listing.entries.first?.name == "a file.txt"
                && listing.entries.first?.kind == .file
                && listing.entries.first?.byteSize == 42
        )
        check(
            "remote listing: a directory is recognized",
            listing.entries.contains {
                $0.name == "sub dir" && $0.kind == .directory
            }
        )
        check(
            "remote listing: a symlink is reported",
            listing.entries.contains { $0.name == "link" && $0.kind == .symlink }
        )
        check("remote listing: the directory filter works", listing.directories.count == 1)
        check(
            "remote listing: a slash in a server name is dropped",
            !listing.entries.contains { $0.name.contains("passwd") }
        )
        check(
            "remote listing: a control character is dropped",
            !listing.entries.contains { $0.name.contains("\u{7}") }
        )
        check(
            "remote listing: the entry bound is enforced",
            RemoteFolderListingParser.parse(
                output,
                directory: "/",
                maximumEntries: 1
            ).entries.count == 1
        )
        check(
            "remote listing: duplicate names are reported once",
            RemoteFolderListingParser.parse(
                "-rw-r--r-- ? u g 1 Dec 4 17:06 a\n-rw-r--r-- ? u g 1 Dec 4 17:06 a\n",
                directory: "/"
            ).entries.count == 1
        )
        let odd = RemoteFolderListingParser.parse(
            """
            drwxr-xr-x    ? ann domain users       96 Dec  4 17:06 .
            -rw-r--r--    ? ann domain users       42 Dec  4 17:06 10 Dec  notes.txt
            -rw-r--r--    ? ann domain users        1 Dec  4  2024  lead.txt
            -rw-r--r--    ? ann staff               1 Dec  4 17:06 u\u{2028}v
            """,
            directory: "/srv"
        )
        check(
            "remote listing: a group with a space and odd names are read as they are",
            odd.entries.map(\.name) == ["10 Dec  notes.txt", " lead.txt", "u\u{2028}v"]
                && odd.entries.map(\.byteSize) == [42, 1, 1]
        )
    }

    private static func uploadPlanChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let root = temporaryDirectory("upload")
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let one = root.appendingPathComponent("one.txt")
        let two = root.appendingPathComponent("two.txt")
        try? Data("one".utf8).write(to: one)
        try? Data("second".utf8).write(to: two)

        let folder = root.appendingPathComponent("folder", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: folder.appendingPathComponent("nested", isDirectory: true),
            withIntermediateDirectories: true
        )
        try? Data("folder".utf8).write(to: folder.appendingPathComponent("top.txt"))
        try? Data("nested".utf8).write(
            to: folder.appendingPathComponent("nested/inner.txt")
        )

        let planner = RemoteUploadPlanner()
        do {
            let plan = try planner.plan(
                localItems: [one, two],
                machine: machine,
                remoteDirectory: "/Users/guest/dev/"
            )
            check("upload plan: one item per file", plan.items.count == 2)
            check("upload plan: the directory is normalized", plan.remoteDirectory == "/Users/guest/dev")
            check(
                "upload plan: remote paths land in the directory",
                plan.items[0].remotePath == "/Users/guest/dev/one.txt"
            )
            check(
                "upload plan: every item has a staging name",
                plan.items.allSatisfy {
                    $0.remoteStagingPath?.contains(".davinci-part-") == true
                }
            )
            check(
                "upload plan: staging is not the final name",
                plan.items.allSatisfy { $0.remoteStagingPath != $0.remotePath }
            )
            check("upload plan: byte totals are reported", plan.totalBytes == 9)
            check("upload plan: the plan is not overwriting", !plan.overwrite)
        } catch {
            check("upload plan: two files did not fail", false)
        }

        do {
            let plan = try planner.plan(
                localItems: [folder],
                machine: machine,
                remoteDirectory: "/Users/guest/dev"
            )
            check("upload plan: a folder yields its files", plan.items.count == 2)
            check(
                "upload plan: the folder and nested directory are created",
                plan.directories == ["folder", "folder/nested"]
            )
            check(
                "upload plan: nested files keep their relative path",
                plan.items.contains { $0.relativePath == "folder/nested/inner.txt" }
            )
            check(
                "upload plan: nested staging stays in the nested directory",
                plan.items.first {
                    $0.relativePath == "folder/nested/inner.txt"
                }?.remoteStagingPath?.hasPrefix("/Users/guest/dev/folder/nested/") == true
            )
        } catch {
            check("upload plan: the folder did not fail", false)
        }

        func rejects(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                check(name, false)
            } catch {
                check(name, true)
            }
        }

        rejects("upload plan: an existing name needs a decision") {
            _ = try planner.plan(
                localItems: [one],
                machine: machine,
                remoteDirectory: "/Users/guest/dev",
                existingRemoteNames: ["ONE.TXT"]
            )
        }
        check(
            "upload plan: overwrite is allowed after a decision",
            (try? planner.plan(
                localItems: [one],
                machine: machine,
                remoteDirectory: "/Users/guest/dev",
                existingRemoteNames: ["one.txt"],
                overwrite: true
            )) != nil
        )
        rejects("upload plan: an empty selection is rejected") {
            _ = try planner.plan(
                localItems: [],
                machine: machine,
                remoteDirectory: "/Users/guest/dev"
            )
        }

        let linkFolder = root.appendingPathComponent("linked", isDirectory: true)
        try? FileManager.default.createDirectory(at: linkFolder, withIntermediateDirectories: true)
        let link = linkFolder.appendingPathComponent("escape", isDirectory: false)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: two)
        rejects("upload plan: a symlink inside a folder is refused") {
            _ = try planner.plan(
                localItems: [linkFolder],
                machine: machine,
                remoteDirectory: "/Users/guest/dev"
            )
        }

        let badName = root.appendingPathComponent("bad\nname.txt", isDirectory: false)
        try? Data("bad".utf8).write(to: badName)
        rejects("upload plan: a control character in a local name is refused") {
            _ = try planner.plan(
                localItems: [badName],
                machine: machine,
                remoteDirectory: "/Users/guest/dev"
            )
        }

        let accents = root.appendingPathComponent("é", isDirectory: true)
        try? FileManager.default.createDirectory(at: accents, withIntermediateDirectories: true)
        try? Data().write(to: accents.appendingPathComponent("ü"))
        let accented = try? planner.plan(
            localItems: [accents],
            machine: machine,
            remoteDirectory: "/srv"
        )
        check(
            "upload plan: an accented name is sent the way Linux spells it",
            accented?.items.first.map { Array($0.remotePath.utf8) } == Array("/srv/\u{e9}/\u{fc}".utf8)
        )
    }

    private static func downloadPlanChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let root = temporaryDirectory("download")
        defer { try? FileManager.default.removeItem(at: root) }
        let outside = temporaryDirectory("download-outside")
        defer { try? FileManager.default.removeItem(at: outside) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let planner = RemoteDownloadPlanner()

        let entries = [
            RemoteDownloadEntry(relativePath: "folder", isDirectory: true),
            RemoteDownloadEntry(relativePath: "folder/inner.txt", byteSize: 6, isDirectory: false),
            RemoteDownloadEntry(relativePath: "top.txt", byteSize: 4, isDirectory: false),
        ]
        do {
            let plan = try planner.plan(
                entries: entries,
                machine: machine,
                remoteDirectory: "/Users/guest/dev",
                into: root
            )
            check("download plan: one item per file", plan.items.count == 2)
            check(
                "download plan: the folder is created",
                plan.directories == ["folder"]
            )
            check(
                "download plan: the remote path keeps the folder",
                plan.items.first {
                    $0.relativePath == "folder/inner.txt"
                }?.remotePath == "/Users/guest/dev/folder/inner.txt"
            )
            check(
                "download plan: every item fetches into a staging file",
                plan.items.allSatisfy {
                    $0.localStagingURL != nil && $0.localStagingURL != $0.localURL
                }
            )
            check(
                "download plan: staging is inside the chosen folder",
                plan.items.allSatisfy {
                    $0.localStagingURL?.deletingLastPathComponent().path
                        == $0.localURL.deletingLastPathComponent().path
                }
            )
            check("download plan: byte totals are reported", plan.totalBytes == 10)
        } catch {
            check("download plan: the tree did not fail", false)
        }

        func rejects(_ name: String, _ entries: [RemoteDownloadEntry]) {
            do {
                _ = try planner.plan(
                    entries: entries,
                    machine: machine,
                    remoteDirectory: "/Users/guest/dev",
                    into: root
                )
                check(name, false)
            } catch {
                check(name, true)
            }
        }

        rejects("download plan: a parent path is refused", [
            RemoteDownloadEntry(relativePath: "../outside.txt", isDirectory: false)
        ])
        rejects("download plan: an absolute path is refused", [
            RemoteDownloadEntry(relativePath: "/etc/passwd", isDirectory: false)
        ])
        rejects("download plan: a backslash is refused", [
            RemoteDownloadEntry(relativePath: "a\\b.txt", isDirectory: false)
        ])
        rejects("download plan: a control character is refused", [
            RemoteDownloadEntry(relativePath: "a\nb.txt", isDirectory: false)
        ])
        rejects("download plan: an empty selection is refused", [])

        let existing = root.appendingPathComponent("top.txt", isDirectory: false)
        try? Data("old".utf8).write(to: existing)
        do {
            _ = try planner.plan(
                entries: entries,
                machine: machine,
                remoteDirectory: "/Users/guest/dev",
                into: root
            )
            check("download plan: an existing file needs a decision", false)
        } catch let error as RemoteFilePlanError {
            check(
                "download plan: an existing file needs a decision",
                error == .destinationExists(["top.txt"])
            )
        } catch {
            check("download plan: an existing file reports the expected error", false)
        }
        check(
            "download plan: overwrite is allowed after a decision",
            (try? planner.plan(
                entries: entries,
                machine: machine,
                remoteDirectory: "/Users/guest/dev",
                into: root,
                overwrite: true
            )) != nil
        )

        let link = root.appendingPathComponent("link", isDirectory: false)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        rejects("download plan: a symlink in the chosen folder is refused", [
            RemoteDownloadEntry(relativePath: "link", isDirectory: false)
        ])

        let outsideMarker = outside.appendingPathComponent("evil.txt")
        rejects("download plan: a symlink parent cannot be escaped", [
            RemoteDownloadEntry(relativePath: "link/evil.txt", isDirectory: false)
        ])
        check(
            "download plan: nothing was written outside the folder",
            !FileManager.default.fileExists(atPath: outsideMarker.path)
        )

        func clash(_ names: [String]) -> RemoteFilePlanError? {
            do {
                _ = try planner.plan(
                    entries: names.map { RemoteDownloadEntry(relativePath: $0, isDirectory: false) },
                    machine: machine,
                    remoteDirectory: "/srv",
                    into: root
                )
                return nil
            } catch {
                return error as? RemoteFilePlanError
            }
        }
        check(
            "download plan: names a Mac disk can't tell apart are refused",
            clash(["p/a.txt", "p/A.txt"]) == .sameName("p/a.txt")
                && clash(["p/A/x", "p/a"]) == .sameName("p/a")
                && clash(["p/A/x", "p/a/y"]) == .sameName("p/a")
        )
    }

    private static func uploadSessionChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let root = temporaryDirectory("upload-session")
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let one = root.appendingPathComponent("one.txt")
        let two = root.appendingPathComponent("two.txt")
        try? Data("one".utf8).write(to: one)
        try? Data("two".utf8).write(to: two)
        guard let plan = try? RemoteUploadPlanner().plan(
            localItems: [one, two],
            machine: machine,
            remoteDirectory: "/Users/guest/dev"
        ) else {
            check("upload session: the test plan was built", false)
            return
        }

        let launcher = FakeSFTPLauncher()
        let session = RemoteFileTransferSession(plan: plan, launcher: launcher)
        var result: Result<RemoteTransferPlan, RemoteTransferFailure>?
        var lastProgress: RemoteTransferProgress?
        session.onProgress = { lastProgress = $0 }
        session.start { result = $0 }

        check("upload session: the first file starts", launcher.commands.count == 1)
        check("upload session: the session is running", session.isRunning)
        check(
            "upload session: the first batch stages then renames",
            launcher.commands[0].batch.contains("@put")
                && launcher.commands[0].batch.contains("@rename")
                && launcher.commands[0].batch.contains(".davinci-part-")
        )
        check(
            "upload session: the batch never puts the final name directly",
            !launcher.commands[0].batch.contains("@put \"\(root.path)/one.txt\" \"\(plan.items[0].remotePath)\"")
        )
        check(
            "upload session: progress names the first file",
            session.progress.currentPath == "one.txt"
        )

        launcher.processes[0].finish(0)
        check("upload session: the second file follows", launcher.commands.count == 2)
        check("upload session: one file is complete", session.progress.completedFiles == 1)
        check(
            "upload session: byte progress advances",
            session.progress.completedBytes == plan.items[0].byteSize
        )
        check(
            "upload session: progress names the second file",
            lastProgress?.currentPath == "two.txt"
        )
        launcher.processes[1].finish(0)
        check("upload session: all files finish", result == .success(plan))
        check("upload session: the session is done", !session.isRunning)
        check(
            "upload session: progress reports completion",
            session.progress.completedFiles == 2
                && session.progress.fractionCompleted == 1
        )

        let failing = FakeSFTPLauncher()
        let failingSession = RemoteFileTransferSession(plan: plan, launcher: failing)
        var failingResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        failingSession.start { failingResult = $0 }
        failing.processes[0].finish(1)
        check(
            "upload session: a failed command stops the run",
            failingResult == .failure(.commandFailed(itemIndex: 0, status: 1))
        )
        check("upload session: no later file runs after failure", failing.commands.count == 2)
        check(
            "upload session: failure cleans the staging name",
            failing.commands.last?.batch.contains("-@rm") == true
                && failing.commands.last?.batch.contains(".davinci-part-") == true
        )

        let launchFailure = FakeSFTPLauncher()
        launchFailure.failNext = true
        let refusedSession = RemoteFileTransferSession(plan: plan, launcher: launchFailure)
        var refusedResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        refusedSession.start { refusedResult = $0 }
        check(
            "upload session: a launch failure is reported",
            refusedResult == .failure(.launchFailed(itemIndex: 0))
        )

        let cancelled = FakeSFTPLauncher()
        let cancelledSession = RemoteFileTransferSession(plan: plan, launcher: cancelled)
        var cancelledResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        cancelledSession.start { cancelledResult = $0 }
        cancelledSession.cancel()
        check("upload session: cancel stops the running client", cancelled.processes[0].terminated)
        cancelled.processes[0].finish(1)
        check(
            "upload session: cancel is reported",
            cancelledResult == .failure(.cancelled)
        )
        check(
            "upload session: cancel starts no later file",
            cancelled.commands.count == 2
        )
        check(
            "upload session: cancel cleans the staging name",
            cancelled.commands.last?.batch.contains("-@rm") == true
        )
    }

    private static func downloadSessionChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let root = temporaryDirectory("download-session")
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        guard let plan = try? RemoteDownloadPlanner().plan(
            entries: [
                RemoteDownloadEntry(
                    relativePath: "file.txt",
                    byteSize: 5,
                    isDirectory: false
                )
            ],
            machine: machine,
            remoteDirectory: "/Users/guest/dev",
            into: root
        ) else {
            check("download session: the test plan was built", false)
            return
        }
        let item = plan.items[0]

        let launcher = FakeSFTPLauncher()
        let session = RemoteFileTransferSession(plan: plan, launcher: launcher)
        var result: Result<RemoteTransferPlan, RemoteTransferFailure>?
        session.start { result = $0 }
        check(
            "download session: the client fetches into staging",
            launcher.commands.first?.batch.contains(item.localStagingURL!.path) == true
                && launcher.commands.first?.batch.contains(item.localURL.path) == false
        )
        try? Data("hello".utf8).write(to: item.localStagingURL!)
        launcher.processes[0].finish(0)
        check("download session: the transfer succeeds", result == .success(plan))
        check(
            "download session: the final file exists with the fetched bytes",
            (try? String(contentsOf: item.localURL, encoding: .utf8)) == "hello"
        )
        check(
            "download session: the staging file is gone",
            !FileManager.default.fileExists(atPath: item.localStagingURL!.path)
        )
        check(
            "download session: progress reports completion",
            session.progress.completedFiles == 1 && session.progress.fractionCompleted == 1
        )
        try? FileManager.default.removeItem(at: item.localURL)

        let failing = FakeSFTPLauncher()
        let failingSession = RemoteFileTransferSession(plan: plan, launcher: failing)
        var failingResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        failingSession.start { failingResult = $0 }
        try? Data("partial".utf8).write(to: item.localStagingURL!)
        failing.processes[0].finish(1)
        check(
            "download session: a failed command is reported",
            failingResult == .failure(.commandFailed(itemIndex: 0, status: 1))
        )
        check(
            "download session: a failed transfer leaves no final file",
            !FileManager.default.fileExists(atPath: item.localURL.path)
        )
        check(
            "download session: a failed transfer removes staging",
            !FileManager.default.fileExists(atPath: item.localStagingURL!.path)
        )
        try? FileManager.default.removeItem(at: item.localURL)

        let cancelled = FakeSFTPLauncher()
        let cancelledSession = RemoteFileTransferSession(plan: plan, launcher: cancelled)
        var cancelledResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        cancelledSession.start { cancelledResult = $0 }
        try? Data("partial".utf8).write(to: item.localStagingURL!)
        cancelledSession.cancel()
        check("download session: cancel stops the client", cancelled.processes[0].terminated)
        cancelled.processes[0].finish(1)
        check(
            "download session: cancel is reported",
            cancelledResult == .failure(.cancelled)
        )
        check(
            "download session: cancel leaves no final file",
            !FileManager.default.fileExists(atPath: item.localURL.path)
        )
        check(
            "download session: cancel removes staging",
            !FileManager.default.fileExists(atPath: item.localStagingURL!.path)
        )

        let overwriteRoot = temporaryDirectory("download-overwrite")
        defer { try? FileManager.default.removeItem(at: overwriteRoot) }
        try? FileManager.default.createDirectory(
            at: overwriteRoot,
            withIntermediateDirectories: true
        )
        let old = overwriteRoot.appendingPathComponent("file.txt")
        try? Data("old".utf8).write(to: old)
        guard let overwritePlan = try? RemoteDownloadPlanner().plan(
            entries: [
                RemoteDownloadEntry(
                    relativePath: "file.txt",
                    byteSize: 3,
                    isDirectory: false
                )
            ],
            machine: machine,
            remoteDirectory: "/Users/guest/dev",
            into: overwriteRoot,
            overwrite: true
        ) else {
            check("download session: the overwrite plan was built", false)
            return
        }
        let overwriteLauncher = FakeSFTPLauncher()
        let overwriteSession = RemoteFileTransferSession(
            plan: overwritePlan,
            launcher: overwriteLauncher
        )
        var overwriteResult: Result<RemoteTransferPlan, RemoteTransferFailure>?
        overwriteSession.start { overwriteResult = $0 }
        try? Data("new".utf8).write(to: overwritePlan.items[0].localStagingURL!)
        overwriteLauncher.processes[0].finish(0)
        check("download session: overwrite completes", overwriteResult == .success(overwritePlan))
        check(
            "download session: overwrite replaces the file",
            (try? String(contentsOf: old, encoding: .utf8)) == "new"
        )

        let huge = try? RemoteDownloadPlanner().plan(
            entries: ["x", "y"].map {
                RemoteDownloadEntry(relativePath: $0, byteSize: .max, isDirectory: false)
            },
            machine: machine,
            remoteDirectory: "/srv",
            into: root
        )
        let hugeLauncher = FakeSFTPLauncher()
        let hugeSession = huge.map { RemoteFileTransferSession(plan: $0, launcher: hugeLauncher) }
        hugeSession?.start { _ in }
        for (index, item) in (huge?.items ?? []).enumerated() {
            try? Data("x".utf8).write(to: item.localStagingURL!)
            hugeLauncher.processes[index].finish(0)
        }
        check(
            "download session: sizes a server makes up can't overflow the total",
            huge?.totalBytes == .max && hugeSession?.progress.completedFiles == 2
                && hugeSession?.progress.completedBytes == .max
        )
        sizeLimitChecks(check)
    }

    private static func sizeLimitChecks(_ check: (String, Bool) -> Void) {
        let root = temporaryDirectory("download-size")
        defer { try? FileManager.default.removeItem(at: root) }
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // The server lists one byte for each file, whatever it sends.
        guard let plan = try? RemoteDownloadPlanner().plan(
            entries: ["a", "b"].map {
                RemoteDownloadEntry(relativePath: $0, byteSize: 1, isDirectory: false)
            },
            machine: RemoteSSHHost("dev")!,
            remoteDirectory: "/srv",
            into: root,
            overwrite: true
        ) else {
            check("download size: the test plan was built", false)
            return
        }
        func send(_ index: Int, _ bytes: Int) {
            try? Data(count: bytes).write(to: plan.items[index].localStagingURL!)
        }
        func names() -> [String] {
            ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []).sorted()
        }
        let launcher = FakeSFTPLauncher()
        var result: Result<RemoteTransferPlan, RemoteTransferFailure>?
        let session = RemoteFileTransferSession(plan: plan, launcher: launcher, maximumBytes: 5)
        session.start { result = $0 }
        send(0, 6)
        check(
            "download size: a client past the limit is stopped while it runs",
            pumpUntil { launcher.processes[0].terminated }
        )
        launcher.processes[0].finish(15)
        check(
            "download size: that is its own failure, and nothing is left",
            result == .failure(.tooLarge(itemIndex: 0)) && names().isEmpty
        )

        let second = FakeSFTPLauncher()
        let total = RemoteFileTransferSession(plan: plan, launcher: second, maximumBytes: 5)
        total.start { result = $0 }
        send(0, 3)
        second.processes[0].finish(0)
        send(1, 3)
        second.processes[1].finish(0)
        check(
            "download size: the limit is for all files, and the ones that fit stay",
            result == .failure(.tooLarge(itemIndex: 1)) && names() == ["a"]
        )

        let third = FakeSFTPLauncher()
        let exact = RemoteFileTransferSession(plan: plan, launcher: third, maximumBytes: 5)
        exact.start { result = $0 }
        send(0, 3)
        third.processes[0].finish(0)
        send(1, 2)
        third.processes[1].finish(0)
        check("download size: exactly the limit is fine", result == .success(plan))
    }

    private static func folderListChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let output = Data(
            (
                "-rw-r--r-- ? u g 3 Dec 4 17:06 file.txt\n" +
                "drwxr-xr-x ? u g 96 Dec 4 17:06 dir\n"
            ).utf8
        )
        let launcher = FakeSFTPLauncher()
        let lister = RemoteFolderLister(launcher: launcher)
        var result: Result<RemoteFolderListing, RemoteFolderListFailure>?
        lister.list(machine: machine, directory: "/Users/guest/dev") { result = $0 }
        check("folder list: one client runs", launcher.commands.count == 1)
        check(
            "folder list: the client reads the requested directory",
            launcher.commands[0].batch.contains("/Users/guest/dev")
                && launcher.commands[0].capturesOutput
        )
        launcher.processes[0].output = output
        launcher.processes[0].finish(0)
        switch result {
        case let .success(listing):
            check("folder list: entries are parsed", listing.entries.count == 2)
            check("folder list: the folder filter works", listing.directories.count == 1)
        default:
            check("folder list: the listing succeeded", false)
        }

        let crowded = FakeSFTPLauncher()
        let crowdedLister = RemoteFolderLister(launcher: crowded)
        var crowdedResult: Result<RemoteFolderListing, RemoteFolderListFailure>?
        crowdedLister.list(machine: machine, directory: "/srv") { crowdedResult = $0 }
        crowded.processes[0].output = Data(
            (0...RemoteFolderListingParser.maximumEntries)
                .map { "-rw-r--r-- ? u g 1 Dec 4 17:06 f\($0)\n" }.joined().utf8
        )
        crowded.processes[0].finish(0)
        check(
            "folder list: a listing that doesn't fit is an error, not a shorter one",
            crowdedResult == .failure(.tooManyEntries)
        )

        let unsafe = FakeSFTPLauncher()
        let unsafeLister = RemoteFolderLister(launcher: unsafe)
        var unsafeResult: Result<RemoteFolderListing, RemoteFolderListFailure>?
        unsafeLister.list(machine: machine, directory: "dev") { unsafeResult = $0 }
        check(
            "folder list: a relative directory is refused",
            unsafeResult == .failure(.unsafeDirectory)
        )
        check("folder list: a refused directory starts nothing", unsafe.commands.isEmpty)

        let failing = FakeSFTPLauncher()
        let failingLister = RemoteFolderLister(launcher: failing)
        var failingResult: Result<RemoteFolderListing, RemoteFolderListFailure>?
        failingLister.list(machine: machine, directory: "/Users/guest/dev") { failingResult = $0 }
        failing.processes[0].finish(2)
        check(
            "folder list: a command failure is reported",
            failingResult == .failure(.commandFailed(2))
        )

        let launchFailure = FakeSFTPLauncher()
        launchFailure.failNext = true
        let refusedLister = RemoteFolderLister(launcher: launchFailure)
        var refusedResult: Result<RemoteFolderListing, RemoteFolderListFailure>?
        refusedLister.list(machine: machine, directory: "/Users/guest/dev") {
            refusedResult = $0
        }
        check(
            "folder list: a launch failure is reported",
            refusedResult == .failure(.launchFailed)
        )

        let cancelled = FakeSFTPLauncher()
        let cancelledLister = RemoteFolderLister(launcher: cancelled)
        var cancelledResult: Result<RemoteFolderListing, RemoteFolderListFailure>?
        cancelledLister.list(machine: machine, directory: "/Users/guest/dev") {
            cancelledResult = $0
        }
        cancelledLister.cancel()
        check("folder list: cancel stops the client", cancelled.processes[0].terminated)
        check(
            "folder list: cancel is reported",
            cancelledResult == .failure(.cancelled)
        )
    }

    private static func folderWalkChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("guest@mac.local")!
        let launcher = FakeSFTPLauncher()
        let walker = RemoteFolderWalker(
            lister: RemoteFolderLister(launcher: launcher)
        )
        var result: Result<[RemoteDownloadEntry], RemoteFolderListFailure>?
        walker.walk(machine: machine, directory: "/Users/guest/dev") { result = $0 }
        check("folder walk: the root listing starts", launcher.commands.count == 1)
        launcher.processes[0].output = Data(
            (
                "-rw-r--r-- ? u g 3 Dec 4 17:06 file.txt\n" +
                "drwxr-xr-x ? u g 96 Dec 4 17:06 sub\n" +
                "lrwxr-xr-x ? u g 8 Dec 4 17:06 link\n"
            ).utf8
        )
        launcher.processes[0].finish(0)
        check("folder walk: the child folder is listed next", launcher.commands.count == 2)
        launcher.processes[1].output = Data(
            "-rw-r--r-- ? u g 5 Dec 4 17:06 inner.txt\n".utf8
        )
        launcher.processes[1].finish(0)
        switch result {
        case let .success(entries):
            check("folder walk: files and folders are flattened", entries.count == 3)
            check(
                "folder walk: paths are relative to the listed folder",
                entries.map(\.relativePath) == ["file.txt", "sub", "sub/inner.txt"]
            )
            check(
                "folder walk: a symlink is not followed",
                !entries.contains { $0.relativePath == "link" }
            )
        default:
            check("folder walk: the walk succeeded", false)
        }

        let bounded = FakeSFTPLauncher()
        let boundedWalker = RemoteFolderWalker(
            lister: RemoteFolderLister(launcher: bounded),
            maximumEntries: 2
        )
        var boundedResult: Result<[RemoteDownloadEntry], RemoteFolderListFailure>?
        boundedWalker.walk(machine: machine, directory: "/Users/guest/dev") {
            boundedResult = $0
        }
        bounded.processes[0].output = Data(
            (
                "-rw-r--r-- ? u g 3 Dec 4 17:06 file.txt\n" +
                "drwxr-xr-x ? u g 96 Dec 4 17:06 sub\n"
            ).utf8
        )
        bounded.processes[0].finish(0)
        bounded.processes[1].output = Data(
            "-rw-r--r-- ? u g 5 Dec 4 17:06 inner.txt\n".utf8
        )
        bounded.processes[1].finish(0)
        check(
            "folder walk: the entry bound stops a hostile tree",
            boundedResult == .failure(.tooManyEntries)
        )

        let cancelled = FakeSFTPLauncher()
        let cancelledWalker = RemoteFolderWalker(
            lister: RemoteFolderLister(launcher: cancelled)
        )
        var cancelledResult: Result<[RemoteDownloadEntry], RemoteFolderListFailure>?
        cancelledWalker.walk(machine: machine, directory: "/Users/guest/dev") {
            cancelledResult = $0
        }
        cancelledWalker.cancel()
        check("folder walk: cancel stops the listing", cancelled.processes[0].terminated)
        check(
            "folder walk: cancel is reported",
            cancelledResult == .failure(.cancelled)
        )

        let unsafe = FakeSFTPLauncher()
        let unsafeWalker = RemoteFolderWalker(
            lister: RemoteFolderLister(launcher: unsafe)
        )
        var unsafeResult: Result<[RemoteDownloadEntry], RemoteFolderListFailure>?
        unsafeWalker.walk(machine: machine, directory: "relative") { unsafeResult = $0 }
        check(
            "folder walk: a relative folder is refused",
            unsafeResult == .failure(.unsafeDirectory)
        )
        check("folder walk: a refused folder starts nothing", unsafe.commands.isEmpty)
    }

    /// What `sftp` itself does with the batches, on the system's `sftp-server`
    /// and a local folder.
    private static func realClientChecks(_ check: (String, Bool) -> Void) {
        let machine = RemoteSSHHost("dev")!
        let root = temporaryDirectory("client")
        let (local, remote) = (root.appendingPathComponent("local"), root.appendingPathComponent("remote"))
        defer { try? FileManager.default.removeItem(at: root) }
        func write(_ name: String, _ text: String, in folder: URL) -> URL {
            let url = folder.appendingPathComponent(name)
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try? Data(text.utf8).write(to: url)
            return url
        }
        func read(_ name: String, in folder: URL) -> String? {
            try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8)
        }
        // No locale, as in an app started from the Finder.
        let sftp = ProcessRemoteSFTPLauncher(
            options: ["-D", "/usr/libexec/sftp-server"],
            environment: [:]
        )
        func succeeds(_ plan: RemoteTransferPlan?) -> Bool? {
            guard let plan else { return nil }
            let session = RemoteFileTransferSession(plan: plan, launcher: sftp)
            var result: Result<RemoteTransferPlan, RemoteTransferFailure>?
            session.start { result = $0 }
            guard pumpUntil(timeout: 10, { result != nil }) else { return nil }
            return result == .success(plan)
        }
        func upload(_ item: URL, to folder: URL, overwrite: Bool = false) -> Bool? {
            succeeds(try? RemoteUploadPlanner().plan(
                localItems: [item],
                machine: machine,
                remoteDirectory: folder.path,
                overwrite: overwrite
            ))
        }

        // The plan knows nothing of these names, as when they came after the listing.
        let file = write("a.txt", "new", in: local)
        _ = write("a.txt", "old", in: remote)
        check(
            "real client: an upload doesn't replace a file the listing missed",
            upload(file, to: remote) == false && read("a.txt", in: remote) == "old"
        )
        check(
            "real client: an upload with overwrite replaces it",
            upload(file, to: remote, overwrite: true) == true && read("a.txt", in: remote) == "new"
        )

        let empty = local.appendingPathComponent("empty")
        try? FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        let closed = remote.appendingPathComponent("closed")
        try? FileManager.default.createDirectory(
            at: closed,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o555]
        )
        check(
            "real client: a folder that can't be made is a failure, one that is there isn't",
            upload(empty, to: closed) == false && upload(empty, to: remote) == true
                && upload(empty, to: remote, overwrite: true) == true
        )

        _ = write(".env", "secret", in: remote)
        _ = upload(write("é/ü.txt", "accents", in: local).deletingLastPathComponent(), to: remote)
        var listing: RemoteFolderListing?
        let lister = RemoteFolderLister(launcher: sftp)
        lister.list(machine: machine, directory: remote.path) { listing = try? $0.get() }
        _ = pumpUntil(timeout: 10) { listing != nil }
        let names = listing?.entries.map(\.name) ?? []
        check(
            "real client: a listing has hidden and accented names, also without a locale",
            names.contains(".env") && names.contains("é") && !names.contains(".") && !names.contains("..")
        )

        let plan = try? RemoteDownloadPlanner().plan(
            entries: [RemoteDownloadEntry(relativePath: "a.txt", isDirectory: false)],
            machine: machine,
            remoteDirectory: remote.path,
            into: local,
            overwrite: true
        )
        try? FileManager.default.removeItem(at: file)
        _ = write("a.txt/mine", "keep", in: local)
        check(
            "real client: a download with overwrite never replaces a folder",
            succeeds(plan) == false && read("a.txt/mine", in: local) == "keep"
        )
    }

    private static func temporaryDirectory(_ name: String) -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("davinci-p17-9-\(name)-\(UUID().uuidString)", isDirectory: true)
    }
}

@MainActor
private final class FakeSFTPLauncher: RemoteSFTPLaunching {
    var commands: [RemoteSFTPCommand] = []
    var processes: [FakeSFTPProcess] = []
    var failNext = false

    func launch(_ command: RemoteSFTPCommand) throws -> any RemoteSFTPProcess {
        if failNext {
            failNext = false
            throw FakeSFTPError.failed
        }
        commands.append(command)
        let process = FakeSFTPProcess()
        processes.append(process)
        return process
    }
}

@MainActor
private final class FakeSFTPProcess: RemoteSFTPProcess {
    var isRunning = true
    var onExit: ((Int32) -> Void)?
    var output = Data()
    var terminated = false

    func terminate() {
        terminated = true
        isRunning = false
    }

    func finish(_ status: Int32) {
        isRunning = false
        onExit?(status)
    }
}

private enum FakeSFTPError: Error {
    case failed
}

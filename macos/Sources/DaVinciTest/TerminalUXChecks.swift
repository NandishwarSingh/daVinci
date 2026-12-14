import AppKit
@testable import DaVinciKit
import Foundation
import Input
import TerminalView

/// Integration checks for the pane's day-to-day terminal interactions: the
/// frame projection keeps stable rows, selection ranges paint across wraps and
/// wide cells, copy is byte-exact, find navigates its hits, and the Edit menu
/// routes the standard actions at the focused pane.
@MainActor
enum TerminalUXChecks {
    static func run(_ check: (String, Bool) -> Void) {
        frameContentChecks(check)
        selectionRangeChecks(check)
        retainedChecks(check)
        copyChecks(check)
        findHighlightChecks(check)
        menuChecks(check)
        locatorChecks(check)
        socketProbeChecks(check)
        if ProcessInfo.processInfo.environment["DAVINCI_LIVE_TEST"] == "1" {
            liveInteractionChecks(check)
        }
    }

    private static func row(_ text: String) -> TerminalRow {
        TerminalRow(text: text)
    }

    private static func wideRow() -> TerminalRow {
        TerminalRow(cells: [
            (text: "a", width: 1),
            (text: "世", width: 2),
            (text: "", width: 0),
            (text: "b", width: 1),
        ])
    }

    private static func point(_ id: UInt64, _ column: Int) -> SelectionPoint {
        SelectionPoint(line: LineID(id), column: column)
    }

    private static func frameContentChecks(_ check: (String, Bool) -> Void) {
        let frame = TerminalFrame(
            columns: 8,
            rows: 2,
            screenRows: [row("hello"), row("world")],
            rowIDs: [101, 102]
        )
        let content = TerminalFrameContent(frame: frame)
        check("terminal ux: frame projects both rows", content.lines.count == 2)
        check(
            "terminal ux: engine row identities are kept",
            content.lines.map(\.id) == [LineID(101), LineID(102)]
        )
        check(
            "terminal ux: a viewport cell resolves to its line",
            content.point(at: TerminalMouseCell(column: 2, row: 1)) == point(102, 2)
        )
        check(
            "terminal ux: a column past the line clamps",
            content.point(at: TerminalMouseCell(column: 99, row: 0)) == point(101, 5)
        )
        check(
            "terminal ux: a padded row has no line",
            content.point(at: TerminalMouseCell(column: 0, row: 9)) == nil
        )

        var scrolled = frame
        scrolled.history = [row("old")]
        scrolled.scrollbackOffset = 1
        let scrolledContent = TerminalFrameContent(frame: scrolled)
        check(
            "terminal ux: source rows honor scrollback offset",
            scrolledContent.point(at: TerminalMouseCell(column: 1, row: 0))
                == point(0x8000_0000_0000_0001, 1)
        )
    }

    private static func selectionRangeChecks(_ check: (String, Bool) -> Void) {
        let wrapped = [
            TerminalLine(id: LineID(1), text: "abc", isWrapped: true),
            TerminalLine(id: LineID(2), text: "def"),
        ]
        var model = SelectionModel()
        model.begin(at: point(1, 1))
        model.drag(to: point(2, 2), in: wrapped)
        model.endDrag()
        check(
            "terminal ux: a selection spans a soft wrap as two runs",
            model.ranges(in: wrapped)
                == [
                    SelectionRange(line: LineID(1), startColumn: 1, endColumn: 3),
                    SelectionRange(line: LineID(2), startColumn: 0, endColumn: 2),
                ]
        )
        check("terminal ux: wrapped selection text joins", model.text(in: wrapped) == "bcde")

        let wide = TerminalLine(
            id: LineID(7),
            cells: [
                DaVinciKit.TerminalCell(text: "a", width: 1),
                DaVinciKit.TerminalCell(text: "世", width: 2),
                .continuation,
                DaVinciKit.TerminalCell(text: "b", width: 1),
            ]
        )
        var wideModel = SelectionModel()
        wideModel.begin(at: point(7, 2))
        wideModel.drag(to: point(7, 3), in: [wide])
        wideModel.endDrag()
        check(
            "terminal ux: a range snaps out of a wide glyph",
            wideModel.ranges(in: [wide])
                == [SelectionRange(line: LineID(7), startColumn: 1, endColumn: 3)]
        )
        check("terminal ux: the wide glyph copies whole", wideModel.text(in: [wide]) == "世")

        var empty = SelectionModel()
        empty.begin(at: point(1, 0))
        empty.endDrag()
        check("terminal ux: a caret has no painted runs", empty.ranges(in: wrapped).isEmpty)
    }

    private static func retainedChecks(_ check: (String, Bool) -> Void) {
        func line(_ id: UInt64, _ text: String) -> TerminalLine {
            TerminalLine(id: LineID(id), text: text)
        }
        var retained = TerminalRetainedContent(maxLines: 8)
        _ = retained.merge([line(1, "old line"), line(2, "live output")])
        var selection = SelectionModel()
        selection.begin(at: point(1, 0))
        selection.extend(to: point(1, 8))
        selection.endDrag()
        check("terminal ux: retained selection text", retained.text(for: selection) == "old line")

        _ = retained.merge([
            line(1, "old line"),
            line(2, "live output"),
            line(3, "new output"),
        ])
        check(
            "terminal ux: selection keeps its text while output arrives",
            retained.text(for: selection) == "old line"
        )

        _ = retained.merge([line(0, "older"), line(1, "old line"), line(2, "live output")])
        check(
            "terminal ux: scrolling back prepends older rows",
            retained.lines.first?.id == LineID(0) && retained.text(for: selection) == "old line"
        )

        _ = retained.merge([line(3, "new text")])
        check("terminal ux: an existing row refreshes its text", retained.lines.count == 4)

        var bounded = TerminalRetainedContent(maxLines: 2)
        _ = bounded.merge([line(1, "a"), line(2, "b"), line(3, "c")])
        check(
            "terminal ux: retained rows stay bounded",
            bounded.lines.map(\.id) == [LineID(2), LineID(3)]
        )
    }

    private static func copyChecks(_ check: (String, Bool) -> Void) {
        let frame = TerminalFrame(
            columns: 11,
            rows: 1,
            screenRows: [row("hello world")],
            rowIDs: [201]
        )
        let content = TerminalFrameContent(frame: frame)
        var model = SelectionModel()
        guard let start = content.point(at: TerminalMouseCell(column: 0, row: 0)) else {
            check("terminal ux: rendered line resolves", false)
            return
        }
        model.begin(at: start, clickCount: 3, in: content.lines)
        let original = Clipboard.string()
        defer {
            if let original { Clipboard.setString(original) }
        }
        let copied = Clipboard.copy(model, from: content.lines)
        check("terminal ux: selecting a rendered line copies it", copied == "hello world")
        check("terminal ux: the pasteboard holds plain text", Clipboard.string() == "hello world")
        check(
            "terminal ux: selection highlights cover the line",
            content.selectionHighlights(for: model)
                == [TerminalSelectionHighlight(row: 0, column: 0, length: 11)]
        )
    }

    private static func findHighlightChecks(_ check: (String, Bool) -> Void) {
        let frame = TerminalFrame(
            columns: 12,
            rows: 2,
            screenRows: [row("alpha"), row("beta alpha")],
            rowIDs: [301, 302]
        )
        let content = TerminalFrameContent(frame: frame)
        var session = FindSession()
        session.setContent(content.findLines(), version: 1)
        session.update(query: "alpha")
        var searching = session.searchStep(budgetSeconds: 60, now: { 0 })
        var guardCount = 0
        while searching, guardCount < 100 {
            searching = session.searchStep(budgetSeconds: 60, now: { 0 })
            guardCount += 1
        }
        check("terminal ux: find finds both hits", session.matchCount == 2)
        let highlights = content.findHighlights(for: session)
        check(
            "terminal ux: find highlights map to source rows",
            highlights == [
                TerminalFindHighlight(row: 0, column: 0, length: 5, isCurrent: true),
                TerminalFindHighlight(row: 1, column: 5, length: 5, isCurrent: false),
            ]
        )
        let match = session.next()
        check("terminal ux: find next advances", match?.lineID == LineID(302))
        let moved = content.findHighlights(for: session)
        check(
            "terminal ux: the moved hit is current",
            moved.first?.isCurrent == false && moved.last?.isCurrent == true
        )
    }

    /// A custom profile must use its own socket even before the daemon exists.
    private static func locatorChecks(_ check: (String, Bool) -> Void) {
        let custom = "/tmp/daVinci-profile/run/davincid.sock"
        check(
            "terminal ux: a custom socket wins before it exists",
            TerminalDaemonLocator.selectedSocketPath(
                environment: ["DAVINCI_SOCKET": custom]
            ) == custom
        )
        check(
            "terminal ux: a custom profile has one candidate",
            TerminalDaemonLocator.candidates(environment: ["DAVINCI_SOCKET": custom]) == [custom]
        )
        check(
            "terminal ux: no custom path uses the account default",
            TerminalDaemonLocator.selectedSocketPath(environment: [:])
                == TerminalDaemonLocator.defaultSocketPath
        )
    }

    /// A socket file left by a daemon that exited must not count as a running
    /// daemon (#389). Only a connection that a listener accepts does.
    private static func socketProbeChecks(_ check: (String, Bool) -> Void) {
        typealias Locator = TerminalDaemonLocator
        check("locator: a missing socket starts a daemon", Locator.shouldStartDaemon(after: .missing))
        check("locator: a stale socket starts a daemon", Locator.shouldStartDaemon(after: .stale))
        check("locator: a listening daemon is used as is", !Locator.shouldStartDaemon(after: .listening))
        check(
            "locator: an unreachable socket is left to the client's connect",
            !Locator.shouldStartDaemon(after: .unreachable)
        )

        let path = NSTemporaryDirectory() + "davinci-probe-\(getpid()).sock"
        unlink(path)
        defer { unlink(path) }
        check("locator: no file probes as missing", Locator.probe(path) == .missing)

        guard let listener = bindSocket(at: path) else {
            check("locator: the probe socket binds", false)
            return
        }
        check("locator: a bound socket nobody listens on probes as stale", Locator.probe(path) == .stale)
        check("locator: the probe socket listens", listen(listener, 1) == 0)
        check("locator: a listening socket probes as listening", Locator.probe(path) == .listening)
        close(listener)
        check(
            "locator: the file a closed listener leaves probes as stale",
            FileManager.default.fileExists(atPath: path) && Locator.probe(path) == .stale
        )

        unlink(path)
        FileManager.default.createFile(atPath: path, contents: Data())
        check("locator: a regular file probes as unreachable", Locator.probe(path) == .unreachable)
        check("locator: an empty path probes as unreachable", Locator.probe("") == .unreachable)
        check(
            "locator: a path too long for a socket probes as unreachable",
            Locator.probe("/" + String(repeating: "a", count: 104)) == .unreachable
        )
    }

    private static func bindSocket(at path: String) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            close(fd)
            return nil
        }
        return fd
    }

    /// Opt-in probe: drive a real pane against the account daemon, select a
    /// rendered line, copy it, search the retained rows and scroll the mirror.
    private static func liveInteractionChecks(_ check: (String, Bool) -> Void) {
        do {
            let socket = TerminalDaemonLocator.selectedSocketPath()
            try TerminalDaemonLocator.ensureDaemon(at: socket)
            let client = try DavinciClient(onWake: {})
            try client.connect(socketPath: socket)
            let created = try client.request(method: "window.create")
            guard let paneID = created["pane_id"] as? String else {
                check("terminal ux: live daemon creates a pane", false)
                return
            }
            let window = AppWindow.make(version: "test")
            let container = NSView(frame: window.contentLayoutRect)
            let pane = TerminalPaneView(client: client)
            container.addSubview(pane)
            pane.frame = container.bounds
            pane.autoresizingMask = [.width, .height]
            window.contentView = container
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()

            let stream = try client.attach(paneID: paneID, size: pane.measuredViewSize())
            pane.begin(streamID: stream)
            let readyDeadline = Date().addingTimeInterval(3)
            while client.connectionState != 1, Date() < readyDeadline {
                RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            }
            check("terminal ux: live daemon reaches ready", client.connectionState == 1)

            func waitFor(
                _ predicate: () -> Bool,
                timeout: TimeInterval = 5
            ) -> Bool {
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    _ = pane.acquireFrame()
                    if predicate() { return true }
                    RunLoop.main.run(until: Date().addingTimeInterval(0.05))
                }
                _ = pane.acquireFrame()
                return predicate()
            }

            check(
                "terminal ux: live pane draws a prompt",
                waitFor {
                    pane.content.lines.contains {
                        !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
                    }
                }
            )

            func sendCommand(_ command: String, marker: String) -> Bool {
                for _ in 0..<3 {
                    try? client.sendText(streamID: stream, text: command)
                    if waitFor({ pane.content.lines.contains { $0.text.contains(marker) } }) {
                        return true
                    }
                    try? client.sendText(streamID: stream, text: "\r")
                    if waitFor({ pane.content.lines.contains { $0.text.contains(marker) } }) {
                        return true
                    }
                }
                return false
            }

            let markerFound = sendCommand(
                "printf 'LIVE_SELECT_OK\\n'\r",
                marker: "LIVE_SELECT_OK"
            )
            check("terminal ux: live output renders", markerFound)

            if markerFound,
               let index = pane.content.lines.firstIndex(where: {
                   $0.text.contains("LIVE_SELECT_OK")
               }) {
                let row = index - pane.content.firstSourceRow
                check("terminal ux: live marker is in the viewport", row >= 0)
                if row >= 0 {
                    let endColumn = pane.content.lines[index].cells.count
                    pane.beginSelection(
                        at: TerminalMouseCell(column: 0, row: row),
                        clickCount: 3
                    )
                    pane.endSelection(
                        at: TerminalMouseCell(column: endColumn, row: row)
                    )
                    let original = Clipboard.string()
                    pane.copy(nil)
                    let copied = Clipboard.string()
                    if let original { Clipboard.setString(original) }
                    check(
                        "terminal ux: live rendered line copies",
                        copied?.contains("LIVE_SELECT_OK") == true
                    )
                }
            }

            var session = FindSession()
            session.setContent(
                pane.findContentLines(),
                version: pane.findContentVersion
            )
            session.update(query: "LIVE_SELECT_OK")
            var searching = session.searchStep(budgetSeconds: 60, now: { 0 })
            var guardCount = 0
            while searching, guardCount < 100 {
                searching = session.searchStep(budgetSeconds: 60, now: { 0 })
                guardCount += 1
            }
            check("terminal ux: live find finds the marker", session.matchCount >= 1)

            let originalPaste = Clipboard.string()
            Clipboard.setString("echo LIVE_PASTE_OK")
            pane.paste(nil)
            var pasted = false
            for _ in 0..<3 where !pasted {
                try? client.sendText(streamID: stream, text: "\r")
                pasted = waitFor {
                    pane.content.lines.contains {
                        $0.text.trimmingCharacters(in: .whitespaces) == "LIVE_PASTE_OK"
                    }
                }
            }
            check("terminal ux: live paste executes the pasted command", pasted)
            if let originalPaste { Clipboard.setString(originalPaste) }

            _ = sendCommand(
                "for i in $(seq 1 80); do echo LIVE_SCROLL_$i; done\r",
                marker: "LIVE_SCROLL_80"
            )
            let before = pane.content.lines.first?.text
            pane.scrollTerminal(byLines: 10)
            let moved = waitFor {
                pane.content.lines.first?.text != before
            }
            check("terminal ux: live scroll changes the viewport", moved)
            check(
                "terminal ux: live scroll moves the scroll offset",
                pane.scrollbackDistance > 0
            )
            pane.scrollTerminal(byLines: -10_000)
            _ = waitFor {
                pane.scrollbackDistance == 0
            }
            check(
                "terminal ux: live scroll returns to the bottom",
                pane.scrollbackDistance == 0
            )

            // The wheel goes through the view exactly as a trackpad gesture
            // does; the pane's scroll model must move without a scrollbar.
            let wheelBefore = pane.content.lines.first?.text
            if let wheel = scrollWheelEvent(lines: 12) {
                pane.surface.scrollWheel(with: wheel)
            } else {
                check("terminal ux: a synthetic wheel event exists", false)
            }
            let wheelMoved = waitFor {
                pane.content.lines.first?.text != wheelBefore
            }
            check("terminal ux: a wheel event scrolls the viewport", wheelMoved)
            pane.scrollTerminal(byLines: -10_000)
            _ = waitFor { pane.scrollbackDistance == 0 }
            check(
                "terminal ux: the wheel returns to the live bottom",
                pane.scrollbackDistance == 0
            )

            try client.detach(streamID: stream)
            if let revision = created["revision"] as? NSNumber {
                _ = try? client.request(
                    method: "pane.close",
                    params: [
                        "pane_id": paneID,
                        "expected_revision": revision.uint64Value,
                    ]
                )
            }
            window.orderOut(nil as Any?)
        } catch {
            check("terminal ux: live interaction probe (\(error))", false)
        }
    }

    /// One line-unit wheel step, the shape AppKit delivers for a wheel notch.
    private static func scrollWheelEvent(lines: Int32) -> NSEvent? {
        guard let cg = CGEvent(
            scrollWheelEvent2Source: nil,
            units: .line,
            wheelCount: 1,
            wheel1: lines,
            wheel2: 0,
            wheel3: 0
        ) else { return nil }
        return NSEvent(cgEvent: cg)
    }

    private static func menuChecks(_ check: (String, Bool) -> Void) {
        let menu = MainMenuBuilder.make(appName: "daVinci")
        let edit = menu.items.first { $0.submenu?.title == "Edit" }?.submenu
        check(
            "terminal ux: Edit menu copies",
            edit?.items.first { $0.keyEquivalent == "c" }?.action
                == #selector(NSText.copy(_:))
        )
        check(
            "terminal ux: Edit menu pastes",
            edit?.items.first { $0.keyEquivalent == "v" }?.action
                == #selector(NSText.paste(_:))
        )
        check(
            "terminal ux: Edit menu selects all",
            edit?.items.first { $0.keyEquivalent == "a" }?.action
                == #selector(NSText.selectAll(_:))
        )
    }
}

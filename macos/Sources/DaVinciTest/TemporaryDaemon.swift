import Darwin
import Foundation

/// A deliberately small protocol peer for the app test runner. It speaks the
/// real 24-byte frame and JSON handshake so the test exercises the C client
/// over a Unix socket without depending on the account daemon.
///
/// The window/tab state is the minimum needed for tab control tests: create,
/// list, close and move. Pane attach returns a stream but does not synthesize
/// terminal frames; the tests compare view identity, not rendered text.
final class TemporaryDaemon: @unchecked Sendable {
    struct TabState {
        let id: String
        var paneIDs: [String]
        var title: String

        var paneID: String { paneIDs.first ?? "" }
    }

    struct WindowState {
        let id: String
        var title: String
        var tabs: [TabState]
    }

    let path: String
    let recorder = InputRecorder()
    private let listenFD: Int32
    private var running = true
    private var thread: Thread?
    private let lock = NSLock()
    private var windows: [WindowState] = []
    private var revision: UInt64 = 0
    private var nextIdentifier: UInt64 = 0x0101_0101_0101_0101
    private var nextStream: UInt64 = 0
    private var attachedPanes: Set<String> = []
    private var attachSizesByPane: [String: [(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)]] = [:]
    private var focusCalls = 0
    private var paneInfoReply: String?

    init() throws {
        let name = "davinci-app-test-\(getpid())-\(UInt32.random(in: 1...UInt32.max)).sock"
        path = NSTemporaryDirectory() + name
        listenFD = socket(AF_UNIX, SOCK_STREAM, 0)
        guard listenFD >= 0 else { throw ServerError.socket }
        unlink(path)

        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let written = path.withCString { source in
            withUnsafeMutablePointer(to: &address.sun_path) { destination in
                let raw = UnsafeMutableRawPointer(destination).assumingMemoryBound(to: CChar.self)
                return strlcpy(raw, source, 104)
            }
        }
        guard written > 0 else { throw ServerError.bind }
        let length = socklen_t(MemoryLayout<sa_family_t>.size + written + 1)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listenFD, $0, length)
            }
        }
        guard bound == 0, listen(listenFD, 8) == 0 else { throw ServerError.bind }

        let thread = Thread { [weak self] in self?.run() }
        self.thread = thread
        thread.start()
    }

    func stop() {
        running = false
        close(listenFD)
        unlink(path)
    }

    /// The `pane.info` result for every pane. Without one the daemon answers
    /// `unsupported`.
    func setPaneInfo(_ reply: String) {
        lock.lock()
        defer { lock.unlock() }
        paneInfoReply = reply
    }

    var windowCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return windows.count
    }

    func tabCount(inWindow index: Int = 0) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard windows.indices.contains(index) else { return 0 }
        return windows[index].tabs.count
    }

    func tabIDs(inWindow index: Int = 0) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard windows.indices.contains(index) else { return [] }
        return windows[index].tabs.map(\.id)
    }

    func paneIDs(inWindow index: Int = 0) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        guard windows.indices.contains(index) else { return [] }
        return windows[index].tabs.map(\.paneID)
    }

    func isAttached(_ paneID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return attachedPanes.contains(paneID)
    }

    /// Every terminal pane across every tab.
    var panes: [String] {
        lock.lock()
        defer { lock.unlock() }
        return windows.flatMap { $0.tabs.flatMap(\.paneIDs) }
    }

    func attachCount(for paneID: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return attachSizesByPane[paneID]?.count ?? 0
    }

    func lastAttach(for paneID: String)
        -> (cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)?
    {
        lock.lock()
        defer { lock.unlock() }
        return attachSizesByPane[paneID]?.last
    }

    func attachSizes(for paneID: String)
        -> [(cols: Int, rows: Int, cellWidth: Int, cellHeight: Int)]
    {
        lock.lock()
        defer { lock.unlock() }
        return attachSizesByPane[paneID] ?? []
    }

    var focusCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return focusCalls
    }

    private func run() {
        while running {
            let client = accept(listenFD, nil, nil)
            if client < 0 { break }
            let thread = Thread { [weak self] in self?.serve(client) }
            thread.start()
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        guard let hello = readFrame(client), hello.type == 1 else { return }
        guard writeFrame(client, type: 2, payload: Data(Self.welcome.utf8)) else { return }

        var attachedPaneID: String?
        while let frame = readFrame(client) {
            switch frame.type {
            case 3:
                guard let request = try? JSONSerialization.jsonObject(with: frame.payload) as? [String: Any],
                      let id = request["request_id"] as? UInt64,
                      let method = request["method"] as? String
                else { return }
                let params = request["params"] as? [String: Any] ?? [:]
                let outcome = handle(method: method, params: params)
                if method == "pane.attach" {
                    attachedPaneID = params["pane_id"] as? String
                }
                if let error = outcome.error {
                    let payload = "{\"request_id\":\(id),\"error\":{\"code\":\"\(error)\",\"message\":\"not in the test peer\"}}"
                    _ = writeFrame(client, type: 4, payload: Data(payload.utf8))
                } else {
                    let payload = "{\"request_id\":\(id),\"result\":\(outcome.result ?? "{}")}"
                    _ = writeFrame(client, type: 4, payload: Data(payload.utf8))
                }
            case 32, 33, 35, 36:
                recorder.record(
                    type: frame.type,
                    stream: frame.stream,
                    paneID: attachedPaneID,
                    payload: frame.payload
                )
            default:
                break
            }
        }
    }

    private func handle(method: String, params: [String: Any]) -> (result: String?, error: String?) {
        switch method {
        case "window.list":
            return (listWindows(), nil)
        case "window.create":
            return createWindow(params)
        case "window.close":
            return closeWindow(params)
        case "tab.create", "pane.create":
            return createTab(params)
        case "tab.close":
            return closeTab(params)
        case "pane.close":
            return closePane(params)
        case "tab.move":
            return moveTab(params)
        case "pane.split":
            return splitPane(params)
        case "pane.focus":
            return focusPane(params)
        case "pane.resize":
            return ("{}", nil)
        case "pane.attach":
            lock.lock()
            nextStream += 1
            let stream = nextStream
            if let paneID = params["pane_id"] as? String {
                attachedPanes.insert(paneID)
                recordAttachSize(paneID, params["view_size"] as? [String: Any])
            }
            lock.unlock()
            return ("{\"stream_id\":\(stream),\"epoch\":\(stream)}", nil)
        case "pane.detach":
            return ("{}", nil)
        case "pane.info":
            lock.lock()
            defer { lock.unlock() }
            return (paneInfoReply, paneInfoReply == nil ? "unsupported" : nil)
        default:
            return (nil, "unsupported")
        }
    }

    private func createWindow(_ params: [String: Any]) -> (String?, String?) {
        lock.lock()
        defer { lock.unlock() }
        revision += 1
        let windowID = makeIdentifier()
        let tabID = makeIdentifier()
        let paneID = makeIdentifier()
        let title = params["title"] as? String ?? ""
        let tabTitle = params["tab_title"] as? String ?? "Terminal"
        windows.append(WindowState(
            id: windowID,
            title: title,
            tabs: [TabState(id: tabID, paneIDs: [paneID], title: tabTitle)]
        ))
        return (
            "{\"window_id\":\"\(windowID)\",\"tab_id\":\"\(tabID)\",\"pane_id\":\"\(paneID)\",\"revision\":\(revision)}",
            nil
        )
    }

    private func closeWindow(_ params: [String: Any]) -> (String?, String?) {
        guard let windowID = params["window_id"] as? String else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            return (nil, "not_found")
        }
        windows.remove(at: index)
        revision += 1
        return ("{\"revision\":\(revision)}", nil)
    }

    private func createTab(_ params: [String: Any]) -> (String?, String?) {
        guard let windowID = params["window_id"] as? String else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard let index = windows.firstIndex(where: { $0.id == windowID }) else {
            return (nil, "not_found")
        }
        revision += 1
        let tabID = makeIdentifier()
        let paneID = makeIdentifier()
        let title = params["title"] as? String ?? "Terminal"
        let insertion = insertionIndex(params["index"], count: windows[index].tabs.count)
        windows[index].tabs.insert(
            TabState(id: tabID, paneIDs: [paneID], title: title),
            at: insertion
        )
        return (
            "{\"tab_id\":\"\(tabID)\",\"pane_id\":\"\(paneID)\",\"revision\":\(revision)}",
            nil
        )
    }

    private func closeTab(_ params: [String: Any]) -> (String?, String?) {
        guard let tabID = params["tab_id"] as? String else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard revisionMatches(params) else { return (nil, "revision_conflict") }
        for windowIndex in windows.indices {
            if let tabIndex = windows[windowIndex].tabs.firstIndex(where: { $0.id == tabID }) {
                windows[windowIndex].tabs.remove(at: tabIndex)
                if windows[windowIndex].tabs.isEmpty {
                    windows.remove(at: windowIndex)
                }
                revision += 1
                return ("{\"revision\":\(revision)}", nil)
            }
        }
        return (nil, "not_found")
    }

    private func moveTab(_ params: [String: Any]) -> (String?, String?) {
        guard let tabID = params["tab_id"] as? String,
              let windowID = params["window_id"] as? String,
              let requested = params["index"]
        else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard revisionMatches(params) else { return (nil, "revision_conflict") }
        guard let sourceIndex = windows.firstIndex(where: { window in
            window.tabs.contains { $0.id == tabID }
        }), let tabIndex = windows[sourceIndex].tabs.firstIndex(where: { $0.id == tabID })
        else { return (nil, "not_found") }
        guard let destinationIndex = windows.firstIndex(where: { $0.id == windowID }) else {
            return (nil, "not_found")
        }
        let tab = windows[sourceIndex].tabs.remove(at: tabIndex)
        if sourceIndex == destinationIndex {
            let insertion = insertionIndex(requested, count: windows[destinationIndex].tabs.count)
            windows[destinationIndex].tabs.insert(tab, at: insertion)
        } else {
            if windows[sourceIndex].tabs.isEmpty {
                windows.remove(at: sourceIndex)
            }
            guard let destination = windows.firstIndex(where: { $0.id == windowID }) else {
                return (nil, "not_found")
            }
            let insertion = insertionIndex(requested, count: windows[destination].tabs.count)
            windows[destination].tabs.insert(tab, at: insertion)
        }
        revision += 1
        return ("{\"revision\":\(revision)}", nil)
    }

    private func listWindows() -> String {
        lock.lock()
        defer { lock.unlock() }
        let windowObjects: [[String: Any]] = windows.map { window in
            let tabs: [[String: Any]] = window.tabs.map { tab in
                [
                    "tab_id": tab.id,
                    "panes": tab.paneIDs.map { ["pane_id": $0, "kind": "terminal"] },
                ]
            }
            return [
                "window_id": window.id,
                "title": window.title,
                "tabs": tabs,
            ]
        }
        let object: [String: Any] = [
            "revision": NSNumber(value: revision),
            "windows": windowObjects,
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else {
            return "{\"revision\":0,\"windows\":[]}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    private func splitPane(_ params: [String: Any]) -> (String?, String?) {
        guard let paneID = params["pane_id"] as? String,
              let direction = params["direction"] as? String
        else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        for windowIndex in windows.indices {
            for tabIndex in windows[windowIndex].tabs.indices {
                guard let position = windows[windowIndex].tabs[tabIndex].paneIDs
                    .firstIndex(of: paneID)
                else { continue }
                revision += 1
                let newPane = makeIdentifier()
                let first = direction == "left" || direction == "up"
                let insertion = first ? position : position + 1
                windows[windowIndex].tabs[tabIndex].paneIDs.insert(newPane, at: insertion)
                return (
                    "{\"pane_id\":\"\(newPane)\",\"revision\":\(revision)}",
                    nil
                )
            }
        }
        return (nil, "not_found")
    }

    private func focusPane(_ params: [String: Any]) -> (String?, String?) {
        guard let paneID = params["pane_id"] as? String else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard windows.contains(where: { window in
            window.tabs.contains { $0.paneIDs.contains(paneID) }
        }) else { return (nil, "not_found") }
        focusCalls += 1
        revision += 1
        return ("{\"revision\":\(revision)}", nil)
    }

    private func closePane(_ params: [String: Any]) -> (String?, String?) {
        guard let paneID = params["pane_id"] as? String else { return (nil, "invalid_params") }
        lock.lock()
        defer { lock.unlock() }
        guard revisionMatches(params) else { return (nil, "revision_conflict") }
        for windowIndex in windows.indices {
            for tabIndex in windows[windowIndex].tabs.indices {
                guard let position = windows[windowIndex].tabs[tabIndex].paneIDs
                    .firstIndex(of: paneID)
                else { continue }
                windows[windowIndex].tabs[tabIndex].paneIDs.remove(at: position)
                if windows[windowIndex].tabs[tabIndex].paneIDs.isEmpty {
                    windows[windowIndex].tabs.remove(at: tabIndex)
                }
                if windows[windowIndex].tabs.isEmpty {
                    windows.remove(at: windowIndex)
                }
                revision += 1
                return ("{\"revision\":\(revision)}", nil)
            }
        }
        return (nil, "not_found")
    }

    private func recordAttachSize(_ paneID: String, _ viewSize: [String: Any]?) {
        let size = (
            cols: (viewSize?["cols"] as? NSNumber)?.intValue ?? 0,
            rows: (viewSize?["rows"] as? NSNumber)?.intValue ?? 0,
            cellWidth: (viewSize?["cell_w"] as? NSNumber)?.intValue ?? 0,
            cellHeight: (viewSize?["cell_h"] as? NSNumber)?.intValue ?? 0
        )
        attachSizesByPane[paneID, default: []].append(size)
    }

    private func revisionMatches(_ params: [String: Any]) -> Bool {
        guard let expected = uint64(params["expected_revision"]) else { return false }
        return expected == revision
    }

    private func insertionIndex(_ value: Any?, count: Int) -> Int {
        let requested = uint64(value).map(Int.init) ?? count
        return min(max(0, requested), count)
    }

    private func uint64(_ value: Any?) -> UInt64? {
        if let number = value as? NSNumber { return number.uint64Value }
        if let integer = value as? Int { return UInt64(integer) }
        if let text = value as? String { return UInt64(text) }
        return nil
    }

    private func makeIdentifier() -> String {
        nextIdentifier += 1
        return String(format: "%032llx", nextIdentifier)
    }

    // MARK: - Framing

    private struct Frame {
        let type: UInt8
        let stream: UInt64
        let payload: Data
    }

    private func readFrame(_ fd: Int32) -> Frame? {
        guard let header = readExactly(fd, 24) else { return nil }
        let length = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        let type = header[4]
        let stream = header.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt64.self) }
        guard Int(length) <= 1_048_576 else { return nil }
        let payload = length == 0 ? Data() : readExactly(fd, Int(length))
        guard let payload else { return nil }
        return Frame(type: type, stream: stream, payload: payload)
    }

    private func writeFrame(_ fd: Int32, type: UInt8, payload: Data) -> Bool {
        var header = [UInt8](repeating: 0, count: 24)
        let length = UInt32(payload.count)
        withUnsafeBytes(of: length.littleEndian) { header.replaceSubrange(0..<4, with: $0) }
        header[4] = type
        return writeAll(fd, Data(header)) && writeAll(fd, payload)
    }

    private func readExactly(_ fd: Int32, _ count: Int) -> Data? {
        var data = Data(count: count)
        let read = data.withUnsafeMutableBytes { buffer -> Int in
            guard let base = buffer.baseAddress else { return -1 }
            var offset = 0
            while offset < count {
                let result = Darwin.read(fd, base.advanced(by: offset), count - offset)
                if result <= 0 { return result }
                offset += result
            }
            return offset
        }
        return read == count ? data : nil
    }

    private func writeAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { buffer -> Bool in
            guard let base = buffer.baseAddress else { return true }
            var offset = 0
            while offset < data.count {
                let result = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if result <= 0 { return false }
                offset += result
            }
            return true
        }
    }

    private enum ServerError: Error { case socket, bind }

    private static let welcome = """
    {"version":0,"daemon_id":"00000000000000000000000000000001","engine_build_id":"libghostty-vt-1.0.2","limits":{"frame_payload_bytes":1048576,"clients":64,"windows":64,"tabs":512,"panes":256,"control_json_depth":16,"queued_bytes_per_stream":4194304,"queued_bytes_per_client":16777216,"input_bytes_per_pane":16777216,"snapshot_bytes":536870912,"snapshot_chunk_bytes":65536,"image_bytes_per_pane":67108864}}
    """
}

final class InputRecorder: @unchecked Sendable {
    struct Entry {
        let type: UInt8
        let stream: UInt64
        let paneID: String?
        let payload: Data
    }

    private let lock = NSLock()
    private var types: [UInt8] = []
    private var payloads: [UInt8: Data] = [:]
    private var streamIDs: [UInt64] = []
    private var orderedPayloads: [Entry] = []

    var inputCount: Int {
        lock.lock(); defer { lock.unlock() }
        return types.count
    }

    var streams: [UInt64] {
        lock.lock(); defer { lock.unlock() }
        return streamIDs
    }

    func record(type: UInt8, stream: UInt64, paneID: String?, payload: Data) {
        lock.lock(); defer { lock.unlock() }
        types.append(type)
        streamIDs.append(stream)
        payloads[type] = payload
        orderedPayloads.append(Entry(
            type: type,
            stream: stream,
            paneID: paneID,
            payload: payload
        ))
    }

    func orderedPayloads(type: UInt8) -> [Data] {
        lock.lock(); defer { lock.unlock() }
        return orderedPayloads.filter { $0.type == type }.map(\.payload)
    }

    func orderedEntries() -> [Entry] {
        lock.lock(); defer { lock.unlock() }
        return orderedPayloads
    }

    /// Pane IDs that received input events, so a test can prove each pane
    /// typed through its own stream.
    func inputPanes() -> Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(orderedPayloads.compactMap { entry in
            guard entry.type == 32 else { return nil }
            return entry.paneID
        })
    }

    func inputType(_ type: UInt8) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return types.contains(type)
    }

    func payload(_ type: UInt8) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return payloads[type]
    }
}

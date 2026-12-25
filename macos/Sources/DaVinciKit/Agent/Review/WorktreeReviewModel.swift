import Foundation

/// Active review comment draft anchored to one diff line.
public struct ReviewCommentDraft: Equatable, Sendable {
    public let file: String
    public let line: Int
    public let side: ReviewDiffSide
    public var text: String

    public init(file: String, line: Int, side: ReviewDiffSide, text: String = "") {
        self.file = file
        self.line = line
        self.side = side
        self.text = text
    }

    public var comment: ReviewLineComment {
        ReviewLineComment(file: file, line: line, side: side, text: text)
    }
}

/// Encoded `pane.send` request ready for `TerminalWindowSession.agentRequest`.
public struct ReviewSendRequest: Equatable, Sendable {
    public let method: String
    public let paramsJSON: Data

    public init(method: String = "pane.send", paramsJSON: Data) {
        self.method = method
        self.paramsJSON = paramsJSON
    }
}

/// Pair of `pane.send` requests delivering one comment message followed by Enter.
public struct ReviewCommentDelivery: Equatable, Sendable {
    public let paneID: String
    public let message: String
    public let textRequest: ReviewSendRequest
    public let enterRequest: ReviewSendRequest

    public static let enterKey: [String: Int] = [
        "action": 1,
        "flags": 0,
        "mods": 0,
        "consumed_mods": 0,
        "key": 58,
        "unshifted": 0,
    ]

    public static func build(paneID: String, comment: ReviewLineComment) throws -> ReviewCommentDelivery {
        let trimmedPane = paneID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPane.isEmpty else {
            throw ReviewCommentError.invalidPane
        }
        let message = try comment.formattedMessage()
        let textObject: [String: Any] = ["pane_id": trimmedPane, "text": message]
        let enterObject: [String: Any] = ["pane_id": trimmedPane, "key": enterKey]
        let textJSON = try JSONSerialization.data(withJSONObject: textObject, options: [.sortedKeys])
        let enterJSON = try JSONSerialization.data(withJSONObject: enterObject, options: [.sortedKeys])
        return ReviewCommentDelivery(
            paneID: trimmedPane,
            message: message,
            textRequest: ReviewSendRequest(paramsJSON: textJSON),
            enterRequest: ReviewSendRequest(paramsJSON: enterJSON)
        )
    }
}

/// Injectable sender used by `WorktreeReviewModel` so view layers own transport.
public typealias ReviewRequestSender = @Sendable (ReviewSendRequest) async throws -> Void

/// Pure keyboard-first navigation state for reviewing a worktree diff (D105).
public struct WorktreeReviewState: Equatable, Sendable {
    public private(set) var diff: WorktreeReviewDiff
    public private(set) var filterQuery: String = ""
    public private(set) var selectedFileIndex: Int = 0
    public private(set) var selectedHunkIndex: Int = 0
    public private(set) var selectedLineIndex: Int = 0
    public private(set) var collapsedFiles: Set<String> = []
    public private(set) var draft: ReviewCommentDraft?
    public private(set) var history: [String] = []
    public private(set) var historyIndex: Int = -1

    public init(diff: WorktreeReviewDiff) {
        self.diff = diff
        if let first = diff.files.first {
            self.history = [first.path]
            self.historyIndex = 0
        }
    }

    public var filteredFiles: [ReviewDiffFile] {
        let trimmed = filterQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return diff.files }
        return diff.files.filter { file in
            if file.path.localizedCaseInsensitiveContains(trimmed) { return true }
            if let old = file.oldPath, old.localizedCaseInsensitiveContains(trimmed) { return true }
            return false
        }
    }

    public var selectedFile: ReviewDiffFile? {
        let files = filteredFiles
        guard files.indices.contains(selectedFileIndex) else { return nil }
        return files[selectedFileIndex]
    }

    public var selectedHunk: ReviewDiffHunk? {
        guard let file = selectedFile, !collapsedFiles.contains(file.path) else { return nil }
        guard file.hunks.indices.contains(selectedHunkIndex) else { return nil }
        return file.hunks[selectedHunkIndex]
    }

    public var selectedLine: ReviewDiffLine? {
        guard let hunk = selectedHunk else { return nil }
        guard hunk.lines.indices.contains(selectedLineIndex) else { return nil }
        return hunk.lines[selectedLineIndex]
    }

    public var isSelectedFileCollapsed: Bool {
        guard let file = selectedFile else { return false }
        return collapsedFiles.contains(file.path)
    }

    public mutating func setDiff(_ next: WorktreeReviewDiff) {
        let previousPath = selectedFile?.path
        diff = next
        if let previousPath,
           let index = filteredFiles.firstIndex(where: { $0.path == previousPath })
        {
            selectedFileIndex = index
            clampCursor()
        } else {
            selectedFileIndex = 0
            selectedHunkIndex = 0
            selectedLineIndex = 0
            clampCursor()
        }
    }

    public mutating func setFilter(_ query: String) {
        let previousPath = selectedFile?.path
        filterQuery = query
        let files = filteredFiles
        if let previousPath,
           let index = files.firstIndex(where: { $0.path == previousPath })
        {
            selectedFileIndex = index
        } else {
            selectedFileIndex = 0
            selectedHunkIndex = 0
            selectedLineIndex = 0
        }
        clampCursor()
    }

    public mutating func selectFile(path: String) {
        guard let index = filteredFiles.firstIndex(where: { $0.path == path }) else { return }
        selectedFileIndex = index
        selectedHunkIndex = 0
        selectedLineIndex = 0
        clampCursor()
        recordHistory(path)
    }

    public mutating func selectNextFile() {
        let files = filteredFiles
        guard selectedFileIndex + 1 < files.count else { return }
        selectedFileIndex += 1
        selectedHunkIndex = 0
        selectedLineIndex = 0
        clampCursor()
        recordHistory(files[selectedFileIndex].path)
    }

    public mutating func selectPreviousFile() {
        let files = filteredFiles
        guard selectedFileIndex > 0, !files.isEmpty else { return }
        selectedFileIndex -= 1
        selectedHunkIndex = 0
        selectedLineIndex = 0
        clampCursor()
        recordHistory(files[selectedFileIndex].path)
    }

    public mutating func selectNextHunk() {
        let files = filteredFiles
        guard files.indices.contains(selectedFileIndex) else { return }
        let file = files[selectedFileIndex]
        if !collapsedFiles.contains(file.path), selectedHunkIndex + 1 < file.hunks.count {
            selectedHunkIndex += 1
            selectedLineIndex = 0
            return
        }
        var nextFile = selectedFileIndex + 1
        while nextFile < files.count {
            let candidate = files[nextFile]
            if !collapsedFiles.contains(candidate.path), !candidate.hunks.isEmpty {
                selectedFileIndex = nextFile
                selectedHunkIndex = 0
                selectedLineIndex = 0
                recordHistory(candidate.path)
                return
            }
            nextFile += 1
        }
    }

    public mutating func selectPreviousHunk() {
        let files = filteredFiles
        guard files.indices.contains(selectedFileIndex) else { return }
        let file = files[selectedFileIndex]
        if !collapsedFiles.contains(file.path), selectedHunkIndex > 0 {
            selectedHunkIndex -= 1
            selectedLineIndex = 0
            return
        }
        var prevFile = selectedFileIndex - 1
        while prevFile >= 0 {
            let candidate = files[prevFile]
            if !collapsedFiles.contains(candidate.path), !candidate.hunks.isEmpty {
                selectedFileIndex = prevFile
                selectedHunkIndex = candidate.hunks.count - 1
                selectedLineIndex = 0
                recordHistory(candidate.path)
                return
            }
            prevFile -= 1
        }
    }

    public mutating func selectNextLine() {
        let files = filteredFiles
        guard files.indices.contains(selectedFileIndex) else { return }
        let file = files[selectedFileIndex]
        if !collapsedFiles.contains(file.path), file.hunks.indices.contains(selectedHunkIndex) {
            let hunk = file.hunks[selectedHunkIndex]
            if selectedLineIndex + 1 < hunk.lines.count {
                selectedLineIndex += 1
                return
            }
            if selectedHunkIndex + 1 < file.hunks.count {
                selectedHunkIndex += 1
                selectedLineIndex = 0
                return
            }
        }
        if selectedFileIndex + 1 < files.count {
            selectedFileIndex += 1
            selectedHunkIndex = 0
            selectedLineIndex = 0
            clampCursor()
            recordHistory(files[selectedFileIndex].path)
        }
    }

    public mutating func selectPreviousLine() {
        let files = filteredFiles
        guard files.indices.contains(selectedFileIndex) else { return }
        let file = files[selectedFileIndex]
        if !collapsedFiles.contains(file.path), file.hunks.indices.contains(selectedHunkIndex) {
            if selectedLineIndex > 0 {
                selectedLineIndex -= 1
                return
            }
            if selectedHunkIndex > 0 {
                selectedHunkIndex -= 1
                selectedLineIndex = max(0, file.hunks[selectedHunkIndex].lines.count - 1)
                return
            }
        }
        if selectedFileIndex > 0 {
            selectedFileIndex -= 1
            let previous = files[selectedFileIndex]
            if collapsedFiles.contains(previous.path) || previous.hunks.isEmpty {
                selectedHunkIndex = 0
                selectedLineIndex = 0
            } else {
                selectedHunkIndex = previous.hunks.count - 1
                selectedLineIndex = max(0, previous.hunks[selectedHunkIndex].lines.count - 1)
            }
            recordHistory(previous.path)
        }
    }

    /// Toggles collapsed state for the currently selected file (Space).
    public mutating func toggleExpanded() {
        guard let file = selectedFile else { return }
        if collapsedFiles.contains(file.path) {
            collapsedFiles.remove(file.path)
        } else {
            collapsedFiles.insert(file.path)
        }
        selectedHunkIndex = 0
        selectedLineIndex = 0
    }

    /// Opens a comment draft anchored to the currently selected line (Return).
    public mutating func openCommentDraft(initialText: String = "") throws {
        guard let file = selectedFile,
              let line = selectedLine,
              let lineNumber = line.commentLineNumber
        else {
            throw ReviewCommentError.noSelection
        }
        draft = ReviewCommentDraft(
            file: file.path,
            line: lineNumber,
            side: line.commentSide,
            text: initialText
        )
    }

    public mutating func updateDraftText(_ text: String) {
        guard var current = draft else { return }
        current.text = text
        draft = current
    }

    public mutating func clearDraft() {
        draft = nil
    }

    /// Escape clears the active filter first, then cancels an open comment draft.
    public mutating func handleEscape() {
        if !filterQuery.isEmpty {
            setFilter("")
            return
        }
        if draft != nil {
            draft = nil
        }
    }

    /// Navigates back through visited files (`Cmd-[`).
    @discardableResult
    public mutating func navigateBack() -> Bool {
        var cursor = historyIndex - 1
        while cursor >= 0 {
            let path = history[cursor]
            if let index = filteredFiles.firstIndex(where: { $0.path == path }) {
                historyIndex = cursor
                selectedFileIndex = index
                selectedHunkIndex = 0
                selectedLineIndex = 0
                clampCursor()
                return true
            }
            cursor -= 1
        }
        return false
    }

    /// Navigates forward through visited files (`Cmd-]`).
    @discardableResult
    public mutating func navigateForward() -> Bool {
        var cursor = historyIndex + 1
        while cursor < history.count {
            let path = history[cursor]
            if let index = filteredFiles.firstIndex(where: { $0.path == path }) {
                historyIndex = cursor
                selectedFileIndex = index
                selectedHunkIndex = 0
                selectedLineIndex = 0
                clampCursor()
                return true
            }
            cursor += 1
        }
        return false
    }

    public func buildCommentDelivery(paneID: String) throws -> ReviewCommentDelivery {
        guard let draft else {
            throw ReviewCommentError.noSelection
        }
        return try ReviewCommentDelivery.build(paneID: paneID, comment: draft.comment)
    }

    private mutating func clampCursor() {
        let files = filteredFiles
        guard !files.isEmpty else {
            selectedFileIndex = 0
            selectedHunkIndex = 0
            selectedLineIndex = 0
            return
        }
        selectedFileIndex = min(max(selectedFileIndex, 0), files.count - 1)
        let file = files[selectedFileIndex]
        if collapsedFiles.contains(file.path) || file.hunks.isEmpty {
            selectedHunkIndex = 0
            selectedLineIndex = 0
            return
        }
        selectedHunkIndex = min(max(selectedHunkIndex, 0), file.hunks.count - 1)
        let hunk = file.hunks[selectedHunkIndex]
        if hunk.lines.isEmpty {
            selectedLineIndex = 0
        } else {
            selectedLineIndex = min(max(selectedLineIndex, 0), hunk.lines.count - 1)
        }
    }

    private mutating func recordHistory(_ path: String) {
        if history.indices.contains(historyIndex), history[historyIndex] == path {
            return
        }
        if historyIndex + 1 < history.count {
            history.removeSubrange((historyIndex + 1)..<history.count)
        }
        history.append(path)
        historyIndex = history.count - 1
    }
}

/// Main-actor coordinator exposing keyboard navigation and comment delivery for `P34.3`.
@MainActor
public final class WorktreeReviewModel {
    public private(set) var state: WorktreeReviewState
    private let sendRequest: ReviewRequestSender

    public init(diff: WorktreeReviewDiff, sendRequest: @escaping ReviewRequestSender) {
        self.state = WorktreeReviewState(diff: diff)
        self.sendRequest = sendRequest
    }

    public func setDiff(_ diff: WorktreeReviewDiff) {
        state.setDiff(diff)
    }

    public func setFilter(_ query: String) {
        state.setFilter(query)
    }

    public func selectFile(path: String) {
        state.selectFile(path: path)
    }

    public func selectNextFile() {
        state.selectNextFile()
    }

    public func selectPreviousFile() {
        state.selectPreviousFile()
    }

    public func selectNextHunk() {
        state.selectNextHunk()
    }

    public func selectPreviousHunk() {
        state.selectPreviousHunk()
    }

    public func selectNextLine() {
        state.selectNextLine()
    }

    public func selectPreviousLine() {
        state.selectPreviousLine()
    }

    public func toggleExpanded() {
        state.toggleExpanded()
    }

    public func openCommentDraft(initialText: String = "") throws {
        try state.openCommentDraft(initialText: initialText)
    }

    public func updateDraftText(_ text: String) {
        state.updateDraftText(text)
    }

    public func handleEscape() {
        state.handleEscape()
    }

    @discardableResult
    public func navigateBack() -> Bool {
        state.navigateBack()
    }

    @discardableResult
    public func navigateForward() -> Bool {
        state.navigateForward()
    }

    /// Sends the active draft as one text message followed by Enter, clearing the draft on success.
    @discardableResult
    public func submitDraft(paneID: String) async throws -> String {
        let delivery = try state.buildCommentDelivery(paneID: paneID)
        try await sendRequest(delivery.textRequest)
        try await sendRequest(delivery.enterRequest)
        state.clearDraft()
        return delivery.message
    }
}

import Foundation

/// Status of a file in a worktree review diff, matching `davinci worktree diff --json`.
public enum ReviewFileStatus: String, Codable, Equatable, Sendable {
    case added
    case modified
    case deleted
    case renamed
    case copied
    case untracked
    case typeChanged = "type_changed"
}

/// Kind of line inside a unified diff hunk.
public enum ReviewDiffLineKind: String, Codable, Equatable, Sendable {
    case context
    case add
    case delete
}

/// Side of the diff targeted by a review comment.
public enum ReviewDiffSide: String, Codable, Equatable, Sendable {
    case new
    case old
}

/// One line inside a diff hunk.
public struct ReviewDiffLine: Codable, Equatable, Sendable {
    public let kind: ReviewDiffLineKind
    public let oldLine: Int?
    public let newLine: Int?
    public let text: String

    enum CodingKeys: String, CodingKey {
        case kind
        case oldLine = "old_line"
        case newLine = "new_line"
        case text
    }

    public init(kind: ReviewDiffLineKind, oldLine: Int? = nil, newLine: Int? = nil, text: String) {
        self.kind = kind
        self.oldLine = oldLine
        self.newLine = newLine
        self.text = text
    }

    public var commentLineNumber: Int? {
        kind == .delete ? oldLine : (newLine ?? oldLine)
    }

    public var commentSide: ReviewDiffSide {
        kind == .delete ? .old : .new
    }
}

/// One contiguous hunk in a file diff.
public struct ReviewDiffHunk: Codable, Equatable, Sendable {
    public let header: String
    public let oldStart: Int
    public let oldCount: Int
    public let newStart: Int
    public let newCount: Int
    public let lines: [ReviewDiffLine]

    enum CodingKeys: String, CodingKey {
        case header
        case oldStart = "old_start"
        case oldCount = "old_count"
        case newStart = "new_start"
        case newCount = "new_count"
        case lines
    }

    public init(
        header: String,
        oldStart: Int,
        oldCount: Int,
        newStart: Int,
        newCount: Int,
        lines: [ReviewDiffLine]
    ) {
        self.header = header
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.lines = lines
    }
}

/// Diff metadata and hunks for a single changed or untracked file.
public struct ReviewDiffFile: Codable, Equatable, Sendable {
    public let path: String
    public let oldPath: String?
    public let status: ReviewFileStatus
    public let isBinary: Bool
    public let additions: Int
    public let deletions: Int
    public let truncated: Bool
    public let hunks: [ReviewDiffHunk]

    enum CodingKeys: String, CodingKey {
        case path
        case oldPath = "old_path"
        case status
        case isBinary = "is_binary"
        case additions
        case deletions
        case truncated
        case hunks
    }

    public init(
        path: String,
        oldPath: String? = nil,
        status: ReviewFileStatus,
        isBinary: Bool = false,
        additions: Int = 0,
        deletions: Int = 0,
        truncated: Bool = false,
        hunks: [ReviewDiffHunk] = []
    ) {
        self.path = path
        self.oldPath = oldPath
        self.status = status
        self.isBinary = isBinary
        self.additions = additions
        self.deletions = deletions
        self.truncated = truncated
        self.hunks = hunks
    }
}

/// Structured diff of an agent worktree against its base revision.
public struct WorktreeReviewDiff: Codable, Equatable, Sendable {
    public let worktree: String
    public let branch: String?
    public let base: String
    public let head: String?
    public let filesTotal: Int
    public let truncated: Bool
    public let files: [ReviewDiffFile]

    enum CodingKeys: String, CodingKey {
        case worktree
        case branch
        case base
        case head
        case filesTotal = "files_total"
        case truncated
        case files
    }

    public init(
        worktree: String,
        branch: String? = nil,
        base: String,
        head: String? = nil,
        filesTotal: Int,
        truncated: Bool = false,
        files: [ReviewDiffFile]
    ) {
        self.worktree = worktree
        self.branch = branch
        self.base = base
        self.head = head
        self.filesTotal = filesTotal
        self.truncated = truncated
        self.files = files
    }

    public static func decode(from data: Data) throws -> WorktreeReviewDiff {
        try JSONDecoder().decode(WorktreeReviewDiff.self, from: data)
    }
}

/// Validation errors produced when constructing a review comment message.
public enum ReviewCommentError: Error, Equatable, Sendable {
    case invalidFile
    case invalidLine
    case emptyComment
    case invalidComment
    case invalidPane
    case noSelection
}

/// A review comment anchored to one file and 1-based line number.
public struct ReviewLineComment: Equatable, Sendable {
    public let file: String
    public let line: Int
    public let side: ReviewDiffSide
    public let text: String

    public init(file: String, line: Int, side: ReviewDiffSide = .new, text: String) {
        self.file = file
        self.line = line
        self.side = side
        self.text = text
    }

    /// Mirrors `worktree.isValidFilePath` in Zig.
    public static func isValidFilePath(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard let first = bytes.first, first != UInt8(ascii: "-"), first != UInt8(ascii: "/") else {
            return false
        }
        for byte in bytes where byte < 0x20 || byte == 0x7f || byte == UInt8(ascii: "\\") {
            return false
        }
        for part in value.split(separator: "/", omittingEmptySubsequences: false) {
            if part.isEmpty || part == "." || part == ".." {
                return false
            }
        }
        return true
    }

    /// Mirrors `worktree.sanitizeSingleLine` in Zig so comments remain one message.
    public static func sanitizeSingleLine(_ raw: String) -> String {
        var result: [UInt8] = []
        result.reserveCapacity(raw.utf8.count)
        var pendingSpace = false
        for byte in raw.utf8 {
            if byte <= 0x20 || byte == 0x7f {
                if !result.isEmpty { pendingSpace = true }
                continue
            }
            if pendingSpace {
                result.append(0x20)
                pendingSpace = false
            }
            result.append(byte)
        }
        return String(decoding: result, as: UTF8.self)
    }

    /// Formats the single-line message typed into an agent's pane.
    public func formattedMessage() throws -> String {
        guard Self.isValidFilePath(file) else {
            throw ReviewCommentError.invalidFile
        }
        guard line >= 1 else {
            throw ReviewCommentError.invalidLine
        }
        if text.utf8.contains(0) {
            throw ReviewCommentError.invalidComment
        }
        let sanitized = Self.sanitizeSingleLine(text)
        guard !sanitized.isEmpty else {
            throw ReviewCommentError.emptyComment
        }
        if side == .old {
            return "Review comment on \(file):\(line) (removed): \(sanitized)"
        }
        return "Review comment on \(file):\(line): \(sanitized)"
    }
}

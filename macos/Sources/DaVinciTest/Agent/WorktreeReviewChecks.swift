import DaVinciKit
import Foundation

@MainActor
enum WorktreeReviewChecks {
    static func run(_ check: (String, Bool) -> Void) {
        decodingChecks(check)
        commentFormattingChecks(check)
        navigationChecks(check)
        deliveryChecks(check)
    }

    private static func sampleDiff() -> WorktreeReviewDiff {
        WorktreeReviewDiff(
            worktree: "/tmp/wt",
            branch: "feat/review",
            base: "abc123",
            head: "def456",
            filesTotal: 3,
            truncated: false,
            files: [
                ReviewDiffFile(
                    path: "src/alpha.zig",
                    status: .modified,
                    additions: 1,
                    deletions: 1,
                    hunks: [
                        ReviewDiffHunk(
                            header: "@@ -1,2 +1,2 @@",
                            oldStart: 1,
                            oldCount: 2,
                            newStart: 1,
                            newCount: 2,
                            lines: [
                                ReviewDiffLine(kind: .context, oldLine: 1, newLine: 1, text: "const x = 1;"),
                                ReviewDiffLine(kind: .delete, oldLine: 2, text: "return x;"),
                                ReviewDiffLine(kind: .add, newLine: 2, text: "return x + 1;"),
                            ]
                        ),
                        ReviewDiffHunk(
                            header: "@@ -10,1 +10,2 @@",
                            oldStart: 10,
                            oldCount: 1,
                            newStart: 10,
                            newCount: 2,
                            lines: [
                                ReviewDiffLine(kind: .context, oldLine: 10, newLine: 10, text: "}"),
                                ReviewDiffLine(kind: .add, newLine: 11, text: "// end"),
                            ]
                        ),
                    ]
                ),
                ReviewDiffFile(
                    path: "src/beta.swift",
                    oldPath: "src/old-beta.swift",
                    status: .renamed,
                    additions: 1,
                    hunks: [
                        ReviewDiffHunk(
                            header: "@@ -0,0 +1,1 @@",
                            oldStart: 0,
                            oldCount: 0,
                            newStart: 1,
                            newCount: 1,
                            lines: [
                                ReviewDiffLine(kind: .add, newLine: 1, text: "let ready = true"),
                            ]
                        ),
                    ]
                ),
                ReviewDiffFile(
                    path: "assets/icon.png",
                    status: .untracked,
                    isBinary: true
                ),
            ]
        )
    }

    private static func decodingChecks(_ check: (String, Bool) -> Void) {
        let json = """
        {
          "worktree": "/tmp/wt",
          "branch": "feat/review",
          "base": "main",
          "head": "deadbeef",
          "files_total": 4,
          "truncated": true,
          "files": [
            {
              "path": "src/new.zig",
              "old_path": "src/old.zig",
              "status": "renamed",
              "is_binary": false,
              "additions": 2,
              "deletions": 1,
              "truncated": false,
              "hunks": [
                {
                  "header": "@@ -1,1 +1,2 @@",
                  "old_start": 1,
                  "old_count": 1,
                  "new_start": 1,
                  "new_count": 2,
                  "lines": [
                    { "kind": "delete", "old_line": 1, "text": "old" },
                    { "kind": "add", "new_line": 1, "text": "new" }
                  ]
                }
              ]
            },
            {
              "path": "img.bin",
              "status": "untracked",
              "is_binary": true,
              "additions": 0,
              "deletions": 0,
              "truncated": false,
              "hunks": []
            },
            {
              "path": "sym",
              "status": "type_changed",
              "is_binary": false,
              "additions": 0,
              "deletions": 0,
              "truncated": false,
              "hunks": []
            }
          ]
        }
        """
        guard let decoded = try? WorktreeReviewDiff.decode(from: Data(json.utf8)) else {
            check("review: decodes Zig worktree diff JSON", false)
            return
        }
        check(
            "review: decodes Zig worktree diff JSON",
            decoded.filesTotal == 4
                && decoded.truncated
                && decoded.files.count == 3
                && decoded.files[0].status == .renamed
                && decoded.files[0].oldPath == "src/old.zig"
                && decoded.files[0].hunks[0].lines[0].oldLine == 1
                && decoded.files[0].hunks[0].lines[0].newLine == nil
                && decoded.files[0].hunks[0].lines[1].newLine == 1
                && decoded.files[1].status == .untracked
                && decoded.files[1].isBinary
                && decoded.files[2].status == .typeChanged
        )
    }

    private static func commentFormattingChecks(_ check: (String, Bool) -> Void) {
        let added = ReviewLineComment(
            file: "src/main.zig",
            line: 42,
            side: .new,
            text: "check\nthis\r\tvalue\u{07}now"
        )
        let removed = ReviewLineComment(
            file: "dir/my file.swift",
            line: 7,
            side: .old,
            text: "why drop this?"
        )
        check(
            "review: formats single-line comment matching Zig format",
            (try? added.formattedMessage()) == "Review comment on src/main.zig:42: check this value now"
                && (try? removed.formattedMessage()) == "Review comment on dir/my file.swift:7 (removed): why drop this?"
        )

        let invalidCases: [ReviewLineComment] = [
            ReviewLineComment(file: "-flag.zig", line: 1, text: "hi"),
            ReviewLineComment(file: "../escape.zig", line: 1, text: "hi"),
            ReviewLineComment(file: "/abs.zig", line: 1, text: "hi"),
            ReviewLineComment(file: "a\\b.zig", line: 1, text: "hi"),
            ReviewLineComment(file: "a.zig", line: 0, text: "hi"),
            ReviewLineComment(file: "a.zig", line: 1, text: " \r\n\t\u{1b} "),
            ReviewLineComment(file: "a.zig", line: 1, text: "bad\u{0}byte"),
        ]
        check(
            "review: rejects invalid file paths, line numbers and comments",
            invalidCases.allSatisfy { (try? $0.formattedMessage()) == nil }
        )
    }

    private static func navigationChecks(_ check: (String, Bool) -> Void) {
        var state = WorktreeReviewState(diff: sampleDiff())
        check("review: starts on first file, hunk and line", state.selectedFile?.path == "src/alpha.zig" && state.selectedLine?.newLine == 1)

        state.selectNextLine()
        check(
            "review: stepping to deleted line targets old side",
            state.selectedLine?.kind == .delete && state.selectedLine?.commentLineNumber == 2 && state.selectedLine?.commentSide == .old
        )

        state.selectNextHunk()
        check("review: next hunk jumps within file", state.selectedHunk?.oldStart == 10 && state.selectedLine?.newLine == 10)

        state.selectNextLine()
        state.selectNextLine()
        check("review: next line crosses into next file", state.selectedFile?.path == "src/beta.swift" && state.selectedLine?.newLine == 1)

        check("review: back history returns to previous file", state.navigateBack() && state.selectedFile?.path == "src/alpha.zig")
        check("review: forward history returns to next file", state.navigateForward() && state.selectedFile?.path == "src/beta.swift")

        state.toggleExpanded()
        check("review: space collapses selected file and hides lines", state.isSelectedFileCollapsed && state.selectedLine == nil)
        state.toggleExpanded()
        check("review: space expands selected file again", !state.isSelectedFileCollapsed && state.selectedLine?.newLine == 1)

        state.setFilter("beta")
        check("review: filter narrows files and clamps selection", state.filteredFiles.count == 1 && state.selectedFile?.path == "src/beta.swift")

        let opened = (try? state.openCommentDraft(initialText: "looks good")) != nil
        check("review: return opens comment draft on selected line", opened && state.draft?.file == "src/beta.swift" && state.draft?.line == 1)

        state.handleEscape()
        check("review: first escape clears filter while keeping draft", state.filterQuery.isEmpty && state.draft != nil)
        state.handleEscape()
        check("review: second escape cancels draft", state.draft == nil)

        state.setFilter("no-match")
        state.selectNextFile()
        state.selectNextLine()
        check("review: empty filter result clamps safely", state.filteredFiles.isEmpty && state.selectedFile == nil && state.selectedLine == nil)
    }

    private static func deliveryChecks(_ check: (String, Bool) -> Void) {
        let box = RequestCapture()
        let model = WorktreeReviewModel(diff: sampleDiff()) { request in
            await MainActor.run {
                box.requests.append(request)
            }
        }
        try? model.openCommentDraft(initialText: "rename\nthis var")
        let emptyPaneRefused = (try? model.state.buildCommentDelivery(paneID: "   ")) == nil
        let sentMessage = runMainTask {
            try? await model.submitDraft(paneID: "11111111")
        } ?? nil

        var textOK = false
        var enterOK = false
        if box.requests.count == 2,
           let first = try? JSONSerialization.jsonObject(with: box.requests[0].paramsJSON) as? [String: Any],
           let second = try? JSONSerialization.jsonObject(with: box.requests[1].paramsJSON) as? [String: Any],
           let key = second["key"] as? [String: Int]
        {
            textOK = box.requests[0].method == "pane.send"
                && first["pane_id"] as? String == "11111111"
                && first["text"] as? String == "Review comment on src/alpha.zig:1: rename this var"
            enterOK = box.requests[1].method == "pane.send"
                && second["pane_id"] as? String == "11111111"
                && key["key"] == 58
        }
        check(
            "review: submit sends one formatted text message plus Enter and clears draft",
            emptyPaneRefused
                && sentMessage == "Review comment on src/alpha.zig:1: rename this var"
                && textOK
                && enterOK
                && model.state.draft == nil
        )
    }
}

@MainActor
private final class RequestCapture {
    var requests: [ReviewSendRequest] = []
}

import XCTest
@testable import Ghostype

/// Locks where a keystroke may reuse the previous prompt's tokens: only at a line break before an
/// unchanged non-whitespace byte, only on an exact old token boundary, never across a byte-less token.
final class PromptTailRetokenizationTests: XCTestCase {
    /// Toy tokenizer: one token per line (including its "\n"), so piece lengths are line lengths.
    private func lineTokens(_ text: String, bos: Bool = true) -> (tokens: [Int32], pieces: [Int32: Int]) {
        var tokens: [Int32] = bos ? [0] : []
        var pieces: [Int32: Int] = [0: 0]
        for (index, line) in text.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
            let id = Int32(index + 1)
            let isLast = index == text.split(separator: "\n", omittingEmptySubsequences: false).count - 1
            let length = line.utf8.count + (isLast ? 0 : 1)
            guard length > 0 else { continue }
            tokens.append(id)
            pieces[id] = length
        }
        return (tokens, pieces)
    }

    private func plan(_ old: String, _ new: String, bos: Bool = true) -> PromptTailRetokenization.Plan? {
        let (tokens, pieces) = lineTokens(old, bos: bos)
        return PromptTailRetokenization.plan(
            previousBytes: Array(old.utf8), previousTokens: tokens, newBytes: Array(new.utf8),
            leadingSpecialTokens: bos ? 1 : 0, pieceLength: { pieces[$0] ?? 0 }
        )
    }

    func test_keepsEveryLineBeforeTheEditedOne() {
        let old = "Screen: hello\nNotes: short\nHi Sam, thanks for the upd"
        let new = old + "a"
        XCTAssertEqual(plan(old, new), .init(keptTokenCount: 3, tailStartByte: "Screen: hello\nNotes: short\n".utf8.count))
    }

    func test_editInsideAnEarlierLineCutsBeforeThatLine() {
        let old = "Screen: hello\nNotes: short\nHi Sam"
        let new = "Screen: hello\nNotes: shorter\nHi Sam"
        XCTAssertEqual(plan(old, new), .init(keptTokenCount: 2, tailStartByte: "Screen: hello\n".utf8.count))
    }

    func test_refusesCutBeforeWhitespaceOrAtTheChangedByte() {
        // The only line break is followed by indentation, which could merge with the line break.
        XCTAssertNil(plan("Screen: hello\n Hi", "Screen: hello\n Hi!"))
        // The change starts right after the line break: that byte is not unchanged.
        XCTAssertNil(plan("Screen: hello\nHi", "Screen: hello\nYo"))
        // No line break at all.
        XCTAssertNil(plan("Hi Sam", "Hi Sam!"))
    }

    func test_refusesWhenTheCutIsNotAnOldTokenBoundaryOrCrossesAByteLessToken() {
        let old = "Screen: hello\nHi Sam"
        let new = old + "!"
        // A tokenizer whose first token spans the line break: no boundary at the cut.
        let spanning = PromptTailRetokenization.plan(
            previousBytes: Array(old.utf8), previousTokens: [0, 7, 8], newBytes: Array(new.utf8),
            leadingSpecialTokens: 1, pieceLength: { [7: 16, 8: 4][$0] ?? 0 }
        )
        XCTAssertNil(spanning)
        // A byte-less special token inside the head.
        let special = PromptTailRetokenization.plan(
            previousBytes: Array(old.utf8), previousTokens: [0, 9, 1, 2], newBytes: Array(new.utf8),
            leadingSpecialTokens: 1, pieceLength: { [1: 14, 2: 6][$0] ?? 0 }
        )
        XCTAssertNil(special)
    }

    func test_worksWithoutBOS() {
        let old = "Screen: hello\nHi"
        XCTAssertEqual(plan(old, old + "!", bos: false), .init(keptTokenCount: 1, tailStartByte: 14))
    }
}

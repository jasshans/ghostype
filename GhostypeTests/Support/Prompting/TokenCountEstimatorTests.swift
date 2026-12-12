import XCTest
@testable import Ghostype

/// Tests for the heuristic token-count estimator. It approximates real tokenizers, but the heuristic
/// itself is deterministic, and prompt budgeting depends on those exact counts, so the cases pin
/// exact values including the half-way rounding boundary and spaceless CJK text.
final class TokenCountEstimatorTests: XCTestCase {
    func test_estimate_matchesWordAwareHeuristic() {
        let cases: [(text: String, expected: Int)] = [
            ("", 0),
            ("   \n\t ", 0),
            ("...", 0),                      // punctuation alone is not a word
            ("a", 1),                        // every word is at least one token
            ("hi there", 2),
            ("abcde", 1),                    // 1.25 rounds down
            ("abcdef", 2),                   // 1.5 rounds away from zero
            ("abcdefghij", 3),               // 2.5 rounds away from zero
            ("internationalization", 5),
            ("word word word word word", 5), // scales linearly with word count
            ("cant", 1),
            ("can't", 2),                    // punctuation splits a contraction
            ("foobarbaz", 2),
            ("foo.bar.baz", 3),              // and a dotted identifier
            ("func(x)", 2)
        ]
        for testCase in cases {
            XCTAssertEqual(
                TokenCountEstimator.estimate(testCase.text),
                testCase.expected,
                "text \(testCase.text.debugDescription)"
            )
        }
    }

    func test_estimateCountsCJKCharactersAndMixedTextWithoutSplittingAccentedWords() {
        XCTAssertEqual(TokenCountEstimator.estimate("日本語"), 3)
        XCTAssertEqual(TokenCountEstimator.estimate("こんにちは"), 5)
        XCTAssertEqual(TokenCountEstimator.estimate("Hello 世界!"), 3)
        XCTAssertEqual(TokenCountEstimator.estimate("ăăăă"), 2)
    }

    func test_promptTokenWindowDropsOldCaretTokensInStableChunks() {
        let first = Array(Int32(0)..<Int32(300))
        let firstTrimmed = PromptTokenWindow.trim(
            first,
            maximumCount: 200,
            caretPrefixStartIndex: 20
        )
        XCTAssertEqual(firstTrimmed.count, 172)
        XCTAssertEqual(Array(firstTrimmed.prefix(20)), Array(first.prefix(20)))

        let next = Array(Int32(0)..<Int32(301))
        let nextTrimmed = PromptTokenWindow.trim(
            next,
            maximumCount: 200,
            caretPrefixStartIndex: 20
        )
        XCTAssertEqual(nextTrimmed, Array(firstTrimmed) + [300])
    }

    func test_promptTokenWindowFindsTheCaretBoundaryWithoutSplittingTokens() {
        let pieces: [[UInt8]] = [[], Array("prefix".utf8), Array("\n\n".utf8), Array("typed".utf8)]
        let exact = PromptTokenWindow.caretPrefixStartIndex(
            tokens: [0, 1, 2, 3],
            prefaceByteCount: "prefix\n\n".utf8.count,
            piece: { pieces[Int($0)] }
        )
        XCTAssertEqual(exact, 3)

        let crossing = PromptTokenWindow.caretPrefixStartIndex(
            tokens: [0, 1, 2],
            prefaceByteCount: 3,
            piece: { [[], Array("preface".utf8), Array(" typed".utf8)][Int($0)] }
        )
        XCTAssertEqual(crossing, 1, "A token crossing the boundary belongs with the live caret text.")
    }

    func test_promptTokenWindowFallsBackWhenThePrefaceCannotFit() {
        let tokens = Array(Int32(0)..<Int32(300))
        XCTAssertEqual(
            PromptTokenWindow.trim(tokens, maximumCount: 200, caretPrefixStartIndex: 210),
            Array(tokens.suffix(200))
        )
    }
}

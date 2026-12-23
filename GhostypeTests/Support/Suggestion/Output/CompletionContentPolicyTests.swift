import XCTest
@testable import Ghostype

final class CompletionContentPolicyTests: XCTestCase {
    func testPunctuationOnlyCompletionsAreRejected() {
        // Eval: email-signoff-04 ",", email-confirm-16 ":", prose-memo-11 ":", code-comment-01 ".".
        XCTAssertEqual(CompletionContentPolicy.rejection(for: ",", precedingText: "Best "), .noWordContent)
        XCTAssertEqual(CompletionContentPolicy.rejection(for: ":", precedingText: "scheduled for "), .noWordContent)
        XCTAssertEqual(CompletionContentPolicy.rejection(for: ".", precedingText: "Thanks for your patience"), .noWordContent)
        XCTAssertEqual(CompletionContentPolicy.rejection(for: "…", precedingText: "so"), .noWordContent)
    }

    func testClosingPunctuationRightAfterATypedSpaceIsRejected() {
        // Eval: chat-weekend-12 "! the view was beautiful" after "do it again ".
        XCTAssertEqual(
            CompletionContentPolicy.rejection(for: "! the view was beautiful", precedingText: "we should do it again "),
            .punctuationAfterSpace
        )
        XCTAssertNil(CompletionContentPolicy.rejection(for: "soon!", precedingText: "we should do it again "))
        XCTAssertNil(CompletionContentPolicy.rejection(for: ", and", precedingText: "we should do it again"), "no space typed: the model may be attaching punctuation to the word")
        XCTAssertNil(CompletionContentPolicy.rejection(for: "(maybe)", precedingText: "we should "), "opening punctuation can start a word")
    }

    func testScaffoldingAndMetaResponsesAreRejected() {
        XCTAssertEqual(CompletionContentPolicy.rejection(for: "[User 0001]", precedingText: "asdkfj "), .scaffolding)
        XCTAssertEqual(CompletionContentPolicy.rejection(for: "12:03 PM · 1 min read · Reply · 1 Like", precedingText: "wfhqk "), .scaffolding)
        XCTAssertEqual(CompletionContentPolicy.rejection(for: "<code>on_message</code> function.", precedingText: "a race condition in the "), .scaffolding)
        XCTAssertEqual(
            CompletionContentPolicy.rejection(for: "I'm not sure what you mean by \"the text\".", precedingText: "xq vbnz "),
            .scaffolding
        )
        XCTAssertNil(CompletionContentPolicy.rejection(for: "<div>", precedingText: "<p>hello</p> "), "markup in a markup field is content")
        XCTAssertNil(CompletionContentPolicy.rejection(for: "thing that's like a sandwich", precedingText: "that new "))
    }

    func testLoopingCompletionsAreRejected() {
        // Live (Chrome, 90ms/key): "Hi S" -> ". Hi S. Hi S. Hi S."; ", t" -> "ttttt, 123456" passes (one word).
        let policy = CompletionContentPolicy.self
        XCTAssertEqual(policy.rejection(for: ". Hi S. Hi S. Hi S.", precedingText: "charlie. Hi S"), .repetitiveContent)
        XCTAssertEqual(policy.rejection(for: "no no no no", precedingText: "oh "), .repetitiveContent)
        XCTAssertEqual(policy.rejection(for: "over and over and over and over", precedingText: "again "), .repetitiveContent)
        // CJK loops have no spaces to split on: a 2-char unit containing a letter, repeated 3x.
        // Measured on Bonsai 2B. An IP address is not a loop (no letter in the unit).
        XCTAssertEqual(policy.rejection(for: "夜は夜は夜は", precedingText: "今"), .repetitiveContent)
        XCTAssertNil(CompletionContentPolicy.rejection(for: "10.10.10.10", precedingText: "ping "))
        XCTAssertNil(CompletionContentPolicy.rejection(for: "very very good", precedingText: "it was "), "two copies are emphasis")
        XCTAssertNil(CompletionContentPolicy.rejection(for: "day after day, week after week", precedingText: "it went on "))
        // Text written without spaces loops in its characters (Bonsai 2B eval, 2026-10-21).
        XCTAssertEqual(policy.rejection(for: "夜は夜は夜は夜は夜は", precedingText: "夜は"), .repetitiveContent)
        XCTAssertEqual(policy.rejection(for: "玩吧。我，李四，李四，李四，李四", precedingText: "我们一起去"), .repetitiveContent)
        XCTAssertNil(policy.rejection(for: "散歩に行きましょう。", precedingText: "天気が良いので、"))
        XCTAssertNil(policy.rejection(for: "at 10.10.10.10 now", precedingText: "the server is "), "numbers are not a loop")
        XCTAssertNil(policy.rejection(for: "Mississippi", precedingText: "down the "))
    }

    func testCompletionsCopiedFromTheRecentTextAreRejected() {
        // Live: "Hi Sarah, thanks for s" -> ". Hi Sarah, thanks for s."
        XCTAssertEqual(
            CompletionContentPolicy.rejection(for: ". Hi Sarah, thanks for s.", precedingText: "Field one. Hi Sarah, thanks for s"),
            .copiesPrecedingText
        )
        XCTAssertEqual(
            CompletionContentPolicy.rejection(for: " through the first two sections and", precedingText: "I went through the first two sections and"),
            .copiesPrecedingText
        )
        XCTAssertNil(
            CompletionContentPolicy.rejection(for: " for the invitation to the party.", precedingText: "thanks for the draft. Thanks"),
            "three shared words are ordinary phrasing"
        )
        XCTAssertNil(
            CompletionContentPolicy.rejection(
                for: " sending over the draft of the proposal",
                precedingText: "Thanks for sending over the draft. I also want the "
            ),
            "a four-word run inside a longer new thought stays under the copy threshold"
        )
    }

    /// Live 2026-12-23: with 4-7-word suggestions the copy of a ten-word sentence never reached the four words
    /// before the caret, so accepting word after word wrote the same sentence forever.
    func testASentenceTheTextAlreadyHoldsIsNotStartedAgain() {
        let policy = CompletionContentPolicy.self
        let sentence = "I want you to fix the prediction it's not good."
        let draft = "Let's see if the prediction makes sense: \(sentence)"
        XCTAssertEqual(policy.rejection(for: " I want you to fix the", precedingText: draft), .copiesPrecedingText)
        XCTAssertEqual(policy.rejection(for: "I want you to fix the", precedingText: draft + "\n"), .copiesPrecedingText)
        // Halfway through the copy, at a word boundary and inside a word.
        XCTAssertEqual(policy.rejection(for: "to fix the prediction", precedingText: draft + " I want you "), .copiesPrecedingText)
        XCTAssertEqual(policy.rejection(for: "ou to fix the", precedingText: draft + " I want y"), .copiesPrecedingText)
        // Across the end of the copied sentence into the next copy.
        XCTAssertEqual(
            policy.rejection(for: " it's not good. I want you", precedingText: draft + " I want you to fix the prediction"),
            .copiesPrecedingText
        )
        // From further back, at the start of the new sentence or after its first word.
        XCTAssertEqual(
            policy.rejection(for: " see if the prediction", precedingText: draft + " It is slow too. Let's"), .copiesPrecedingText
        )
        XCTAssertEqual(
            policy.rejection(for: " Let's see if the prediction", precedingText: draft + " It is slow too."), .copiesPrecedingText
        )
    }

    /// Live 2026-12-23, the user's second test: the copy started after a dash, and three accepted words
    /// of it switched the check off.
    func testALoopThroughClausesJoinedByDashesIsStopped() {
        let policy = CompletionContentPolicy.self
        let first = "I’m going to try the new version and see if it works better - I will autocomplete all the suggestions: "
        let looped = first + "The new version seems to work better - "
        XCTAssertEqual(policy.rejection(for: "I'm going to try the", precedingText: looped), .copiesPrecedingText)
        XCTAssertEqual(policy.rejection(for: "try the new version", precedingText: looped + "I'm going to "), .copiesPrecedingText)
        // The text already holds two rounds of it.
        XCTAssertEqual(
            policy.rejection(for: "new version seems to work", precedingText: looped + looped + "The "), .copiesPrecedingText
        )
        XCTAssertNil(policy.rejection(for: "7 words and then some", precedingText: "I use 4-7 words and then some. You use 4-"))
        // Behind a filler word.
        XCTAssertEqual(policy.rejection(for: " I'm going to try the new", precedingText: first + "[1]"), .copiesPrecedingText)
    }

    func testSentencesThatOnlyResembleAnEarlierOneAreKept() {
        let policy = CompletionContentPolicy.self
        XCTAssertNil(
            policy.rejection(for: "and tell me when the update", precedingText: "Merge PR 5 and tell me when the update is ready. Merge PR 6 "),
            "the user already wrote something else, so the rest is a pattern and not a copy"
        )
        XCTAssertNil(policy.rejection(for: " I want you to stop", precedingText: "I want you to fix it."), "a new ending")
        XCTAssertNil(
            policy.rejection(
                for: "The main thing is the timeline.",
                precedingText: "Thanks for the draft. The main thing is the timeline. We ship in May.\nThanks for the draft. "
            ),
            "the text is already being written out a second time"
        )
        XCTAssertNil(policy.rejection(for: "Thanks for the", precedingText: "Thanks for the draft. "), "three words are ordinary phrasing")
    }

    /// The refusal phrases matched inside longer words and inside "I can't help but…".
    func testRefusalPhrasesMatchWholePhrasesOnly() {
        for prose in [" as an airline pilot for ten years", "works as an aid worker", "I can't help but smile", "I cannot help it",
                      "as an AI company", "as an AI-powered tool", "as an AI assistant for sales",
                      "I can't help with the move on Saturday", "I cannot help this weekend"] {
            XCTAssertNil(CompletionContentPolicy.rejection(for: prose, precedingText: "He said"), prose)
        }
        for refusal in [" as an AI model", "As an AI, I", "I can't help with that", "Sorry, I cannot help"] {
            XCTAssertEqual(CompletionContentPolicy.rejection(for: refusal, precedingText: "He said"), .scaffolding, refusal)
        }
    }

    /// Live 2026-12-23: after " - " the ghost showed "I'", then the copy it belonged to was withdrawn.
    func testAWordStillBeingWrittenWaitsWhileItMayBecomeACopy() {
        let text = "I'm going to try the new version. Let me see - "
        let request = GhostypeTestFixtures.suggestionRequest(prefixText: text, precedingText: text)
        for partial in ["I", "I'", "I'm", "I'm go", "I'm going to try"] {
            XCTAssertTrue(CompletionContentPolicy.mayRestartSentence(partial, for: request), partial)
        }
        for partial in ["I'll", "I'm gone", "I ", "if"] {
            XCTAssertFalse(CompletionContentPolicy.mayRestartSentence(partial, for: request), partial)
        }
    }
}

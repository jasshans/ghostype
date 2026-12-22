import XCTest
@testable import Ghostype

/// Exercises the append-path proof independently of AX timing and inference speed.
final class TypingPredictionCandidateTests: XCTestCase {
    func testBufferedBackendRestartsWithoutWaitingForAnUnseenPrediction() {
        let source = snapshot("I'll send ")
        var candidate = TypingPredictionCandidate(
            context: FocusedInputContext(snapshot: source, generation: 1), requiresInitialPrediction: true
        )
        XCTAssertFalse(candidate.append("y", in: source, at: 1))
        XCTAssertEqual(candidate.typedText, "")
        XCTAssertNil(candidate.expiration(in: source))
        XCTAssertTrue(candidate.receive(result(""), final: false))
        XCTAssertFalse(candidate.append("y", in: source, at: 1.01))

        XCTAssertTrue(candidate.receive(result("y"), final: false))
        XCTAssertTrue(candidate.append("y", in: source, at: 1.02))
        XCTAssertTrue(candidate.append("o", in: snapshot("I'll send y"), at: 1.03))
        XCTAssertTrue(candidate.receive(result("you the report"), final: false))
        XCTAssertEqual(candidate.rebased(result("you the report"), in: snapshot("I'll send yo"), generation: 2)?.text,
                       "u the report")
    }

    func testMatchingKeysTrimOnlyAfterExactHostPublication() {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        let prediction = result("you the report tomorrow")
        XCTAssertTrue(candidate.receive(prediction, final: false))
        XCTAssertTrue(candidate.append("you ", in: source, at: 1))
        XCTAssertTrue(candidate.append("the ", in: source, at: 1.01))
        XCTAssertTrue(candidate.accepts(snapshot("I'll send you ")))
        XCTAssertNil(candidate.rebased(prediction, in: source, generation: 2))
        let rebased = candidate.rebased(prediction, in: snapshot("I'll send you the "), generation: 3)
        XCTAssertEqual(rebased?.text, "report tomorrow")
        XCTAssertEqual(rebased?.generation, 3)
    }

    func testTypingInALongDocumentSurvivesTheSlidingCaptureWindow() {
        let document = String((0..<800).map { "word\($0) " }.joined().prefix(4096))
        let source = snapshot(document)
        var candidate = candidate(source)
        XCTAssertTrue(candidate.receive(result("you the report"), final: false))
        XCTAssertTrue(candidate.append("you ", in: source, at: 1))
        let live = snapshot(String((document + "you ").suffix(4096)))
        XCTAssertTrue(candidate.accepts(live))
        XCTAssertEqual(candidate.rebased(result("you the report"), in: live, generation: 2)?.text, "the report")
    }

    func testUncoveredTypingHasOneBoundedGracePeriod() {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        XCTAssertTrue(candidate.receive(result("y"), final: false))
        XCTAssertTrue(candidate.append("y", in: source, at: 1))
        XCTAssertTrue(candidate.append("o", in: source, at: 1.1))
        XCTAssertEqual(candidate.expiration(in: snapshot("I'll send yo")), 1.1 + TypingPredictionCandidate.catchUpWindow)
        XCTAssertFalse(candidate.append("u", in: source, at: 1.26))
        XCTAssertTrue(candidate.receive(result("you the report"), final: false))
        XCTAssertNil(candidate.expiration(in: snapshot("I'll send yo")))
        XCTAssertTrue(candidate.append("u", in: snapshot("I'll send yo"), at: 1.27))
    }

    /// Before the model's first text there is nothing to fall behind: keys typed while the prompt
    /// is read fold into the running request, and the grace period starts when text arrives behind them.
    func testTypingBeforeTheFirstTokensKeepsTheRequest() {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        XCTAssertTrue(candidate.append("y", in: source, at: 1))
        XCTAssertTrue(candidate.append("o", in: source, at: 1.3))
        XCTAssertNil(candidate.expiration(in: snapshot("I'll send yo")))
        XCTAssertTrue(candidate.receive(result("y"), final: false))
        XCTAssertEqual(candidate.expiration(in: snapshot("I'll send yo")), 1.3 + TypingPredictionCandidate.catchUpWindow)
    }

    func testCoveredTypingWaitsOnlyForHostPublication() throws {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        XCTAssertTrue(candidate.receive(result("you the report"), final: false))
        XCTAssertTrue(candidate.append("y", in: source, at: 1))

        // The model already covers "y", so the only open question is whether AX publishes it.
        let deadline = try XCTUnwrap(candidate.expiration(in: source))
        XCTAssertEqual(deadline, 1 + TypingPredictionCandidate.publicationWindow, accuracy: 0.0001)
        XCTAssertFalse(candidate.isPublished(in: source))
        XCTAssertTrue(candidate.isPublished(in: snapshot("I'll send y")))
        XCTAssertNil(candidate.expiration(in: snapshot("I'll send y")))
    }

    func testResultsFromAnotherGenerationAreNeitherStoredNorRebased() {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        let foreign = SuggestionResult(generation: 2, rawText: "you", text: "you", latency: 0.1)
        XCTAssertFalse(candidate.receive(foreign, final: false))
        XCTAssertNil(candidate.latestResult)
        XCTAssertNil(candidate.rebased(foreign, in: source, generation: 3))
    }

    func testDivergenceAndFinalOutputBehindTypingCannotBeReused() {
        let source = snapshot("I'll send ")
        var candidate = candidate(source)
        XCTAssertTrue(candidate.append("y", in: source, at: 1))
        XCTAssertFalse(candidate.receive(result("everyone a copy"), final: false))
        XCTAssertFalse(candidate.receive(result(""), final: true))
        XCTAssertTrue(candidate.receive(result("you the report"), final: false))
        XCTAssertFalse(candidate.append("e", in: snapshot("I'll send y"), at: 1.01))
    }

    func testUnicodeUsesCharacterTrimmingAndUTF16CaretOffsets() {
        let source = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Send ", selection: NSRange(location: 100, length: 0))
        var candidate = candidate(source)
        let prediction = result("🐹 café tomorrow")
        XCTAssertTrue(candidate.receive(prediction, final: false))
        XCTAssertTrue(candidate.append("🐹 ", in: source, at: 1))
        let published = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Send 🐹 ", selection: NSRange(location: 103, length: 0))
        XCTAssertEqual(candidate.rebased(prediction, in: published, generation: 2)?.text, "café tomorrow")
        XCTAssertFalse(candidate.accepts(GhostypeTestFixtures.focusedInputSnapshot(
            precedingText: "Send 🐹 ", selection: NSRange(location: 102, length: 0))))
    }

    func testChangedFieldsSelectionSuffixAndUnobservedEditsFailClosed() {
        let source = snapshot("Hello ")
        let candidate = candidate(source)
        for changed in [
            GhostypeTestFixtures.focusedInputSnapshot(elementIdentifier: "other", precedingText: "Hello "),
            GhostypeTestFixtures.focusedInputSnapshot(processIdentifier: 456, precedingText: "Hello "),
            GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hello ", focusChangeSequence: 2),
            GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hello ", trailingText: "edited"),
            GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hello ", selection: NSRange(location: 6, length: 1)),
            GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hello ", isSecure: true),
            snapshot("Hello x"), snapshot("Hell")
        ] {
            XCTAssertFalse(candidate.accepts(changed))
        }
    }

    func testControlKeysAndUnboundedTypingAreRejected() {
        let source = snapshot("Hello ")
        var candidate = candidate(source)
        for characters in ["", "\u{08}", "\n", "\t", String(repeating: "a", count: 65)] {
            XCTAssertFalse(candidate.append(characters, in: source, at: 1))
        }
        XCTAssertFalse(candidate.append("a", in: source, at: .infinity))
    }

    func testOldPartialsCannotRollBackTheCandidateOrOverwriteAFinal() {
        let source = snapshot("Hello ")
        var candidate = candidate(source)
        XCTAssertTrue(candidate.receive(result("world again"), final: false))
        XCTAssertTrue(candidate.receive(result("world"), final: false))
        XCTAssertEqual(candidate.latestResult?.text, "world again")
        XCTAssertTrue(candidate.receive(result("world again tomorrow"), final: true))
        XCTAssertFalse(candidate.receive(result("world again tomorrow morning"), final: false))
        XCTAssertFalse(candidate.append("everyone", in: source, at: 1))
    }

    private func snapshot(_ text: String) -> FocusedInputSnapshot {
        GhostypeTestFixtures.focusedInputSnapshot(precedingText: text)
    }

    private func candidate(_ source: FocusedInputSnapshot) -> TypingPredictionCandidate {
        TypingPredictionCandidate(context: FocusedInputContext(snapshot: source, generation: 1))
    }

    private func result(_ text: String) -> SuggestionResult {
        SuggestionResult(generation: 1, rawText: text, text: text, latency: 0.1)
    }
}

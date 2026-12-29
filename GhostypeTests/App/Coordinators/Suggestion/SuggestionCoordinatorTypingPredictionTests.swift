import Foundation
import XCTest
@testable import Ghostype

/// Replays typing against a deliberately suspended engine. Late callbacks ignore cancellation,
/// proving that work identity and publication checks protect insertion even with a slow backend.
@MainActor
final class SuggestionCoordinatorTypingPredictionTests: XCTestCase {
    func testFailedInlineAdvanceWaitsForPublishedTextInsteadOfUsingSessionStartCaret() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, streaming: true)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.finish("you the report")
        await waitUntil { rig.interactionState.activeSession != nil }
        let shownBeforeTyping = rig.overlayController.shownTexts.count

        type("y", in: rig)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "ou the report")
        XCTAssertFalse(rig.overlayController.state.isVisible)
        XCTAssertEqual(rig.overlayController.shownTexts.count, shownBeforeTyping,
                       "No remaining tail may be painted at the old pre-typing caret")

        rig.coordinator.reconcileActiveSession(with: rig.focusProvider.snapshot)
        XCTAssertFalse(rig.overlayController.state.isVisible,
                       "A refresh with unpublished text must not restore the stale caret")

        publish("I'll send y", in: rig)
        await waitUntil { rig.overlayController.state.isVisible }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "ou the report")
    }

    func testHiddenCandidateSurvivesMatchingKeysWithoutAnotherRequest() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the report tomorrow")
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty, "Streaming off still collects a hidden candidate")

        type("you ", in: rig)
        publish("I'll send you ", in: rig)
        type("the ", in: rig)
        publish("I'll send you the ", in: rig)
        engine.finish("you the report tomorrow")
        await waitUntil { rig.interactionState.activeSession != nil }

        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "report tomorrow")
        XCTAssertEqual(engine.requests.count, 1)
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.first?.trimmingCharacters(in: .whitespaces), "report")
    }

    func testLlamaTypingAheadOfFirstTokenCanCatchUpWithoutRestarting() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        let workID = rig.coordinator.currentWorkID
        type("y", in: rig)
        publish("I'll send y", in: rig)
        engine.emit("you the report")
        engine.finish("you the report")
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.coordinator.currentWorkID, workID)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "ou the report")
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testAppleTypingBeforeFirstTokenRetiresWorkImmediatelyAndRejectsItsLateResult() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        let workID = rig.coordinator.currentWorkID
        type("you ", in: rig)
        // Assert the synchronous state change, rather than relying on a wall-clock timeout.
        XCTAssertNotEqual(rig.coordinator.currentWorkID, workID)
        XCTAssertNil(rig.coordinator.typingPrediction)
        publish("I'll send you ", in: rig)
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests[1].prefixText, "I'll send you ")
        engine.emit("you the obsolete report", request: 0)
        engine.finish("you the obsolete report", request: 0)
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)
        engine.finish("the current report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the current report")
    }

    func testDivergentTypingRestartsAndOldCallbacksCannotResurrectTheCandidate() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the report")
        type("everyone ", in: rig)
        publish("I'll send everyone ", in: rig)
        await waitUntil { engine.requests.count == 2 }
        engine.emit("you the report tomorrow", request: 0)
        engine.finish("you the report tomorrow", request: 0)
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)
        engine.finish("a copy", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "a copy")
        XCTAssertEqual(engine.requests[1].prefixText, "I'll send everyone ")
    }

    func testFinalAnswerWaitsForExactAXPublication() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the report")
        type("you ", in: rig)
        engine.finish("you the report")
        await waitUntil { rig.coordinator.typingPrediction?.isFinal == true }
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())

        publish("I'll send you ", in: rig)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the report")
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testFinalBufferedDuringPauseStillSurvivesAnotherMatchingKey() async {
        let engine = ControlledTypingEngine()
        // Since mid-word suggestions stopped waiting for a typing pause (`presentationDelay` is zero
        // with "Suggest while typing a word" on), a final that covers the typed letters is shown at
        // once instead of buffered. The invariant is the same: the next matching key types through
        // that answer rather than discarding it for a new request.
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you")
        type("y", in: rig)
        publish("I'll send y", in: rig)
        engine.finish("you the report")
        await waitUntil { rig.interactionState.activeSession?.remainingText == "ou the report" }
        type("o", in: rig)
        publish("I'll send yo", in: rig)
        await waitUntil { rig.interactionState.activeSession?.remainingText == "u the report" }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "u the report")
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testUnfinishedPredictionCannotStarveLatestText() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        type("you ", in: rig)
        publish("I'll send you ", in: rig)
        await waitUntil(timeout: 1) { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests[1].prefixText, "I'll send you ")
        engine.finish("you the obsolete version", request: 0)
        engine.finish("the report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the report")
    }

    func testVisibleStreamKeepsGrowingThroughMatchingTypingButStopsOnTab() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, streaming: true)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the ")
        await waitUntil { rig.interactionState.activeSession != nil }
        let workID = rig.coordinator.currentWorkID
        type("you ", in: rig)
        publish("I'll send you ", in: rig)
        engine.emit("you the report tomorrow ")
        await waitUntil { rig.interactionState.activeSession?.remainingText.contains("report") == true }
        XCTAssertEqual(rig.coordinator.currentWorkID, workID)
        XCTAssertFalse(rig.interactionState.activeSession?.remainingText.hasPrefix("you") == true)
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertNotEqual(rig.coordinator.currentWorkID, workID)
        let acceptedTail = rig.interactionState.activeSession?.remainingText
        engine.finish("you the report tomorrow morning")
        await Task.yield()
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, acceptedTail)
        XCTAssertEqual(rig.inserter.insertedChunks.first?.trimmingCharacters(in: .whitespaces), "the")
    }

    func testTypingThroughEntirePartialKeepsUnfinishedContinuationHiddenUntilItArrives() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, streaming: true)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you ")
        await waitUntil { rig.interactionState.activeSession != nil }
        type("you ", in: rig)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.inputMonitor.shouldConsumeAcceptKeyProvider())
        publish("I'll send you ", in: rig)
        engine.finish("you the report")
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the report")
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testAnotherFocusSequenceCannotReceiveSameTextCandidate() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        publish("I'll send ", sequence: 2, in: rig)
        await waitUntil { engine.requests.count == 2 }
        engine.finish("you the wrong report", request: 0)
        engine.finish("a letter", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "a letter")
    }

    func testFullyTypedFinalPredictionRequestsTheNextWords() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you ")
        type("you ", in: rig)
        publish("I'll send you ", in: rig)
        engine.finish("you ")
        await waitUntil { engine.requests.count == 2 }
        engine.finish("the report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the report")
        XCTAssertEqual(engine.requests[1].prefixText, "I'll send you ")
    }

    func testTypingAllButAPredictionsTrailingSpaceRequestsTheNextWords() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you ")
        type("you", in: rig)
        publish("I'll send you", in: rig)
        engine.finish("you ")
        // Only the answer's trailing space is left. Presenting it would be an invisible "ready"
        // suggestion with no request left to replace it until the next key.
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests.map(\.prefixText), ["I'll send ", "I'll send you"])
        XCTAssertNil(rig.interactionState.activeSession)
        engine.finish(" the report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " the report")
    }

    func testRebasedPredictionThatRepeatsTheTextAfterTheCaretRequestsAgain() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, trailingText: "the report tomorrow")
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the report tomorrow")
        type("you ", in: rig)
        publish("I'll send you ", trailingText: "the report tomorrow", in: rig)
        engine.finish("you the report tomorrow")
        // The remaining words already follow the caret. A fresh request here would be filtered,
        // so the rebased answer must not offer them either.
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests.map(\.prefixText), ["I'll send ", "I'll send you "])
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)
    }

    func testRebasedPredictionWaitsForAWordBoundaryWhenWithinWordSuggestionsAreOff() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, suggestWithinWords: false)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the report")
        type("yo", in: rig)
        publish("I'll send yo", in: rig)
        engine.finish("you the report")
        await waitUntil { rig.coordinator.typingPrediction == nil && rig.coordinator.state == .idle }
        XCTAssertNil(rig.interactionState.activeSession, "A new offer must wait until the word is finished")
        XCTAssertTrue(rig.overlayController.shownTexts.isEmpty)
        XCTAssertEqual(engine.requests.count, 1, "The preference also declines a replacement request mid-word")
    }

    func testSwitchingFieldsDuringGenerationDoesNotPredictInTheNewField() async {
        let engine = ControlledTypingEngine()
        let rig = makeCoordinatorRig(snapshot: GhostypeTestFixtures.focusedInputSnapshot(precedingText: "I'll send "),
            settingsSnapshot: GhostypeTestFixtures.settingsSnapshot(selectedEngine: .appleIntelligence,
                debounceMilliseconds: 1),
            generationEngine: engine)
        rig.coordinator.symSpellCorrector.loadForTesting(contents: "receive 100\n")
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        XCTAssertNotNil(rig.coordinator.typingPrediction)

        // Clicking into another field mid-generation is passive focus: its old typo was never
        // typed in this session and must not be replaced, or even trigger a new request.
        publish(GhostypeTestFixtures.focusedInputSnapshot(elementIdentifier: "other-field",
            precedingText: "Please recieve ", focusChangeSequence: 2), in: rig)
        try? await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertTrue(rig.inserter.replacements.isEmpty)
        XCTAssertEqual(engine.requests.count, 1)
    }

    func testIdentityChangeAroundTheSameWritingStillResumesThePrediction() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        // A title update (an unread badge, say) changes the session identity, not the writing.
        publish(GhostypeTestFixtures.focusedInputSnapshot(precedingText: "I'll send ", focusChangeSequence: 2,
                                                         windowTitle: "Inbox (3)"), in: rig)
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests.map(\.prefixText), ["I'll send ", "I'll send "])
    }

    func testDismissalAndEmojiCaptureCancelHiddenPrediction() async {
        for emojiCapture in [false, true] {
            let engine = ControlledTypingEngine()
            let rig = makeRig(engine)
            defer { rig.coordinator.stop(); engine.finishAll() }
            rig.coordinator.schedulePrediction()
            await waitUntil { engine.requests.count == 1 }
            if emojiCapture { rig.coordinator.emojiInputObserver = { _ in true } }
            _ = rig.coordinator.handleInputEvent(GhostypeTestFixtures.inputEvent(
                kind: emojiCapture ? .textMutation : .dismissal, characters: emojiCapture ? ":" : ""))
            XCTAssertNil(rig.coordinator.typingPrediction)
            engine.finish("you the report")
            await Task.yield()
            XCTAssertNil(rig.interactionState.activeSession)
        }
    }

    func testEndpointDoesNotEnableBackgroundCollectionOrRetainRequestsAcrossKeys() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, engineKind: .openAICompatible)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        XCTAssertNil(rig.coordinator.typingPrediction)
        XCTAssertFalse(engine.hasPartialCallback(request: 0))
        let workID = rig.coordinator.currentWorkID
        type("you ", in: rig)
        XCTAssertNotEqual(rig.coordinator.currentWorkID, workID)
    }

    func testDisabledPredictionRestartsOnTypingWithoutChangingStreamingPreference() async {
        for streaming in [false, true] {
            let engine = ControlledTypingEngine()
            let rig = makeRig(engine, streaming: streaming, predictAhead: false)
            defer { rig.coordinator.stop(); engine.finishAll() }
            rig.coordinator.schedulePrediction()
            await waitUntil { engine.requests.count == 1 }
            XCTAssertNil(rig.coordinator.typingPrediction)
            XCTAssertEqual(engine.hasPartialCallback(request: 0), streaming)
            let workID = rig.coordinator.currentWorkID
            type("you ", in: rig)
            publish("I'll send you ", in: rig)
            XCTAssertNotEqual(rig.coordinator.currentWorkID, workID)
            await waitUntil { engine.requests.count == 2 }
            engine.finish("you the obsolete report", request: 0)
            engine.finish("the current report", request: 1)
            await waitUntil { rig.interactionState.activeSession != nil }
            XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "the current report")
        }
    }

    func testTurningPredictionOffDiscardsAnInFlightCandidateAndRejectsLateDelivery() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.emit("you the old report")
        XCTAssertNotNil(rig.coordinator.typingPrediction)

        rig.coordinator.handleSuggestionSettingsChange(GhostypeTestFixtures.settingsSnapshot(
            selectedEngine: .appleIntelligence, debounceMilliseconds: 1, predictAheadWhileTyping: false))
        XCTAssertNil(rig.coordinator.typingPrediction)
        await waitUntil { engine.requests.count == 2 }
        XCTAssertFalse(engine.hasPartialCallback(request: 1))
        engine.emit("you the old report tomorrow", request: 0)
        engine.finish("you the old report tomorrow", request: 0)
        engine.finish("everyone the updated report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, "everyone the updated report")
    }

    // MARK: - Requests started on the key, before the host publishes it

    /// The everyday path: the first key starts a speculative request, and typing on along its answer
    /// must keep that one request running once the host has published the first key.
    func testMatchingKeyAfterAPublishedSpeculationKeepsTheSameRequest() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, streaming: true, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        type("y", in: rig)
        await waitUntil { engine.requests.count == 1 }
        XCTAssertEqual(engine.requests[0].prefixText, "I'll send y")
        publish("I'll send y", in: rig)
        await waitUntil { rig.coordinator.typingPrediction != nil }
        engine.emit("ou the")
        await waitUntil { rig.overlayController.state.isVisible }

        type("o", in: rig)
        publish("I'll send yo", in: rig)
        engine.finish("ou the report")
        await waitUntil { rig.interactionState.activeSession?.remainingText == "u the report" }
        XCTAssertEqual(engine.requests.count, 1)
    }

    /// Chromium publishes a typed space as U+00A0 and rewrites it as a plain space on the next key.
    func testNonBreakingSpacePublicationDoesNotDefeatSpeculation() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, predictAhead: false, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        publish("I'll send", in: rig)
        type(" ", in: rig)
        await waitUntil { engine.requests.count == 1 }
        publish("I'll send\u{A0}", in: rig)
        await waitUntil { rig.coordinator.isSpeculationPublished }

        type("y", in: rig)
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests[1].prefixText, "I'll send y")
        publish("I'll send y", in: rig)
        await waitUntil { rig.coordinator.isSpeculationPublished }
        engine.finish("ou the report", request: 1)
        await waitUntil { rig.interactionState.activeSession != nil }
        XCTAssertEqual(engine.requests.count, 2)
    }

    /// Words that stream in before the host publishes the key must not end the stream.
    func testStreamContinuesWhenItsFirstWordsBeatThePublication() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, streaming: true, predictAhead: false, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        type("y", in: rig)
        await waitUntil { engine.requests.count == 1 }
        engine.emit("ou")
        await Task.yield()
        publish("I'll send y", in: rig)
        await waitUntil { rig.coordinator.isSpeculationPublished }
        engine.emit("ou the report")
        await waitUntil { rig.overlayController.state.isVisible }
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText.hasPrefix("ou"), true)
    }

    /// Autocorrect can rewrite the text after the host published it as typed. Nothing would deliver
    /// an answer held at that point, so the new text needs its own request.
    func testTextRewrittenAfterPublicationIsRequestedAgain() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, predictAhead: false, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        type("y", in: rig)
        await waitUntil { engine.requests.count == 1 }
        publish("I'll send y", in: rig)
        await waitUntil { rig.coordinator.isSpeculationPublished }
        publish("I’ll send Y", in: rig)
        engine.finish("ou the report")
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests[1].prefixText, "I’ll send Y")
        XCTAssertNil(rig.coordinator.heldSpeculativeResult)
    }

    /// The prefetch for the words after the ghost runs on the same engine as the visible request.
    func testANewRequestCancelsThePrefetchAndDropsItsText() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.finish("you it")
        await waitUntil { rig.interactionState.activeSession != nil }
        type("y", in: rig)
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(rig.coordinator.continuationPrefetchTask?.isCancelled, false)

        type("x", in: rig)
        await waitUntil { engine.requests.count == 3 }
        XCTAssertEqual(rig.coordinator.continuationPrefetchTask?.isCancelled, true)
        let prefetched = engine.requests[1].context
        engine.finish(" on Mon", request: 1)
        await rig.coordinator.continuationPrefetchTask?.value
        XCTAssertNil(rig.coordinator.suggestionAnchorCache.remainder(
            identityKey: prefetched.suggestionSessionIdentityKey, precedingText: prefetched.precedingText))
    }

    /// The ghost after this one is requested at the first Tab, so the last Tab finds it ready.
    func testTabbingThroughAGhostPreparesTheNextOne() async {
        let engine = ControlledTypingEngine()
        let rig = makeRig(engine, engineKind: .llamaOpenSource)
        defer { rig.coordinator.stop(); engine.finishAll() }
        rig.coordinator.schedulePrediction()
        await waitUntil { engine.requests.count == 1 }
        engine.finish("you the")
        await waitUntil { rig.interactionState.activeSession != nil }

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        await waitUntil { engine.requests.count == 2 }
        XCTAssertEqual(engine.requests[1].context.precedingText, "I'll send you the")
        engine.finish(" report today", request: 1)
        await rig.coordinator.continuationPrefetchTask?.value
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " the")

        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertNil(rig.coordinator.pendingSpeculativeContext)
        // One more Tab before the host shows the last word: it takes the first word of the next ghost.
        XCTAssertTrue(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertEqual(rig.inserter.insertedChunks.joined(), "you the")
        publish("I'll send you the", in: rig)
        await waitUntil { rig.inserter.insertedChunks.count == 3 }
        XCTAssertEqual(rig.inserter.insertedChunks.joined(), "you the report")
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " today")
        XCTAssertFalse(engine.requests.dropFirst(2).contains { $0.context.precedingText == "I'll send you the" })
    }

    private func makeRig(_ engine: ControlledTypingEngine, streaming: Bool = false, predictAhead: Bool = true,
                         engineKind: SuggestionEngineKind = .appleIntelligence, trailingText: String = "",
                         suggestWithinWords: Bool = true) -> CoordinatorRig {
        makeCoordinatorRig(snapshot: GhostypeTestFixtures.focusedInputSnapshot(precedingText: "I'll send ",
                                                                            trailingText: trailingText),
            settingsSnapshot: GhostypeTestFixtures.settingsSnapshot(selectedEngine: engineKind,
                debounceMilliseconds: 1, suggestWithinWords: suggestWithinWords,
                streamSuggestionsWhileGenerating: streaming, predictAheadWhileTyping: predictAhead),
            generationEngine: engine)
    }

    private func publish(_ raw: FocusedInputSnapshot, in rig: CoordinatorRig) {
        let snapshot = FocusSnapshot(applicationName: raw.applicationName, bundleIdentifier: raw.bundleIdentifier,
                                     capability: .supported, context: raw)
        rig.focusProvider.snapshot = snapshot
        rig.focusProvider.snapshotSubject.send(snapshot)
    }

    private func type(_ text: String, in rig: CoordinatorRig) {
        _ = rig.coordinator.handleInputEvent(GhostypeTestFixtures.inputEvent(kind: .textMutation, characters: text))
    }

    private func publish(_ text: String, trailingText: String = "", sequence: UInt64 = 1, in rig: CoordinatorRig) {
        publish(GhostypeTestFixtures.focusedInputSnapshot(precedingText: text, trailingText: trailingText,
                                                         focusChangeSequence: sequence), in: rig)
    }
}

/// Test-owned single calls deliberately remain resumable after cancellation to exercise stale delivery.
@MainActor
private final class ControlledTypingEngine: SuggestionGenerating {
    private(set) var requests: [SuggestionRequest] = []
    private var callbacks: [Int: @MainActor (SuggestionResult) -> Void] = [:]
    private var continuations: [Int: CheckedContinuation<SuggestionResult, Never>] = [:]

    func generateSuggestion(for request: SuggestionRequest) async throws -> SuggestionResult {
        try await generateSuggestion(for: request, onPartial: nil)
    }

    func generateSuggestion(for request: SuggestionRequest,
                            onPartial: (@MainActor (SuggestionResult) -> Void)?) async throws -> SuggestionResult {
        let index = requests.count
        requests.append(request)
        callbacks[index] = onPartial
        return await withCheckedContinuation { continuations[index] = $0 }
    }

    func emit(_ text: String, request index: Int = 0) {
        callbacks[index]?(result(text, request: index))
    }

    func finish(_ text: String, request index: Int = 0) {
        guard let continuation = continuations.removeValue(forKey: index) else { return }
        continuation.resume(returning: result(text, request: index))
    }

    func finishAll() {
        for index in Array(continuations.keys) { finish("", request: index) }
    }

    func hasPartialCallback(request index: Int) -> Bool { callbacks[index] != nil }

    private func result(_ text: String, request index: Int) -> SuggestionResult {
        SuggestionResult(generation: requests[index].generation, rawText: text, text: text, latency: 0.1)
    }

    func resetCachedGenerationContext() async {}
}

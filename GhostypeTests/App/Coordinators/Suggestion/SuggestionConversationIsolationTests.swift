import XCTest
@testable import Ghostype

/// Replays two chats with the same composer, draft and caret through the real coordinator.
/// Identical text is not identical context: every path that could carry a suggestion across a
/// conversation switch (visible tail, anchor cache, late result, streamed partial, speculative
/// exemption, screen context) must retire it on the navigation signal alone.
@MainActor
final class SuggestionConversationIsolationTests: XCTestCase {
    func test_navigationImmediatelyRetiresVisibleSuggestionAndCachedTail() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        let oldContext = rig.interactionState.currentContext!

        publish(GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2), in: rig)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertFalse(rig.coordinator.acceptCurrentSuggestion())
        XCTAssertTrue(rig.inserter.insertedChunks.isEmpty)
        XCTAssertNil(rig.coordinator.suggestionAnchorCache.remainder(
            identityKey: oldContext.suggestionSessionIdentityKey, precedingText: oldContext.precedingText
        ))
    }

    func test_lateResultWithIdenticalDraftIsDroppedAfterNavigation() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        let source = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        // Deliberately skip the publisher: apply must defend itself on its fresh snapshot alone.
        setSnapshot(GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2), in: rig)
        await rig.coordinator.apply(result: SuggestionResult(
            generation: source.generation, rawText: " old chat", text: " old chat", latency: 0.01
        ), workID: rig.coordinator.currentWorkID)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    func test_speculativeTextMatchCannotOverrideConversationMismatch() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        let source = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        rig.coordinator.pendingSpeculativeContext = source
        setSnapshot(GhostypeTestFixtures.focusedInputSnapshot(windowTitle: "Different conversation"), in: rig)
        await rig.coordinator.apply(result: SuggestionResult(
            generation: source.generation, rawText: " old chat", text: " old chat", latency: 0.01
        ), workID: rig.coordinator.currentWorkID)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    func test_streamedResultWithIdenticalDraftIsDroppedAfterNavigation() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        let source = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        setSnapshot(GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2), in: rig)
        rig.coordinator.queueStreamedPartial(SuggestionResult(
            generation: source.generation, rawText: " world", text: " world", latency: 0.01
        ), workID: rig.coordinator.currentWorkID)
        // The partial was accepted into the coalescing queue; wait for its real main-queue drain.
        XCTAssertTrue(rig.coordinator.suggestionStreamingState.isDrainScheduled)
        await waitUntil { !rig.coordinator.suggestionStreamingState.isDrainScheduled }
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertNil(rig.interactionState.activeSession)
    }

    func test_cacheCannotRestorePriorConversationWithoutFocusCallback() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        let source = rig.interactionState.materializeContext(from: rig.focusProvider.snapshot.context!)
        rig.coordinator.suggestionAnchorCache.record(
            identityKey: source.suggestionSessionIdentityKey, precedingText: source.precedingText, fullText: " old chat"
        )
        setSnapshot(GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2), in: rig)
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        XCTAssertEqual(rig.engine.requests.count, 1)
        XCTAssertEqual(rig.interactionState.activeSession?.remainingText, " world")
    }

    func test_expiringScreenContextRetiresConditionedPrediction() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        rig.visualContext.onStateChange?(.ready, "Previous conversation")
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        let workID = rig.coordinator.currentWorkID
        rig.visualContext.onStateChange?(.unavailable("Expired"), nil)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertNil(rig.interactionState.activeSession)
        XCTAssertNotEqual(rig.coordinator.currentWorkID, workID)
    }

    func test_changedScreenTextReplacesVisiblePredictionEvenWhenHostIdentityIsUnchanged() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
        XCTAssertNil(rig.interactionState.activeSession)
        await waitUntil { rig.engine.requests.count == 2 && rig.coordinator.overlayState.isVisible }
    }

    /// The field's first capture only adds context: hiding the still-correct suggestion made every
    /// new field start twice. A later change of screen content still replaces it.
    func test_firstScreenCaptureKeepsVisiblePredictionButLaterChangeReplacesIt() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        let identity = rig.focusProvider.snapshot.context!.identity

        rig.visualContext.onStateChange?(.ready, "First capture")
        rig.visualContext.onInjectedContextReady?(identity)
        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertNotNil(rig.interactionState.activeSession)
        await waitUntil("The first capture is read ahead too") { !rig.engine.prewarmedRequests.isEmpty }

        rig.visualContext.onStateChange?(.ready, "Another conversation")
        rig.visualContext.onInjectedContextReady?(identity)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
    }

    /// The page just left is read a moment after the next field was prepared. The model takes it in then,
    /// not at the first letter, and a suggestion that is already up stays.
    func test_aPageReadAfterTheSwitchIsPreparedBeforeTyping() async {
        let rig = makeCoordinatorRig()
        defer { rig.coordinator.stop() }
        rig.coordinator.handleRecentWindowRemembered()
        await waitUntil("The page is read ahead") { rig.engine.prewarmedRequests.count == 1 }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        rig.coordinator.handleRecentWindowRemembered()
        await waitUntil("Read ahead behind the suggestion") { rig.engine.prewarmedRequests.count >= 2 }
        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
    }

    /// A reply arriving while a suggestion is up used to blank it. The same draft keeps it; another
    /// draft in a host that reports nothing else about the switch still retires it.
    func test_changedScreenTextKeepsSuggestionForTheSameLongDraft() async {
        let draft = "Thanks for the update, I will"
        let rig = makeCoordinatorRig(snapshot: GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft))
        defer { rig.coordinator.stop() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        let identity = rig.focusProvider.snapshot.context!.identity
        rig.visualContext.onInjectedContextReady?(identity)
        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertNotNil(rig.interactionState.activeSession)
        await waitUntil { !rig.engine.prewarmedRequests.isEmpty }

        setSnapshot(GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Can you send me the"), in: rig)
        rig.visualContext.onInjectedContextReady?(identity)
        XCTAssertFalse(rig.coordinator.overlayState.isVisible)
    }

    /// Clicking into an empty composer loads its screen text before the first letter.
    func test_screenTextOfAnEmptyFieldIsPreloaded() async {
        let rig = makeCoordinatorRig(snapshot: GhostypeTestFixtures.focusedInputSnapshot(precedingText: ""))
        defer { rig.coordinator.stop() }
        rig.visualContext.excerptValue = "Are you coming on Friday?"
        rig.visualContext.onStateChange?(.ready, "Are you coming on Friday?")
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        await waitUntil { !rig.engine.prewarmedRequests.isEmpty }
        XCTAssertTrue(rig.engine.prewarmedRequests[0].prompt.contains("Are you coming on Friday?"))
        XCTAssertTrue(rig.engine.requests.isEmpty)

        // An answer still being written beside it changes the screen every few seconds.
        rig.visualContext.excerptValue = "Are you coming on Friday? We leave at"
        rig.visualContext.onStateChange?(.ready, "Are you coming on Friday? We leave at")
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(rig.engine.prewarmedRequests.count, 1)
    }

    /// Loading a changed prompt stops the running answer, and its first words would count as all of it.
    func test_changedScreenTextDoesNotInterruptASuggestionStillBeingWritten() async {
        let rig = makeCoordinatorRig(snapshot: GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Thanks for the update, I will"))
        defer { rig.coordinator.stop() }
        rig.coordinator.schedulePrediction()
        await waitUntil { rig.coordinator.overlayState.isVisible }
        rig.coordinator.state = .generating
        rig.visualContext.onInjectedContextReady?(rig.focusProvider.snapshot.context!.identity)
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertTrue(rig.coordinator.overlayState.isVisible)
        XCTAssertTrue(rig.engine.prewarmedRequests.isEmpty)
    }

    private func publish(_ snapshot: FocusedInputSnapshot, in rig: CoordinatorRig) {
        setSnapshot(snapshot, in: rig)
        rig.focusProvider.snapshotSubject.send(rig.focusProvider.snapshot)
    }

    private func setSnapshot(_ snapshot: FocusedInputSnapshot, in rig: CoordinatorRig) {
        rig.focusProvider.snapshot = FocusSnapshot(
            applicationName: snapshot.applicationName, bundleIdentifier: snapshot.bundleIdentifier,
            capability: .supported, context: snapshot
        )
    }
}

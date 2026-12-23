import XCTest
@testable import Ghostype

/// Exercises the field-scoped state machine with no real screenshot or TCC permission access.
@MainActor
final class VisualContextCoordinatorTests: XCTestCase {
    func test_refreshUsesLatestFieldTextAndOnlyNotifiesWhenExcerptChanges() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "First draft")
        coordinator.refreshContextProvider = { live }
        var notifications = 0
        coordinator.onInjectedContextReady = { _ in notifications += 1 }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { generator.contexts.count >= 1 && coordinator.status == .ready }
        live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Updated draft")
        try await waitUntil { generator.contexts.count >= 2 }
        XCTAssertEqual(generator.contexts.last?.precedingText, "Updated draft")
        XCTAssertEqual(notifications, 1, "Identical screen text must not restart predictions every refresh")
        generator.text = "A new message arrived"
        try await waitUntil { notifications == 2 }
        XCTAssertEqual(coordinator.latestExcerpt, generator.text)
    }

    /// Leaving a chat hands over its screen text and the last message, although sending emptied the field.
    func test_reportsTheConversationTheWriterLeft() async throws {
        let generator = StubVisualContextGenerator()
        generator.text = "Ana asks when we meet on Friday"
        let coordinator = makeCoordinator(generator)
        func chat(_ title: String, _ draft: String, _ focus: UInt64) -> FocusedInputSnapshot {
            GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft, focusChangeSequence: focus, windowTitle: title)
        }
        var live = chat("Ana", "", 1)
        coordinator.refreshContextProvider = { live }
        var left: [[String?]] = []
        coordinator.onConversationLeft = { left.append([$0.windowTitle, $1, $2]) }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        for draft in ["We meet at six on Friday", ""] {
            live = chat("Ana", draft, 1)
            coordinator.startSessionIfNeeded(for: live, configuration: .local)
        }
        XCTAssertEqual(left, [])
        live = chat("Mihai", "", 2)
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        XCTAssertEqual(left, [["Ana", "Ana asks when we meet on Friday", "We meet at six on Friday"]])
    }

    /// Some apps switch chats inside one field. A draft still there is the new chat's, not the old one's.
    func test_reportsAConversationThatOnlyTheScreenShowsWasLeft() async throws {
        let generator = StubVisualContextGenerator()
        generator.text = "Ana asks when we meet on Friday"
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "")
        coordinator.refreshContextProvider = { live }
        var left: [[String]] = []
        coordinator.onConversationLeft = { left.append([$1, $2]) }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hello Mihai, how are you")
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        generator.text = "Mihai wants to know your plans"
        try await waitUntil { !left.isEmpty }
        XCTAssertEqual(left, [["Ana asks when we meet on Friday", ""]])
    }

    /// New text elsewhere in the window (a reply streaming in) must not reset the prompt under the
    /// user's fingers: it re-reads up to the whole prompt, 1-2 s. It is taken up at the next pause.
    func test_newScreenTextWaitsForAPauseInTyping() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var draft = "Hi Alex, thanks for the update"
        var isTyping = true
        var checks = 0
        coordinator.refreshContextProvider = {
            checks += 1
            if isTyping { draft += " more" }
            return GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft)
        }
        var notifications = 0
        coordinator.onInjectedContextReady = { _ in notifications += 1 }
        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft), configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { notifications == 1 }
        let original = generator.text
        let captures = generator.contexts.count
        generator.text = "The assistant wrote another long answer"
        let checksBefore = checks
        try await waitUntil { checks >= checksBefore + 4 }
        XCTAssertEqual(coordinator.latestExcerpt, original)
        XCTAssertEqual(notifications, 1)
        XCTAssertEqual(generator.contexts.count, captures, "No screenshot while typing")

        isTyping = false
        try await waitUntil { notifications == 2 }
        XCTAssertEqual(coordinator.latestExcerpt, generator.text)
    }

    /// A capture that began in a pause and finishes after typing resumed waits as well.
    func test_captureFinishingAfterTypingResumedIsNotApplied() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update")
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true); generator.pending?.resume(); generator.pending = nil }
        try await waitUntil { coordinator.status == .ready }
        let original = generator.text
        generator.suspendNext = true
        try await waitUntil { generator.pending != nil }
        generator.text = "The assistant wrote another long answer"
        live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update, I")
        let reads = generator.completedCount
        generator.pending?.resume()
        generator.pending = nil
        try await waitUntil { generator.completedCount == reads + 1 }
        XCTAssertEqual(coordinator.latestExcerpt, original)
        try await waitUntil { coordinator.latestExcerpt == generator.text }
    }

    /// The hold is bounded: old screen text may not describe the prompt for as long as someone types.
    func test_longTypingWithoutAPauseStillRefreshes() async throws {
        let generator = StubVisualContextGenerator()
        var uptime: TimeInterval = 10
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true },
            refreshIntervalNanoseconds: 30_000_000, now: { uptime }
        )
        var draft = "Hi Alex, thanks for the update"
        coordinator.refreshContextProvider = {
            draft += " more"
            return GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft)
        }
        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(precedingText: draft), configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        generator.text = "The assistant wrote another long answer"
        uptime += 21
        try await waitUntil { coordinator.latestExcerpt == generator.text }
    }

    /// A field left focused must not screenshot its window every 3 s for hours. The refresh slows but
    /// never stops, and typing brings the short interval back at once.
    func test_idleFieldRefreshesLessOftenUntilTypingResumes() async throws {
        let generator = StubVisualContextGenerator()
        let interval: UInt64 = 5_000_000
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true }, refreshIntervalNanoseconds: interval
        )
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update")
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        XCTAssertEqual(coordinator.refreshDelayNanoseconds, interval)
        try await waitUntil { coordinator.refreshDelayNanoseconds == interval * 4 }
        let captures = generator.contexts.count
        try await waitUntil { generator.contexts.count >= captures + 2 }
        XCTAssertEqual(coordinator.status, .ready)

        // An unchanged snapshot is not typing.
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        XCTAssertEqual(coordinator.refreshDelayNanoseconds, interval * 4)
        live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update, I")
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        XCTAssertEqual(coordinator.refreshDelayNanoseconds, interval)
        XCTAssertNotNil(coordinator.latestExcerpt)
    }

    /// A reply that arrived during the slow stretch must reach the first suggestions of the answer.
    func test_typingAfterAnIdleStretchCapturesAtOnce() async throws {
        let generator = StubVisualContextGenerator()
        let interval: UInt64 = 40_000_000
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true }, refreshIntervalNanoseconds: interval
        )
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update")
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.refreshDelayNanoseconds == interval * 4 }

        generator.text = "A different conversation about holidays"
        // Typing goes on without a pause, which would otherwise hold the old excerpt.
        for letter in ", I think we could" where coordinator.latestExcerpt != generator.text {
            live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: live.precedingText + String(letter))
            coordinator.startSessionIfNeeded(for: live, configuration: .local)
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(coordinator.latestExcerpt, generator.text)
    }

    func test_newScreenTextKeepsTheShortRefreshInterval() async throws {
        let generator = StubVisualContextGenerator()
        let interval: UInt64 = 5_000_000
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true }, refreshIntervalNanoseconds: interval
        )
        let live = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.refreshDelayNanoseconds == interval * 4 }
        generator.text = "A different conversation about holidays"
        try await waitUntil { coordinator.latestExcerpt == generator.text }
        XCTAssertEqual(coordinator.refreshDelayNanoseconds, interval)
    }

    /// Two chats can share every identity fact. Another draft is then the only sign of the switch,
    /// so it must never be taken for typing that keeps the first chat's text in the prompt.
    func test_anotherDraftIsNotMistakenForTyping() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Alex, thanks for the update")
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        generator.text = "A different conversation about holidays"
        let captures = generator.contexts.count
        live = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "Hi Maria, are you free")
        try await waitUntil { generator.contexts.count > captures }
        XCTAssertEqual(generator.contexts[captures].precedingText, "Hi Maria, are you free", "The first check must capture, not wait")
        try await waitUntil { coordinator.latestExcerpt == generator.text }
    }

    func test_ocrJitterKeepsTheCurrentExcerptByteIdenticalWithoutNotifying() async throws {
        let generator = StubVisualContextGenerator()
        let original = "Investigate screen context sessi\nThe newest message asks about the deadline"
        generator.text = original
        let coordinator = makeCoordinator(generator)
        let live = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { live }
        var notifications = 0
        coordinator.onInjectedContextReady = { _ in notifications += 1 }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }

        // The same screen read again with a truncated title flickering: the prompt keeps the
        // exact text it already had, so neither the suggestion nor the KV prefix is reset.
        generator.text = "Investigate screen context sessic\nThe newest message asks about the deadline"
        let reads = generator.completedCount
        try await waitUntil { generator.completedCount >= reads + 2 }
        XCTAssertEqual(coordinator.latestExcerpt, original)
        XCTAssertEqual(coordinator.excerpt(for: FocusedInputContext(snapshot: live, generation: 1)), original)
        XCTAssertEqual(notifications, 1)

        generator.text = original + "\nCan you send the final numbers by Friday"
        try await waitUntil { notifications == 2 }
        XCTAssertEqual(coordinator.latestExcerpt, generator.text)
    }

    func test_permissionRevocationStopsRefreshAndClearsExcerpt() async throws {
        let generator = StubVisualContextGenerator()
        var allowed = true
        let coordinator = makeCoordinator(generator, permission: { allowed })
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { snapshot }
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        allowed = false
        try await waitUntil { coordinator.status == .idle }
        XCTAssertNil(coordinator.latestExcerpt)
        XCTAssertEqual(generator.contexts.count, 1)
    }

    func test_newFieldCannotInheritPreviousFieldExcerpt() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { live }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        live = GhostypeTestFixtures.focusedInputSnapshot(elementIdentifier: "other", focusChangeSequence: 2)
        try await waitUntil { coordinator.status == .idle }
        XCTAssertNil(coordinator.latestExcerpt)
        XCTAssertEqual(generator.contexts.count, 1)
    }

    func test_keepsReadyExcerptWhileRefreshIsSuspendedAndRejectsLateResultAfterCancel() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { snapshot }
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        try await waitUntil { coordinator.status == .ready }
        generator.suspendNext = true
        try await waitUntil { generator.pending != nil }
        XCTAssertEqual(coordinator.status, .ready)
        XCTAssertEqual(coordinator.latestExcerpt, "Project agenda and deadline")
        coordinator.cancel(resetState: true)
        let completedBeforeResume = generator.completedCount
        generator.pending?.resume()
        generator.pending = nil
        // The stub counts completion in the same main-actor job that hands the result back, so
        // once it is observed the coordinator has already had its chance to (wrongly) apply it.
        try await waitUntil { generator.completedCount == completedBeforeResume + 1 }
        XCTAssertEqual(coordinator.status, .idle)
        XCTAssertNil(coordinator.latestExcerpt)
    }

    func test_endpointRefreshKeepsOriginalCropAndLimits() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { snapshot }
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .default)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        try await waitUntil { generator.contexts.count >= 2 }
        XCTAssertTrue(generator.configurations.allSatisfy { $0 == .default })
    }

    func test_reusedComposerClearsPublishedExcerptDuringNavigationSettleDelay() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot(windowTitle: "First chat")
        coordinator.refreshContextProvider = { live }
        var published: String?
        coordinator.onStateChange = { _, excerpt in published = excerpt }
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        XCTAssertNotNil(published)

        // Even an unchanged AX handle, sequence, text and frame cannot hide a new conversation.
        live = GhostypeTestFixtures.focusedInputSnapshot(windowTitle: "Second chat")
        coordinator.startSessionIfNeeded(for: live, configuration: .local)
        XCTAssertNil(published)
        XCTAssertNil(coordinator.latestExcerpt)
        XCTAssertNil(coordinator.excerpt(for: FocusedInputContext(snapshot: live, generation: 1)))
        generator.text = "Current conversation"
        try await waitUntil { coordinator.latestExcerpt == "Current conversation" }
    }

    func test_expiredExcerptIsUnusableWhileRefreshIsSuspended() async throws {
        let generator = StubVisualContextGenerator()
        var uptime: TimeInterval = 10
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true },
            refreshIntervalNanoseconds: 30_000_000, now: { uptime }
        )
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { snapshot }
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        defer { coordinator.cancel(resetState: true); generator.pending?.resume(); generator.pending = nil }
        try await waitUntil { coordinator.status == .ready }
        generator.suspendNext = true
        try await waitUntil { generator.pending != nil }
        uptime += 30
        XCTAssertNil(coordinator.excerpt(for: FocusedInputContext(snapshot: snapshot, generation: 1)))
        XCTAssertNil(coordinator.latestExcerpt)
        // The completed OCR is also old: completion time cannot reset the age of captured pixels.
        generator.pending?.resume()
        generator.pending = nil
        try await waitUntil {
            coordinator.status == .unavailable("Screen context expired before recognition completed.")
        }
        XCTAssertNil(coordinator.latestExcerpt)
    }

    func test_timerExpiresExcerptWithoutAnotherRequest() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: { true },
            excerptLifetimeNanoseconds: 80_000_000
        )
        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot())
        defer { coordinator.cancel(resetState: true) }
        try await waitUntil { coordinator.status == .ready }
        try await waitUntil { coordinator.latestExcerpt == nil }
        XCTAssertEqual(coordinator.status, .unavailable("Screen context expired; waiting for a fresh capture."))
    }

    func test_lateOCRFromPreviousChatCannotPublishIntoReplacementSession() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        var live = GhostypeTestFixtures.focusedInputSnapshot()
        coordinator.refreshContextProvider = { live }
        generator.suspendNext = true
        coordinator.startSessionIfNeeded(for: live, configuration: .default)
        defer { coordinator.cancel(resetState: true); generator.pending?.resume(); generator.pending = nil }
        try await waitUntil { generator.pending != nil }
        live = GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2)
        coordinator.startSessionIfNeeded(for: live, configuration: .default)
        generator.pending?.resume()
        generator.pending = nil
        try await waitUntil { generator.completedCount >= 1 }
        XCTAssertNil(coordinator.latestExcerpt)
        generator.text = "New chat facts"
        try await waitUntil { coordinator.latestExcerpt == "New chat facts" }
    }

    func test_secureFieldNeverStartsCapture() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(isSecure: true), configuration: .local)
        // A negative result can only be observed by outlasting the 250 ms session-start settle delay.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertTrue(generator.contexts.isEmpty)
        XCTAssertEqual(coordinator.status, .idle)
    }

    func test_repeatedStartsForTheSameFieldCoalesceIntoOneCapture() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        defer { coordinator.cancel(resetState: true) }

        // Pending duplicate: ignored while the settle delay is still running.
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        try await waitUntil { coordinator.status == .ready }

        // Active duplicate: ignored synchronously, so the ready excerpt is not torn down.
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        XCTAssertEqual(coordinator.status, .ready)
        XCTAssertEqual(coordinator.latestExcerpt, "Project agenda and deadline")
        // Without a refresh provider there is no periodic recapture, so one start means one capture.
        XCTAssertEqual(generator.contexts.count, 1)
    }

    /// The Claude desktop composer drops its placeholder a keystroke or two into typing. The same
    /// field and focus session must keep its ready excerpt instead of re-capturing and re-running
    /// OCR, which also changed the prompt head and forced a full llama re-prefill.
    func test_placeholderHiddenByTypingKeepsTheReadySession() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        let empty = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "", fieldPlaceholder: "Type / for commands.")
        let typed = GhostypeTestFixtures.focusedInputSnapshot(precedingText: "df", fieldPlaceholder: nil)
        defer { coordinator.cancel(resetState: true) }
        coordinator.startSessionIfNeeded(for: empty, configuration: .local)
        try await waitUntil { coordinator.status == .ready }

        coordinator.startSessionIfNeeded(for: typed, configuration: .local)
        XCTAssertEqual(coordinator.status, .ready)
        XCTAssertEqual(
            coordinator.excerpt(for: FocusedInputContext(snapshot: typed, generation: 2)), "Project agenda and deadline"
        )
        // Outlast the 250 ms settle delay: a restart would have captured a second time by now.
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(generator.contexts.count, 1)
    }

    func test_churningFocusOnlyCapturesTheSettledField() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        defer { coordinator.cancel(resetState: true) }

        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 1), configuration: .local)
        coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2), configuration: .local)
        try await waitUntil { coordinator.status == .ready }

        XCTAssertEqual(generator.contexts.map(\.focusChangeSequence), [2])
    }

    func test_missingPermissionParksSessionUntilPermissionIsGranted() async throws {
        let generator = StubVisualContextGenerator()
        var allowed = false
        let coordinator = makeCoordinator(generator, permission: { allowed })
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        defer { coordinator.cancel(resetState: true) }

        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        let parked = VisualContextStatus.unavailable(
            "Screen Recording permission is required for screenshot-derived prompt context."
        )
        try await waitUntil { coordinator.status == parked }
        XCTAssertTrue(generator.contexts.isEmpty)

        // The same field would normally be ignored as a duplicate; a granted permission restarts it.
        allowed = true
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        try await waitUntil { coordinator.status == .ready }
        XCTAssertEqual(generator.contexts.count, 1)
    }

    func test_generatorErrorsBecomeSessionStatusWithoutAnExcerpt() async throws {
        let cases: [(ScreenshotContextGenerationError, VisualContextStatus)] = [
            (.unavailable("Too little text"), .unavailable("Too little text")),
            (.failed("Capture broke"), .failed("Capture broke"))
        ]
        for (error, expectedStatus) in cases {
            let generator = StubVisualContextGenerator()
            generator.error = error
            let coordinator = makeCoordinator(generator)
            var published: [VisualContextStatus] = []
            coordinator.onStateChange = { status, _ in published.append(status) }

            coordinator.startSessionIfNeeded(for: GhostypeTestFixtures.focusedInputSnapshot(), configuration: .local)
            try await waitUntil { coordinator.status == expectedStatus }

            XCTAssertNil(coordinator.latestExcerpt)
            XCTAssertEqual(published.last, expectedStatus)
            coordinator.cancel(resetState: true)
        }
    }

    func test_configurationChangeDropsTheReadyExcerptImmediately() async throws {
        let generator = StubVisualContextGenerator()
        let coordinator = makeCoordinator(generator)
        let snapshot = GhostypeTestFixtures.focusedInputSnapshot()
        defer { coordinator.cancel(resetState: true) }
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .local)
        try await waitUntil { coordinator.status == .ready }

        // Switching to the endpoint profile must not keep serving text captured with the wider
        // on-device crop, even for the same field.
        coordinator.startSessionIfNeeded(for: snapshot, configuration: .default)
        XCTAssertNil(coordinator.latestExcerpt)
        XCTAssertEqual(coordinator.status, .idle)

        try await waitUntil { coordinator.status == .ready }
        XCTAssertEqual(generator.configurations, [.local, .default])
    }

    private func makeCoordinator(
        _ generator: StubVisualContextGenerator,
        permission: @escaping @MainActor () -> Bool = { true }
    ) -> VisualContextCoordinator {
        VisualContextCoordinator(
            screenshotContextGenerator: generator, screenRecordingPermissionProvider: permission,
            refreshIntervalNanoseconds: 30_000_000
        )
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Visual-context state did not settle")
    }
}

@MainActor
private final class StubVisualContextGenerator: ScreenshotContextGenerating {
    var contexts: [FocusedInputSnapshot] = []
    var configurations: [VisualContextConfiguration] = []
    var text = "Project agenda and deadline"
    var suspendNext = false
    var pending: CheckedContinuation<Void, Never>?
    var error: Error?
    /// Incremented in the same main-actor job that returns the result to the coordinator.
    private(set) var completedCount = 0

    func generateContext(
        for context: FocusedInputSnapshot,
        configuration: VisualContextConfiguration?,
        onStatusChange: (@MainActor @Sendable (VisualContextStatus) -> Void)?
    ) async throws -> VisualContextExcerpt {
        contexts.append(context)
        configurations.append(configuration ?? .default)
        onStatusChange?(.capturing)
        if suspendNext {
            suspendNext = false
            await withCheckedContinuation { pending = $0 }
        }
        completedCount += 1
        if let error {
            throw error
        }
        return VisualContextExcerpt(text: text)
    }
}

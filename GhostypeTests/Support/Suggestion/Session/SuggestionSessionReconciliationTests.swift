import XCTest
@testable import Ghostype

/// Live-AX reconciliation of an active session: which field/text changes invalidate it, which
/// consumed-prefix changes advance it, and how the post-insertion and typed-input lag sentinels
/// tolerate a host that has not published yet without excusing unrelated edits.
final class SuggestionSessionReconciliationTests: XCTestCase {
    func test_identicalTextInAnotherConversationRejectsEvenDuringInsertionLag() {
        let session = GhostypeTestFixtures.activeSession()
        let targets = [
            GhostypeTestFixtures.focusedInputContext(focusChangeSequence: 2),
            GhostypeTestFixtures.focusedInputContext(windowTitle: "Other chat"),
            GhostypeTestFixtures.focusedInputContext(focusedURLString: "https://chat.example/two")
        ]
        for target in targets {
            assertInvalid(SuggestionSessionReconciler.reconcile(
                session: session, with: target, pendingInsertionConsumedCount: session.consumedCharacterCount
            ), reason: "Overlay hidden because the focused field changed.")
        }
    }

    func test_wrapperChurnInsideSessionStillAcceptsSuggestion() {
        let session = GhostypeTestFixtures.activeSession()
        let target = GhostypeTestFixtures.focusedInputContext(elementIdentifier: "refreshed-wrapper")
        guard case .valid = SuggestionSessionReconciler.reconcile(
            session: session, with: target, pendingInsertionConsumedCount: nil
        ) else { return XCTFail("AX wrapper churn must not discard an otherwise matching suggestion") }
    }

    func test_reconcile_validWhenLiveContextStillMatchesBaseContext() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello",
            baseTrailingText: " tail"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "Hello",
            trailingText: " tail"
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected valid reconciliation")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, session.acceptedText)
        XCTAssertEqual(reconciledSession.remainingText, session.remainingText)
        XCTAssertNil(advancement)
        XCTAssertNil(nextPending)
    }

    /// In a long document capture is a window: each typed character pushes one off the front.
    func test_reconcile_followsTypingThroughASlidingCaptureWindow() {
        let document = String((0..<800).map { "word\($0) " }.joined().prefix(4096))
        let session = GhostypeTestFixtures.activeSession(fullText: " world again", basePrecedingText: document)
        let live = GhostypeTestFixtures.focusedInputContext(precedingText: String((document + " wor").suffix(4096)))
        guard case let .valid(advanced, _, _) = SuggestionSessionReconciler.reconcile(
            session: session, with: live, pendingInsertionConsumedCount: nil
        ) else { return XCTFail("Typing the suggestion must keep it") }
        XCTAssertEqual(advanced.remainingText, "ld again")

        XCTAssertNil(SlidingTextWindow.appendedText(live: "ello wor", base: "Hello", maximumAppendedUTF16: 9),
                     "A short text has no window to slide out of")
        XCTAssertNil(SlidingTextWindow.appendedText(
            live: String(document.dropFirst(50)) + String(repeating: "x", count: 50), base: document, maximumAppendedUTF16: 9
        ), "Losing far more than was typed is another edit")
    }

    func test_reconcile_invalidWhenProcessChanges() {
        let session = GhostypeTestFixtures.activeSession(processIdentifier: 123)
        let liveContext = GhostypeTestFixtures.focusedInputContext(processIdentifier: 456)

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(
            reconciliation,
            reason: "Overlay hidden because the focused field changed."
        )
    }

    func test_reconcile_invalidWhenTextIsSelected() {
        let session = GhostypeTestFixtures.activeSession()
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            selection: NSRange(location: 1, length: 2)
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(reconciliation, reason: "Overlay hidden because text is selected.")
    }

    func test_reconcile_invalidWhenTrailingTextChangesOutsideInsertionSyncWindow() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello",
            baseTrailingText: " tail"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "Hello",
            trailingText: " changed"
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(
            reconciliation,
            reason: "Overlay hidden because text after the caret changed (5 -> 8 chars)."
        )
    }

    func test_reconcile_toleratesTrailingTextRaceAfterAcceptedInsertion() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 6,
            basePrecedingText: "Hello",
            baseTrailingText: " tail"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "Hello",
            trailingText: " changed"
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: 6
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected transient insertion lag to be tolerated")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, session.acceptedText)
        XCTAssertEqual(reconciledSession.remainingText, session.remainingText)
        XCTAssertNil(advancement)
        XCTAssertEqual(nextPending, 6)
    }

    func test_reconcile_invalidWhenPrefixAnchorChangesOutsideInsertionSyncWindow() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Goodbye")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(
            reconciliation,
            reason: "Overlay hidden because text before the caret no longer matches the suggestion anchor."
        )
    }

    func test_reconcile_invalidWhenConsumedSuffixDivergesFromSuggestion() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello there")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(
            reconciliation,
            reason: "Overlay hidden because typed text diverged from the active suggestion."
        )
    }

    func test_reconcile_advancesSessionWhenLiveTextConsumedSuggestionPrefix() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected consumed suggestion text to advance the session")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, " world")
        XCTAssertEqual(reconciledSession.remainingText, " again")
        XCTAssertEqual(advancement, SuggestionSessionAdvancement(
            stage: "session-reconciled",
            message: "The live field state consumed 6 additional suggestion characters.",
            exhaustionStage: "session-exhausted",
            exhaustionMessage: "The live field state fully consumed the active suggestion."
        ))
        XCTAssertNil(nextPending)
    }

    func test_reconcile_invalidWhenSuggestionPartiallyUndoneOutsideInsertionSyncWindow() {
        // The session has consumed " worl" (5 chars) but the live field only shows " wo": the user
        // deleted part of the accepted text, so the session must die.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 5,
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello wo")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        assertInvalid(
            reconciliation,
            reason: "Overlay hidden because the active suggestion was partially undone."
        )
    }

    func test_reconcile_toleratesShorterConsumedSuffixRightAfterAcceptedInsertion() {
        // Same field state as the undo case, but we just Tab-inserted up to 5 consumed characters
        // (the sentinel matches): AX simply has not published the full insert yet, so the session
        // must survive untouched for one more cycle.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 5,
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello wo")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: 5
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected post-insertion AX lag to be tolerated")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, session.acceptedText)
        XCTAssertEqual(reconciledSession.remainingText, session.remainingText)
        XCTAssertNil(advancement)
        XCTAssertEqual(nextPending, 5)
    }

    func test_reconcile_toleratesPrefixAnchorRaceRightAfterAcceptedInsertion() {
        // Inverse Chromium race: trailing text already stable, but the prefix still reflects the
        // pre-insertion snapshot. With the sentinel armed the session waits instead of dying.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 6,
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Goodbye")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: 6
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected prefix-anchor race to be tolerated during the insertion sync window")
            return
        }
        XCTAssertEqual(reconciledSession.remainingText, session.remainingText)
        XCTAssertNil(advancement)
        XCTAssertEqual(nextPending, 6)
    }

    func test_reconcile_toleratesConsumedSuffixDivergenceRightAfterAcceptedInsertion() {
        // The preceding text grew with characters that do not match the suggestion: outside the
        // sync window that is invalidating, but right after Tab it is just stale AX content.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 6,
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Helloxyz")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: 6
        )

        guard case let .valid(reconciledSession, advancement, nextPending) = reconciliation else {
            XCTFail("Expected consumed-suffix divergence to be tolerated during the insertion sync window")
            return
        }
        XCTAssertEqual(reconciledSession.remainingText, session.remainingText)
        XCTAssertNil(advancement)
        XCTAssertEqual(nextPending, 6)
    }

    func test_reconcile_clearsPendingInsertionSentinelWhenAXCatchesUp() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            consumedCharacterCount: 6,
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: 6
        )

        guard case let .valid(_, _, nextPending) = reconciliation else {
            XCTFail("Expected caught-up AX state to remain valid")
            return
        }
        XCTAssertNil(nextPending)
    }

    func test_pendingTypedInputNeverToleratesUnrelatedEditsOrAnEarlierPublishedPrefix() {
        let session = GhostypeTestFixtures.activeSession(fullText: " world again", consumedCharacterCount: 7,
                                                       basePrecedingText: "Hello", baseTrailingText: " tail")
        let invalidContexts = [
            GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world", trailingText: " changed"),
            GhostypeTestFixtures.focusedInputContext(precedingText: "Goodbye", trailingText: " tail"),
            GhostypeTestFixtures.focusedInputContext(precedingText: "Hello there", trailingText: " tail"),
            GhostypeTestFixtures.focusedInputContext(precedingText: "Hello", trailingText: " tail"),
            GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world", trailingText: " tail", focusChangeSequence: 2),
            GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world", trailingText: " tail",
                                                    selection: NSRange(location: 11, length: 1))
        ]

        for context in invalidContexts {
            let result = SuggestionSessionReconciler.reconcile(
                session: session, with: context, pendingInsertionConsumedCount: nil,
                pendingTypedConsumedRange: 6..<7
            )
            guard case .invalid = result else {
                return XCTFail("Typed-input lag must not excuse a changed field or text: \(context.precedingText)")
            }
        }
    }

    func test_reconcile_reportsExhaustionWhenOnlyWhitespaceRemains() {
        // A whitespace-only tail counts as exhausted, so the coordinator can retire the ghost
        // instead of rendering a trailing "ghost space".
        let session = GhostypeTestFixtures.activeSession(fullText: " world ", basePrecedingText: "Hello")
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world")

        guard case let .valid(reconciledSession, advancement, _) = SuggestionSessionReconciler.reconcile(
            session: session, with: liveContext, pendingInsertionConsumedCount: nil
        ) else { return XCTFail("Expected typing through the suggestion to stay valid") }

        XCTAssertTrue(reconciledSession.isExhausted)
        XCTAssertEqual(advancement, SuggestionSessionAdvancement(
            stage: "session-exhausted",
            message: "The live field state caught up with the fully consumed suggestion.",
            exhaustionStage: "session-exhausted",
            exhaustionMessage: "The live field state fully consumed the active suggestion."
        ))
    }

    func test_reconcile_countsConsumedTextInUserCharactersNotUTF16Units() {
        let session = GhostypeTestFixtures.activeSession(fullText: " 🐈 cat", basePrecedingText: "Hello")
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello 🐈")

        guard case let .valid(reconciledSession, advancement, _) = SuggestionSessionReconciler.reconcile(
            session: session, with: liveContext, pendingInsertionConsumedCount: nil
        ) else { return XCTFail("Expected the typed emoji to advance the session") }

        XCTAssertEqual(reconciledSession.consumedCharacterCount, 2)
        XCTAssertEqual(reconciledSession.remainingText, " cat")
        XCTAssertEqual(advancement?.message, "The live field state consumed 2 additional suggestion characters.")
    }

    func test_reconcile_clearsSentinelAndAdvancesWhenAXPublishesBeyondTheInsertedChunk() {
        // The user kept typing matching characters after Tab and AX published both at once.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again", consumedCharacterCount: 6, basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world ag")

        guard case let .valid(reconciledSession, advancement, nextPending) = SuggestionSessionReconciler.reconcile(
            session: session, with: liveContext, pendingInsertionConsumedCount: 6
        ) else { return XCTFail("Expected matching typed-ahead text to stay valid") }

        XCTAssertEqual(reconciledSession.remainingText, "ain")
        XCTAssertEqual(advancement?.stage, "session-reconciled")
        XCTAssertEqual(advancement?.message, "The live field state consumed 3 additional suggestion characters.")
        XCTAssertNil(nextPending)
    }

    func test_reconcile_staleSentinelForAnEarlierChunkDoesNotExcuseAnUndo() {
        // The sentinel only protects the chunk it was armed for. After a later accept moved the
        // session to 6 consumed characters, a sentinel of 3 must not hide a real deletion.
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again", consumedCharacterCount: 6, basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello wo")

        assertInvalid(
            SuggestionSessionReconciler.reconcile(
                session: session, with: liveContext, pendingInsertionConsumedCount: 3
            ),
            reason: "Overlay hidden because the active suggestion was partially undone."
        )
    }

    func test_reconcile_trailingTextRaceIsOnlyToleratedWhileThePrefixAnchorHolds() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again", consumedCharacterCount: 6,
            basePrecedingText: "Hello", baseTrailingText: " tail"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Goodbye", trailingText: " changed")

        assertInvalid(
            SuggestionSessionReconciler.reconcile(
                session: session, with: liveContext, pendingInsertionConsumedCount: 6
            ),
            reason: "Overlay hidden because text after the caret changed (5 -> 8 chars)."
        )
    }

    func test_pendingTypedInputToleratesTheUnpublishedKeystrokesOnly() {
        // The tap saw " " (the 7th character) before the host published it; the live prefix still
        // shows 6 consumed characters, which the typed range 6..<7 explicitly covers.
        let session = GhostypeTestFixtures.activeSession(fullText: " world again", consumedCharacterCount: 7,
                                                       basePrecedingText: "Hello", baseTrailingText: " tail")
        let lagging = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello world", trailingText: " tail")

        XCTAssertEqual(
            SuggestionSessionReconciler.reconcile(
                session: session, with: lagging, pendingInsertionConsumedCount: nil,
                pendingTypedConsumedRange: 6..<7
            ),
            .valid(session: session, advancement: nil, nextPendingInsertionConsumedCount: nil)
        )

        // A range that does not end at the session's consumed count describes different keystrokes.
        assertInvalid(
            SuggestionSessionReconciler.reconcile(
                session: session, with: lagging, pendingInsertionConsumedCount: nil,
                pendingTypedConsumedRange: 5..<6
            ),
            reason: "Overlay hidden because the active suggestion was partially undone."
        )
    }

    private func assertInvalid(
        _ reconciliation: SuggestionSessionReconciliation,
        reason expectedReason: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard case let .invalid(reason) = reconciliation else {
            XCTFail("Expected invalid reconciliation", file: file, line: line)
            return
        }

        XCTAssertEqual(reason, expectedReason, file: file, line: line)
    }

    func test_reconcile_treatsChromiumNonBreakingSpaceAsTheSuggestedSpace() {
        // Chromium contenteditable fields store a trailing typed space as U+00A0 until the next
        // character arrives. The user typed exactly the space the ghost suggested, so the session
        // must advance instead of reading as "typed text diverged".
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "Hello"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(precedingText: "Hello\u{00A0}")

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, advancement, _) = reconciliation else {
            XCTFail("Expected the non-breaking space to count as the suggested space")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, " ")
        XCTAssertEqual(reconciledSession.remainingText, "world again")
        XCTAssertEqual(advancement?.stage, "session-reconciled")
    }

    func test_reconcile_keepsAnchorWhenChromiumRevertsNonBreakingSpaceMidWord() {
        // Once the next letter lands, Chromium rewrites the U+00A0 back to a plain space. A
        // session anchored while the field still held the non-breaking form must keep matching.
        let session = GhostypeTestFixtures.activeSession(
            fullText: "world again",
            basePrecedingText: "Hello\u{00A0}",
            baseTrailingText: "\u{00A0}tail"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "Hello wor",
            trailingText: " tail"
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, _, _) = reconciliation else {
            XCTFail("Expected the reverted space to keep the anchor valid")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, "wor")
        XCTAssertEqual(reconciledSession.remainingText, "ld again")
    }

    /// Smart-punctuation hosts swap straight quotes for curly ones as a word completes, and the
    /// swap can reach Accessibility after the ghost is painted. The caret never moved, so the
    /// anchor must keep matching and Tab must still accept the ghost on screen.
    func test_reconcile_smartQuoteSwapInAnchorKeepsSessionValid() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "She said \"don't stop\"",
            baseTrailingText: ""
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "She said \u{201C}don\u{2019}t stop\u{201D}",
            trailingText: ""
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, advancement, _) = reconciliation else {
            XCTFail("Expected the smart-quote swap to keep the anchor valid")
            return
        }
        XCTAssertEqual(reconciledSession.remainingText, " world again")
        XCTAssertNil(advancement)
    }

    /// The reverse direction: the anchor already holds curly quotes (the swap landed before the
    /// ghost appeared) and the live text reports straight ones. Same keystrokes, same verdict.
    func test_reconcile_straightQuoteReportAgainstCurlyAnchorKeepsSessionValid() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "She said \u{201C}don\u{2019}t stop\u{201D}",
            baseTrailingText: " \u{201C}tail\u{201D}"
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "She said \"don't stop\"",
            trailingText: " \"tail\""
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case .valid = reconciliation else {
            XCTFail("Expected straight quotes to match a curly anchor")
            return
        }
    }

    /// Typing through the ghost while the host curls the apostrophe the user just typed: the
    /// consumed suffix differs from the suggestion only by the substitution, so the session
    /// advances instead of reading as divergence.
    func test_reconcile_typedThroughCurlyApostropheAdvancesSession() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: "don't stop",
            basePrecedingText: "Please ",
            baseTrailingText: ""
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "Please don\u{2019}t",
            trailingText: ""
        )

        let reconciliation = SuggestionSessionReconciler.reconcile(
            session: session,
            with: liveContext,
            pendingInsertionConsumedCount: nil
        )

        guard case let .valid(reconciledSession, _, _) = reconciliation else {
            XCTFail("Expected typing through a curled apostrophe to advance the session")
            return
        }
        XCTAssertEqual(reconciledSession.acceptedText, "don't")
        XCTAssertEqual(reconciledSession.remainingText, " stop")
    }

    /// The fold excuses punctuation form only. A genuinely different word in the anchor is still
    /// divergence, curly quotes or not.
    func test_reconcile_differentWordBehindCurlyQuotesStillInvalid() {
        let session = GhostypeTestFixtures.activeSession(
            fullText: " world again",
            basePrecedingText: "She said \"don't stop\"",
            baseTrailingText: ""
        )
        let liveContext = GhostypeTestFixtures.focusedInputContext(
            precedingText: "She said \u{201C}can\u{2019}t stop\u{201D}",
            trailingText: ""
        )

        assertInvalid(
            SuggestionSessionReconciler.reconcile(
                session: session,
                with: liveContext,
                pendingInsertionConsumedCount: nil
            ),
            reason: "Overlay hidden because text before the caret no longer matches the suggestion anchor."
        )
    }
}

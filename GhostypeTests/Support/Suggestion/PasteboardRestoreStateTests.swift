import XCTest
@testable import Ghostype

final class PasteboardRestoreStateTests: XCTestCase {
    func testTwoQuickAcceptsRestoreTheOriginalClipboardWithoutResnapshottingGhostypeText() {
        var state = PasteboardRestoreState<String>()
        var captureCount = 0
        let firstSnapshot = state.snapshotForPaste(changeCount: 10) {
            captureCount += 1
            return "original"
        }
        let firstGeneration = state.didWritePasteboard(changeCount: 11)

        let secondSnapshot = state.snapshotForPaste(changeCount: 11) {
            captureCount += 1
            return "Ghostype's first completion"
        }
        let secondGeneration = state.didWritePasteboard(changeCount: 12)

        XCTAssertEqual(firstSnapshot, "original")
        XCTAssertEqual(secondSnapshot, "original")
        XCTAssertEqual(captureCount, 1, "An unchanged Ghostype pasteboard should not be read again")
        XCTAssertFalse(state.finish(generation: firstGeneration), "The first restore is stale")
        XCTAssertTrue(state.shouldRestore(generation: secondGeneration, changeCount: 12))
        XCTAssertTrue(state.finish(generation: secondGeneration))
    }

    func testCopyBetweenAcceptsBecomesTheClipboardRestoredAfterTheSecondAccept() {
        var state = PasteboardRestoreState<String>()
        let firstSnapshot = state.snapshotForPaste(changeCount: 20) { "original" }
        _ = state.didWritePasteboard(changeCount: 21)

        let secondSnapshot = state.snapshotForPaste(changeCount: 22) { "new user copy" }
        let secondGeneration = state.didWritePasteboard(changeCount: 23)

        XCTAssertEqual(firstSnapshot, "original")
        XCTAssertEqual(secondSnapshot, "new user copy")
        XCTAssertTrue(state.shouldRestore(generation: secondGeneration, changeCount: 23))
    }

    func testCopyAfterFinalAcceptIsLeftUntouched() {
        var state = PasteboardRestoreState<String>()
        _ = state.snapshotForPaste(changeCount: 30) { "original" }
        let generation = state.didWritePasteboard(changeCount: 31)

        XCTAssertFalse(state.shouldRestore(generation: generation, changeCount: 32))
        XCTAssertTrue(state.finish(generation: generation))
    }
}

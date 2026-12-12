import XCTest
@testable import Ghostype

@MainActor
final class ContextBufferNavigationTests: XCTestCase {
    // Match the existing ContextBuffer tests' workaround for the app-hosted isolated-deinit shim.
    private static var retainedBuffers: [ContextBuffer] = []

    private func makeBuffer() -> ContextBuffer {
        let buffer = ContextBuffer()
        Self.retainedBuffers.append(buffer)
        return buffer
    }

    func test_identicalDraftInAnotherSessionAdvancesGenerationAndPredictionCacheKey() {
        let buffer = makeBuffer()
        let first = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot())
        let navigated = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot(focusChangeSequence: 2))
        XCTAssertGreaterThan(navigated.generation, first.generation)
        XCTAssertNotEqual(first.suggestionSessionIdentityKey, navigated.suggestionSessionIdentityKey)
        XCTAssertNotEqual(first.focusedInputIdentityKey, navigated.focusedInputIdentityKey, "A new field session must remeasure fonts")
    }

    func test_surfaceChangeRejectsStaleGenerationEvenBeforeSequenceChanges() {
        let buffer = makeBuffer()
        let first = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot())
        let navigated = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot(windowTitle: "Other chat"))
        XCTAssertGreaterThan(navigated.generation, first.generation)
    }

    func test_wrapperChurnAloneKeepsGeneration() {
        let buffer = makeBuffer()
        let first = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot())
        let refreshed = buffer.materialize(from: GhostypeTestFixtures.focusedInputSnapshot(elementIdentifier: "new-wrapper"))
        XCTAssertEqual(first.generation, refreshed.generation)
    }
}

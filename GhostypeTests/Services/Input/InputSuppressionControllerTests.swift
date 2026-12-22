import CoreGraphics
import XCTest
@testable import Ghostype

/// Locks the marker that keeps Ghostype's own inserted text from re-entering the input pipeline as
/// "user typing".
@MainActor
final class InputSuppressionControllerTests: XCTestCase {
    func test_syntheticMarker_roundTripsThroughCGEvent() throws {
        let controller = InputSuppressionController()
        let marked = try XCTUnwrap(
            CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
        )
        let unmarked = try XCTUnwrap(
            CGEvent(keyboardEventSource: nil, virtualKey: 0, keyDown: true)
        )

        controller.markSynthetic(marked)

        XCTAssertTrue(controller.isSynthetic(marked))
        XCTAssertFalse(controller.isSynthetic(unmarked))
    }
}

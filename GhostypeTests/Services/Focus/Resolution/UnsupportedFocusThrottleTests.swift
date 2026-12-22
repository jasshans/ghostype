import XCTest
@testable import Ghostype

/// Locks the slow-miss memory for Chromium page focus: reused only for the same element and focus
/// sequence, only within its window, and never for a cheap miss or a found field.
@MainActor
final class UnsupportedFocusThrottleTests: XCTestCase {
    private func recordSlowMiss(_ throttle: UnsupportedFocusThrottle, element: String = "page", sequence: UInt64 = 1, at now: TimeInterval = 10) {
        throttle.record(elementIdentifier: element, focusChangeSequence: sequence,
                        unsupportedReason: "Missing text value.", searchSeconds: 0.2, now: now)
    }

    func test_slowMissIsReusedForSameFocusWithinWindow() {
        let throttle = UnsupportedFocusThrottle()
        recordSlowMiss(throttle)
        XCTAssertEqual(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 1, now: 10.5),
                       "Missing text value.")
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 1, now: 11.1))
    }

    func test_anotherElementOrSequenceSearchesAgain() {
        let throttle = UnsupportedFocusThrottle()
        recordSlowMiss(throttle)
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "field", focusChangeSequence: 1, now: 10.1))
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 2, now: 10.1))
    }

    func test_invalidateForgetsTheMiss() {
        let throttle = UnsupportedFocusThrottle()
        recordSlowMiss(throttle)
        throttle.invalidate()
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 1, now: 10.1))
    }

    func test_cheapMissAndFoundFieldAreNotRemembered() {
        let throttle = UnsupportedFocusThrottle()
        throttle.record(elementIdentifier: "page", focusChangeSequence: 1, unsupportedReason: "Missing text value.",
                        searchSeconds: 0.005, now: 10)
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 1, now: 10.1))

        recordSlowMiss(throttle)
        throttle.record(elementIdentifier: "page", focusChangeSequence: 1, unsupportedReason: nil,
                        searchSeconds: 0.2, now: 10.2)
        XCTAssertNil(throttle.cachedUnsupportedReason(elementIdentifier: "page", focusChangeSequence: 1, now: 10.3))
    }
}

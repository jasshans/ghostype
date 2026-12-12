import CoreGraphics
import XCTest
@testable import Ghostype

/// Typing must never wait for Ghostype's main thread: ordinary letters are answered by the
/// background tap, and only keys Ghostype might consume visit the main actor, within a budget.
nonisolated final class ActiveTapFastPathTests: XCTestCase {
    private let letterA: CGKeyCode = 0
    private let tab: CGKeyCode = 48
    private let space: CGKeyCode = 49

    func testOrdinaryLettersNeverVisitMainActor() {
        let snapshot = ActiveTapFastPathSnapshot()
        XCTAssertFalse(snapshot.acceptTapNeedsMainActor(keyCode: letterA, flags: []))
        XCTAssertFalse(snapshot.acceptTapNeedsMainActor(keyCode: space, flags: []))
        XCTAssertFalse(snapshot.acceptTapNeedsMainActor(keyCode: 51, flags: [])) // Delete
    }

    func testAcceptKeysVisitMainActor() {
        var snapshot = ActiveTapFastPathSnapshot()
        snapshot.acceptKeyCode = 50
        snapshot.fullAcceptKeyCode = 36
        XCTAssertTrue(snapshot.acceptTapNeedsMainActor(keyCode: 50, flags: []))
        XCTAssertTrue(snapshot.acceptTapNeedsMainActor(keyCode: 36, flags: []))
        XCTAssertTrue(snapshot.acceptTapNeedsMainActor(keyCode: tab, flags: []))
        XCTAssertTrue(snapshot.acceptTapNeedsMainActor(keyCode: space, flags: [.maskControl, .maskAlternate]))
    }

    func testOpenCaptureRoutesEveryKey() {
        var snapshot = ActiveTapFastPathSnapshot()
        snapshot.captureActive = true
        XCTAssertTrue(snapshot.acceptTapNeedsMainActor(keyCode: letterA, flags: []))
    }

    func testToggleTapOnlyRoutesBoundKey() {
        var snapshot = ActiveTapFastPathSnapshot()
        XCTAssertFalse(snapshot.toggleTapNeedsMainActor(keyCode: letterA))
        snapshot.toggleKeyCode = 5
        XCTAssertTrue(snapshot.toggleTapNeedsMainActor(keyCode: 5))
        XCTAssertFalse(snapshot.toggleTapNeedsMainActor(keyCode: letterA))
    }

    /// Lock-protected results shared between the background caller and the test thread.
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var values: (answer: Bool, bodyRan: Bool, elapsed: TimeInterval) = (true, false, 0)
        func set(answer: Bool, elapsed: TimeInterval) {
            lock.lock()
            values.answer = answer
            values.elapsed = elapsed
            lock.unlock()
        }
        func markBodyRan() {
            lock.lock()
            values.bodyRan = true
            lock.unlock()
        }
        var snapshot: (answer: Bool, bodyRan: Bool, elapsed: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// A busy main thread must not hold a key longer than the budget, and the late decision must
    /// not run afterwards (otherwise a Tab could be both typed and accepted).
    func testBusyMainThreadFallsBackAndCancelsLateWork() {
        let results = Results()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            let start = Date()
            let answer = ActiveTapMainActorGate.run(budget: 0.05, fallback: false) {
                results.markBodyRan()
                return true
            }
            results.set(answer: answer, elapsed: Date().timeIntervalSince(start))
            finished.signal()
        }
        // Keep the main thread busy well past the budget.
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        let drained = expectation(description: "main drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        let values = results.snapshot
        XCTAssertFalse(values.answer)
        XCTAssertFalse(values.bodyRan)
        XCTAssertLessThan(values.elapsed, 0.25)
    }

    func testIdleMainThreadReturnsDecision() {
        let results = Results()
        let finished = expectation(description: "gate returned")
        DispatchQueue.global().async {
            let answer = ActiveTapMainActorGate.run(fallback: true) { false }
            results.set(answer: answer, elapsed: 0)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        XCTAssertFalse(results.snapshot.answer)
    }
}

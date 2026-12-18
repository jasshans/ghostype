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
        private var values: (outcome: ActiveTapGateOutcome, bodyRan: Bool, elapsed: TimeInterval) =
            (.answered(true), false, 0)
        func set(outcome: ActiveTapGateOutcome, elapsed: TimeInterval) {
            lock.lock()
            values.outcome = outcome
            values.elapsed = elapsed
            lock.unlock()
        }
        func markBodyRan() {
            lock.lock()
            values.bodyRan = true
            lock.unlock()
        }
        var snapshot: (outcome: ActiveTapGateOutcome, bodyRan: Bool, elapsed: TimeInterval) {
            lock.lock()
            defer { lock.unlock() }
            return values
        }
    }

    /// A busy main thread must not hold a key longer than the budget, and the late decision must
    /// not run afterwards (otherwise a Tab could be both typed and accepted). The outcome must
    /// say `timedOut`, not `answered(false)`: the caller logs a timed-out accept key as a
    /// decline, and conflating the two would hide exactly the failure that log exists to catch.
    func testBusyMainThreadTimesOutAndCancelsLateWork() {
        let results = Results()
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInteractive).async {
            let start = Date()
            let outcome = ActiveTapMainActorGate.run(budget: 0.05) {
                results.markBodyRan()
                return true
            }
            results.set(outcome: outcome, elapsed: Date().timeIntervalSince(start))
            finished.signal()
        }
        // Keep the main thread busy well past the budget.
        XCTAssertEqual(finished.wait(timeout: .now() + 2), .success)
        let drained = expectation(description: "main drained")
        DispatchQueue.main.async { drained.fulfill() }
        wait(for: [drained], timeout: 2)
        let values = results.snapshot
        XCTAssertEqual(values.outcome, .timedOut)
        XCTAssertFalse(values.bodyRan)
        XCTAssertLessThan(values.elapsed, 0.25)
    }

    func testIdleMainThreadReturnsDecision() {
        let results = Results()
        let finished = expectation(description: "gate returned")
        DispatchQueue.global().async {
            let outcome = ActiveTapMainActorGate.run { false }
            results.set(outcome: outcome, elapsed: 0)
            finished.fulfill()
        }
        wait(for: [finished], timeout: 2)
        XCTAssertEqual(results.snapshot.outcome, .answered(false))
    }
}

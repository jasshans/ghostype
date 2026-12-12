import XCTest
@testable import Ghostype

/// Ghostype must never present a phone or account number the writer did not type.
final class InventedNumberGuardTests: XCTestCase {
    private func invented(_ preceding: String, _ completion: String) -> Bool {
        CompletionSeamGuard.introducesInventedNumber(precedingText: preceding, completion: completion)
    }

    func testMadeUpPhoneNumberIsSuppressed() {
        XCTAssertTrue(invented("You can call me on ", "07700 900123"))
        XCTAssertTrue(invented("Call me on ", "+44 (0)20-7946-0958 tomorrow"))
    }

    func testFinishingAPartlyTypedNumberWithGuessedDigitsIsSuppressed() {
        XCTAssertTrue(invented("My number is 0770", "0 900 123"))
    }

    func testNumberTheWriterAlreadyTypedIsAllowed() {
        XCTAssertFalse(invented("Reach me at 07700900123. Again, that's ", "07700900123"))
    }

    func testShortNumbersStayEligible() {
        XCTAssertFalse(invented("See you at ", "10:30 on 14 May 2026"))
        XCTAssertFalse(invented("It costs ", "£1,250 per month"))
    }

    func testPresentationSuppressesInventedNumbers() {
        let decision = CompletionSeamGuard.presentation(
            precedingText: "Call me on ", completion: "07700 900123",
            isFinal: true, spellingAssessment: { _ in .known })
        XCTAssertEqual(decision, .suppress(.inventedNumber))
    }
}

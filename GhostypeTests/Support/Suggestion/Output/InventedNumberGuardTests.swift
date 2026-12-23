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

    /// Also while it is still being streamed: the amount used to flash and vanish at its last digits.
    func testNumberOnScreenIsAllowed() {
        for completion in ["$136.275.5", "$136.275.50", "1.043.518,62"] {
            XCTAssertTrue(invented("Gross pay: ", completion), completion)
            XCTAssertFalse(CompletionSeamGuard.introducesInventedNumber(
                precedingText: "Gross pay: ", completion: completion, seenText: "Gross Pay\n$136.275.50\n1,043,518.62"), completion)
        }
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

    func testNumericDatesAndYearRangesStayEligible() {
        XCTAssertFalse(invented("Your stay starts", " on 21.10.2026 at noon"))
        XCTAssertFalse(invented("Date:", " 2024-10-21"))
        XCTAssertFalse(invented("It ran", " from 2019-2023"))
        XCTAssertFalse(invented("From 2019 - ", "2023"), "the range may start before the caret")
    }

    /// The whole run has to be a date, so a phone number with a date-like part is still a guess.
    func testNumbersThatOnlyContainADateLikePartAreSuppressed() {
        XCTAssertTrue(invented("Call ", "0044 21.10.2026"))
        XCTAssertTrue(invented("Call 0770 ", "21-10-2026"))
        XCTAssertTrue(invented("Ref ", "45.13.2026"))
        XCTAssertTrue(invented("Ref ", "2019 2023"))
    }

    func testAmountsAndDateRangesAreNotPhoneNumbers() {
        for text in ["1.250.000 lei", "1 250 000 lei", "12.500.000 euro", "15-20.07.2026", "28.07-02.08.2026", "15.12.2026 14:30",
                     "2026-12-15 14:30", "1000-1500 euros", "10.000-15.000 lei", "10.00-11.30"] {
            XCTAssertFalse(invented("We agreed on ", text), text)
        }
        for number in ["722.123.456", "722 123 456", "555-1234", "0722-123456", "12.12.2026 555 1234"] {
            XCTAssertTrue(invented("Call me on ", number), number)
        }
    }
}

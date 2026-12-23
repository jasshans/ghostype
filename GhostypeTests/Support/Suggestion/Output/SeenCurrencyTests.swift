import XCTest
@testable import Ghostype

/// An amount keeps the currency it was read in.
final class SeenCurrencyTests: XCTestCase {
    private func corrected(_ typed: String, _ suggestion: String, seen: String = "Deal\n$149.99\n1 USD = 4.35 lei (RON)") -> String {
        SeenCurrency.corrected(suggestion, precedingText: typed, seenIn: seen)
    }

    func testAnotherCurrencyIsReplacedByTheOneSeen() {
        XCTAssertEqual(corrected("the price is ", "149.99 RON"), "$149.99")
        XCTAssertEqual(corrected("the price is", " 149.99 lei at Best Buy"), " $149.99 at Best Buy")
        XCTAssertEqual(corrected("the price is ", "$149.99 RON today"), "$149.99 today")
        XCTAssertEqual(corrected("the price is $", "149.99 RON"), "149.99")
        XCTAssertEqual(corrected("the price is $249.99", " RON"), "")
        XCTAssertEqual(corrected("the price is $249", ".99 RON"), ".99")
    }

    func testRightAndUnknownCurrenciesStay() {
        for text in ["149.99 dollars", "$149.99 USD", "650 RON", "4.35 lei", "149 RON", "149.99, Ron said"] {
            XCTAssertEqual(corrected("the price is ", text), text)
        }
        XCTAssertEqual(corrected("it costs ", "20 lei", seen: "$20 or 20 lei"), "20 lei")
    }
}

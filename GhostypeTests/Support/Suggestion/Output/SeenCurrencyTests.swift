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

    /// A payslip: the amount is written the local way, and some amounts only stand in the same table.
    func testSeparatorsAndTablesDoNotHideTheCurrency() {
        let payslip = "136,275.50\n804,120.50\nGross Pay\n$136,275.50\n1,043,518.62"
        XCTAssertEqual(corrected("it is ", "136.275,50 RON", seen: payslip), "$136,275.50")
        XCTAssertEqual(corrected("it is ", "1.043.518,62 RON", seen: payslip), "$1,043,518.62")
        XCTAssertEqual(corrected("it is ", "136.275,50 RON", seen: payslip + "\n136.275,50 RON was wrong"), "$136,275.50")
        XCTAssertEqual(corrected("it is ", "1.500,00 RON", seen: "$20\nSuma RON\n1.500,00"), "1.500,00 RON")
    }

    func testRightAndUnknownCurrenciesStay() {
        for text in ["149.99 dollars", "$149.99 USD", "650 RON", "4.35 lei", "149 RON", "149.99, Ron said"] {
            XCTAssertEqual(corrected("the price is ", text), text)
        }
        XCTAssertEqual(corrected("it costs ", "20 lei", seen: "$20 or 20 lei"), "20 lei")
    }
}

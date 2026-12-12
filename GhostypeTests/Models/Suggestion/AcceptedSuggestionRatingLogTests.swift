@testable import Ghostype
import XCTest

final class AcceptedSuggestionRatingLogTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testAcceptanceSoonAfterAnotherInSameAppIsFollowUp() {
        var log = AcceptedSuggestionRatingLog()
        let first = log.recordAccepted(text: "see you tomorrow", appIdentifier: "com.google.Chrome", isSecure: false, at: start)
        let next = log.recordAccepted(text: "at the office", appIdentifier: "com.google.Chrome", isSecure: false,
                                      at: start.addingTimeInterval(5))
        XCTAssertNil(first?.followsEntryID)
        XCTAssertEqual(next?.followsEntryID, first?.id)
    }

    func testDifferentAppOrLongGapIsNotFollowUp() {
        var log = AcceptedSuggestionRatingLog()
        log.recordAccepted(text: "hello there", appIdentifier: "a", isSecure: false, at: start)
        let otherApp = log.recordAccepted(text: "thanks", appIdentifier: "b", isSecure: false, at: start.addingTimeInterval(2))
        let late = log.recordAccepted(text: "later", appIdentifier: "b", isSecure: false,
                                      at: start.addingTimeInterval(2 + AcceptedSuggestionRatingLog.followUpWindowSeconds + 1))
        XCTAssertNil(otherApp?.followsEntryID)
        XCTAssertNil(late?.followsEntryID)
    }

    func testSecureFieldsAreNeverKept() {
        var log = AcceptedSuggestionRatingLog()
        XCTAssertNil(log.recordAccepted(text: "hunter2", appIdentifier: "a", isSecure: true, at: start))
        XCTAssertTrue(log.entries.isEmpty)
    }

    func testKeepsOnlyLatestEntries() {
        var log = AcceptedSuggestionRatingLog()
        for index in 0..<(AcceptedSuggestionRatingLog.maximumEntries + 3) {
            log.recordAccepted(text: "word \(index)", appIdentifier: "a", isSecure: false,
                               at: start.addingTimeInterval(Double(index) * 100))
        }
        XCTAssertEqual(log.entries.count, AcceptedSuggestionRatingLog.maximumEntries)
        XCTAssertEqual(log.entries.first?.text, "word 3")
    }

    func testSummarySeparatesFirstSuggestionsFromFollowUps() {
        var log = AcceptedSuggestionRatingLog()
        let first = log.recordAccepted(text: "one", appIdentifier: "a", isSecure: false, at: start)!
        let followUp = log.recordAccepted(text: "two", appIdentifier: "a", isSecure: false, at: start.addingTimeInterval(3))!
        let secondFollowUp = log.recordAccepted(text: "three", appIdentifier: "a", isSecure: false,
                                                at: start.addingTimeInterval(6))!
        log.rate(first.id, .helpful)
        log.rate(followUp.id, .notHelpful)
        log.rate(secondFollowUp.id, .helpful)
        let summary = log.summary
        XCTAssertEqual(summary.firstRated, 1)
        XCTAssertEqual(summary.firstHelpfulShare, 1)
        XCTAssertEqual(summary.followUpRated, 2)
        XCTAssertEqual(summary.followUpHelpfulShare, 0.5)

        log.rate(followUp.id, nil)
        XCTAssertEqual(log.summary.followUpRated, 1)
    }
}

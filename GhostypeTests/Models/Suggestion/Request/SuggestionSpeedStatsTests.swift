@testable import Ghostype
import XCTest

final class SuggestionSpeedStatsTests: XCTestCase {
    private var defaults: UserDefaults!
    private let suiteName = "SuggestionSpeedStatsTests"

    override func setUp() {
        super.setUp()
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        super.tearDown()
    }

    func testKeepsOnlyMostRecentSamples() {
        for value in 1...(SuggestionSpeedStats.maxSamples + 5) {
            SuggestionSpeedStats.record(latencyMs: value, defaults: defaults)
        }
        let samples = SuggestionSpeedStats.recentLatencies(defaults)
        XCTAssertEqual(samples.count, SuggestionSpeedStats.maxSamples)
        XCTAssertEqual(samples.first, 6)
        let last = defaults.integer(forKey: SuggestionSpeedStats.lastLatencyKey)
        XCTAssertEqual(last, SuggestionSpeedStats.maxSamples + 5)
    }

    func testTypicalIsMedianAndSlowNeedsFiveSamples() {
        XCTAssertNil(SuggestionSpeedStats.typicalMs([]))
        XCTAssertEqual(SuggestionSpeedStats.typicalMs([300, 100, 200]), 200)
        XCTAssertNil(SuggestionSpeedStats.slowMs([100, 200, 300, 400]))
        XCTAssertEqual(SuggestionSpeedStats.slowMs([100, 200, 300, 400, 900, 120, 130, 140, 150, 160]), 400)
    }

    func testResetClearsNumbers() {
        SuggestionSpeedStats.record(latencyMs: 250, defaults: defaults)
        SuggestionSpeedStats.reset(defaults)
        XCTAssertTrue(SuggestionSpeedStats.recentLatencies(defaults).isEmpty)
        XCTAssertTrue(SuggestionSpeedStats.summary([]).hasPrefix("No suggestions"))
    }
}

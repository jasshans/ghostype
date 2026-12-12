import Foundation
import XCTest
@testable import Ghostype

final class LegacyPreferenceMigrationTests: XCTestCase {
    private var suiteName = ""
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "ghostype.test.legacyPreferenceMigration.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)
        defaults.removePersistentDomain(forName: suiteName)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suiteName)
        defaults = nil
        super.tearDown()
    }

    func testCopiesLegacyValuesWithoutChangingTypesOrRemovingOldValues() {
        let binaryValue = Data([0, 1, 2, 255])
        defaults.set(30, forKey: "ghostypeDebounceMilliseconds")
        defaults.set(["de", "en"], forKey: "ghostypeResponseLanguages")
        defaults.set(binaryValue, forKey: "ghostypeCustomIndicatorImageData")

        LegacyPreferenceMigration.migrate(defaults: defaults, domainName: suiteName)

        XCTAssertEqual(defaults.integer(forKey: "ghostypeDebounceMilliseconds"), 30)
        XCTAssertEqual(defaults.stringArray(forKey: "ghostypeResponseLanguages"), ["de", "en"])
        XCTAssertEqual(defaults.data(forKey: "ghostypeCustomIndicatorImageData"), binaryValue)
        XCTAssertEqual(defaults.integer(forKey: "ghostypeDebounceMilliseconds"), 30)
        XCTAssertTrue(defaults.bool(forKey: LegacyPreferenceMigration.completionKey))
    }

    func testCurrentValueWinsAndMigrationDoesNotRestoreAValueAfterItWasCleared() {
        defaults.set(20, forKey: "ghostypeDebounceMilliseconds")
        defaults.set(35, forKey: "ghostypeDebounceMilliseconds")

        LegacyPreferenceMigration.migrate(defaults: defaults, domainName: suiteName)
        XCTAssertEqual(defaults.integer(forKey: "ghostypeDebounceMilliseconds"), 35)

        defaults.removeObject(forKey: "ghostypeDebounceMilliseconds")
        LegacyPreferenceMigration.migrate(defaults: defaults, domainName: suiteName)
        XCTAssertNil(defaults.object(forKey: "ghostypeDebounceMilliseconds"))
    }
}

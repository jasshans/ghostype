import XCTest
@testable import Ghostype

/// Locks the "Remember recent fields" pool rules: prefix matching picks the longest shared prompt,
/// a taken snapshot leaves the pool, and the pool never exceeds its field count or memory budget.
final class ParkedPromptStoreTests: XCTestCase {
    private func entry(_ tokens: [Int32], bytes: Int = 10) -> ParkedPromptStore.Entry {
        .init(tokens: tokens, promptBytes: [1], state: [UInt8](repeating: 0, count: bytes))
    }

    func test_takeBestMatch_picksLongestSharedPrefixAndRemovesIt() {
        var store = ParkedPromptStore()
        store.park(entry([1, 2, 3, 9, 9]))
        store.park(entry([1, 2, 3, 4, 5, 8]))

        let match = store.takeBestMatch(for: [1, 2, 3, 4, 5, 6, 7], minimumCommonTokens: 3)

        XCTAssertEqual(match?.entry.tokens, [1, 2, 3, 4, 5, 8])
        XCTAssertEqual(match?.commonTokens, 5)
        XCTAssertEqual(store.entries.map(\.tokens), [[1, 2, 3, 9, 9]])
    }

    func test_takeBestMatch_ignoresPrefixesBelowMinimum() {
        var store = ParkedPromptStore()
        store.park(entry([1, 2, 3]))

        XCTAssertNil(store.takeBestMatch(for: [1, 2, 7], minimumCommonTokens: 3))
        XCTAssertEqual(store.entries.count, 1)
    }

    func test_park_replacesAnEarlierSnapshotOfTheSameFieldFurtherAlong() {
        var store = ParkedPromptStore()
        store.park(entry([1, 2]))
        store.park(entry([7, 8]))
        store.park(entry([1, 2, 3]))

        XCTAssertEqual(store.entries.map(\.tokens), [[1, 2, 3], [7, 8]])
    }

    func test_park_evictsOldestBeyondEntryLimit() {
        var store = ParkedPromptStore(entryLimit: 2, byteBudget: 1_000)
        store.park(entry([1]))
        store.park(entry([2]))
        store.park(entry([3]))

        XCTAssertEqual(store.entries.map(\.tokens), [[3], [2]])
    }

    func test_park_evictsOldestBeyondByteBudgetAndRejectsOversizedSnapshots() {
        var store = ParkedPromptStore(entryLimit: 10, byteBudget: 25)
        store.park(entry([1], bytes: 10))
        store.park(entry([2], bytes: 10))
        store.park(entry([3], bytes: 10))
        XCTAssertEqual(store.entries.map(\.tokens), [[3], [2]])
        XCTAssertLessThanOrEqual(store.totalBytes, 25)

        store.park(entry([4], bytes: 26))
        XCTAssertEqual(store.entries.map(\.tokens), [[3], [2]])
    }

    func test_park_ignoresEmptySnapshots() {
        var store = ParkedPromptStore()
        store.park(entry([], bytes: 10))
        store.park(entry([1], bytes: 0))
        XCTAssertTrue(store.isEmpty)
    }
}

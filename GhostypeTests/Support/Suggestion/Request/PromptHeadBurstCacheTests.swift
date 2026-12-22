import XCTest
@testable import Ghostype

/// Tests for the burst-scoped prompt-head freeze: preface bytes must stay stable
/// across keystrokes so the llama KV prefix hint survives.
final class PromptHeadBurstCacheTests: XCTestCase {
    private let head = PromptHeadBurstCache.Head(examples: ["a"], vocabulary: ["b"])
    private let other = PromptHeadBurstCache.Head(examples: ["x"], vocabulary: ["y"])

    func test_emptyCacheReturnsNil() {
        var cache = PromptHeadBurstCache()
        XCTAssertNil(cache.head(for: 1))
    }

    func test_storedHeadReturnedWithinBurst() {
        var cache = PromptHeadBurstCache()
        let now = Date()
        cache.store(head, identityKey: 1, now: now)
        XCTAssertEqual(
            cache.head(for: 1, now: now.addingTimeInterval(1.0)),
            head
        )
    }

    func test_headExpiresAfterBurstWindow() {
        var cache = PromptHeadBurstCache()
        let now = Date()
        cache.store(head, identityKey: 1, now: now)
        XCTAssertNil(
            cache.head(
                for: 1,
                now: now.addingTimeInterval(PromptHeadBurstCache.defaultBurstWindow + 0.1)
            )
        )
    }

    func test_identityChangeInvalidates() {
        var cache = PromptHeadBurstCache()
        let now = Date()
        cache.store(head, identityKey: 1, now: now)
        XCTAssertNil(cache.head(for: 2, now: now))
    }

    func test_hitSlidesWindowForward() {
        var cache = PromptHeadBurstCache()
        let start = Date()
        cache.store(head, identityKey: 1, now: start)
        let window = PromptHeadBurstCache.defaultBurstWindow
        let t1 = start.addingTimeInterval(window * 0.75)
        XCTAssertEqual(cache.head(for: 1, now: t1), head)
        // Past the window counted from the start, but inside the one the first hit began.
        let t2 = t1.addingTimeInterval(window * 0.75)
        XCTAssertEqual(cache.head(for: 1, now: t2), head)
        XCTAssertNil(cache.head(for: 1, now: t2.addingTimeInterval(window + 0.1)))
    }

    func test_storeOverwrites() {
        var cache = PromptHeadBurstCache()
        let now = Date()
        cache.store(head, identityKey: 1, now: now)
        cache.store(other, identityKey: 1, now: now)
        XCTAssertEqual(cache.head(for: 1, now: now), other)
    }

    func test_invalidateClears() {
        var cache = PromptHeadBurstCache()
        let now = Date()
        cache.store(head, identityKey: 1, now: now)
        cache.invalidate()
        XCTAssertNil(cache.head(for: 1, now: now))
    }
}

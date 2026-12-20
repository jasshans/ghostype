import XCTest
@testable import Ghostype

private actor MemoryVocabularyLoadGate {
    private var resultContinuation: CheckedContinuation<[String], Never>?
    private var startedContinuation: CheckedContinuation<Void, Never>?
    private var hasStarted = false

    func waitForResult() async -> [String] {
        await withCheckedContinuation { continuation in
            resultContinuation = continuation
            hasStarted = true
            startedContinuation?.resume()
            startedContinuation = nil
        }
    }

    func waitUntilStarted() async {
        guard !hasStarted else { return }
        await withCheckedContinuation { continuation in
            startedContinuation = continuation
        }
    }

    func finish(with phrases: [String]) {
        resultContinuation?.resume(returning: phrases)
        resultContinuation = nil
    }
}

/// Pins the latest-refresh-wins rule for personalization strength changes.
@MainActor
final class MemoryContextProviderTests: XCTestCase {
    /// Keep app-target objects alive through the app-hosted test runner's teardown.
    private static var retainedProviders: [MemoryContextProvider] = []

    func testOlderStrengthRefreshCannotOverwriteNewerVocabulary() async {
        let gate = MemoryVocabularyLoadGate()
        var strength = PersonalizationStrength.low
        let provider = MemoryContextProvider(
            store: PersistentMemoryStore(),
            isEnabled: { true },
            strength: { strength },
            loadVocabulary: { limit, _ in
                if limit == PersonalizationStrength.low.phraseLimit {
                    return await gate.waitForResult()
                }
                return ["medium strength vocabulary"]
            }
        )
        Self.retainedProviders.append(provider)

        let olderRefresh = Task { await provider.refresh() }
        await gate.waitUntilStarted()

        strength = .medium
        await provider.refresh()
        XCTAssertEqual(provider.cachedVocabulary, ["medium strength vocabulary"])

        await gate.finish(with: ["stale low strength vocabulary"])
        await olderRefresh.value

        XCTAssertEqual(provider.cachedVocabulary, ["medium strength vocabulary"])
    }
}

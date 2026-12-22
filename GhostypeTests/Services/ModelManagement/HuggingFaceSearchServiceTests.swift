import XCTest
@testable import Ghostype

/// Locks the Hugging Face browse state machine's local transitions: a blank query never reaches
/// the network, pagination is gated on a previous page, and reset clears the query. Paths that call
/// the public Hugging Face API are deliberately not exercised here.
@MainActor
final class HuggingFaceSearchServiceTests: XCTestCase {
    /// Production @MainActor classes can crash the app-hosted runner when deallocated (back-deploy
    /// executor shim); quarantine them for the process lifetime.
    private static var retained: [AnyObject] = []

    func test_search_ignoresBlankQueries() {
        let service = makeService()

        for blank in ["", "   ", "\t"] {
            service.searchQuery = blank
            service.search()
            XCTAssertEqual(service.searchState, .idle, "Blank query \"\(blank)\" must not start a search")
        }
    }

    func test_loadMore_isNoOpWithoutMoreResults() {
        let service = makeService()
        service.searchQuery = "qwen"

        service.loadMore()

        XCTAssertFalse(service.isLoadingMore)
        XCTAssertEqual(service.searchState, .idle)
    }

    func test_reset_clearsTheQuery() {
        let service = makeService()
        service.searchQuery = "gemma"

        service.reset()

        XCTAssertEqual(service.searchQuery, "")
        XCTAssertEqual(service.searchState, .idle)
    }

    /// The text field edits `searchQuery` directly, so Load More must not read it.
    func test_loadMore_continuesTheSubmittedSearchAfterTheFieldWasEdited() async throws {
        var requests: [String] = []
        let page = (0..<20).map { HFModelSearchResult(id: "model-\($0)", downloads: 0, likes: 0) }
        let service = HuggingFaceSearchService(searchModels: { query, _, offset in
            requests.append("\(query)@\(offset)")
            return page
        })
        Self.retained.append(service)
        service.searchQuery = "qwen"
        service.search()
        try await waitUntil { service.hasMoreResults }

        service.searchQuery = "gemma"
        service.loadMore()
        try await waitUntil { requests.count == 2 }

        XCTAssertEqual(requests, ["qwen@0", "qwen@20"])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 {
            if condition() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("The search did not settle")
    }

    private func makeService() -> HuggingFaceSearchService {
        let service = HuggingFaceSearchService()
        Self.retained.append(service)
        return service
    }
}

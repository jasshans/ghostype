@testable import Ghostype
import XCTest

nonisolated final class TolerantListDecoderTests: XCTestCase {
    private struct Item: Codable, Equatable { let name: String }

    func testOneBadEntryKeepsTheOthers() {
        let data = Data(#"[{"name":"a"},{"wrong":1},{"name":"c"}]"#.utf8)
        XCTAssertEqual(TolerantListDecoder.decode(Item.self, from: data, label: "test"),
                       [Item(name: "a"), Item(name: "c")])
    }

    func testUnreadableListIsEmpty() {
        XCTAssertEqual(TolerantListDecoder.decode(Item.self, from: Data("nope".utf8), label: "test"), [])
    }
}

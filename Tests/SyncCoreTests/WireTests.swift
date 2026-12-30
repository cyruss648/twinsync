import XCTest
@testable import SyncCore

final class WireTests: XCTestCase {
    func testMarkRoundTrip() throws {
        let snapshot = Snapshot(items: [Mark(id: "a", parent: "@bar", title: "书签")])
        XCTAssertEqual(try JSONDecoder().decode(Snapshot.self, from: JSONEncoder().encode(snapshot)), snapshot)
    }
}

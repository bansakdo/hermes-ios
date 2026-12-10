import XCTest
@testable import Hermes

final class ConversationSelectionTests: XCTestCase {
    func testToggleAddsAndRemoves() {
        var s = ConversationSelection()
        s.toggle("a")
        XCTAssertEqual(s.ids, ["a"])
        XCTAssertEqual(s.count, 1)
        s.toggle("a")
        XCTAssertTrue(s.ids.isEmpty)
    }

    func testSelectAllAndClear() {
        var s = ConversationSelection()
        s.selectAll([conv("a"), conv("b")])
        XCTAssertEqual(s.ids, ["a", "b"])
        s.clear()
        XCTAssertEqual(s.count, 0)
    }

    func testPinActionUnpinWhenAllPinned() {
        var a = conv("a"); a.pinned = true
        var b = conv("b"); b.pinned = true
        XCTAssertEqual(ConversationSelection.pinAction(for: [a, b]), .unpin)
        XCTAssertEqual(ConversationSelection.pinAction(for: [a, conv("c")]), .pin)
        XCTAssertEqual(ConversationSelection.pinAction(for: []), .pin)
    }
}

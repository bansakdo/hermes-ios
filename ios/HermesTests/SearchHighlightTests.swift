import XCTest
import SwiftUI
@testable import Hermes

final class SearchHighlightTests: XCTestCase {
    private func highlighted(_ a: AttributedString) -> [String] {
        a.runs.compactMap { $0.backgroundColor != nil ? String(a[$0.range].characters) : nil }
    }

    func testHighlightAllMatchesCaseInsensitive() {
        let a = SearchHighlight.attributed("Nginx와 nginx", query: "NGINX")
        XCTAssertEqual(highlighted(a), ["Nginx", "nginx"])
        XCTAssertEqual(String(a.characters), "Nginx와 nginx")
    }

    func testHighlightKorean() {
        XCTAssertEqual(highlighted(SearchHighlight.attributed("주 1회 재기동", query: "재기동")), ["재기동"])
    }

    func testHighlightEmptyQueryNoRuns() {
        XCTAssertTrue(highlighted(SearchHighlight.attributed("abc", query: "")).isEmpty)
        XCTAssertTrue(highlighted(SearchHighlight.attributed("abc", query: "  ")).isEmpty)
    }
}

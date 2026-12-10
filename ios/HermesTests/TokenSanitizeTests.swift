import XCTest
@testable import Hermes

final class TokenSanitizeTests: XCTestCase {
    private let hex = String(repeating: "a1", count: 32)

    func testStripsTrailingZshPercentMarker() {
        XCTAssertEqual(AppSettings.sanitizedToken(hex + "%"), hex)
    }

    func testStripsWhitespaceNewlinesAndInvisibleCharacters() {
        XCTAssertEqual(AppSettings.sanitizedToken("  " + hex + "\n"), hex)
        XCTAssertEqual(AppSettings.sanitizedToken(hex + "\u{200B}"), hex)
        XCTAssertEqual(AppSettings.sanitizedToken(hex + "\r\n"), hex)
    }

    func testKeepsTokenCharacters() {
        XCTAssertEqual(AppSettings.sanitizedToken("abc-DEF_123"), "abc-DEF_123")
    }
}

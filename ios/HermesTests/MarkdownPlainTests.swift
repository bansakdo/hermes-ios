import XCTest
@testable import Hermes

final class MarkdownPlainTests: XCTestCase {
    func testPlainStripsMarkers() {
        XCTAssertEqual(MarkdownPlain.text("### 길 위에"), "길 위에")
        XCTAssertEqual(MarkdownPlain.text("**굵게** 와 `코드`"), "굵게 와 코드")
        XCTAssertEqual(MarkdownPlain.text("첫 줄\n둘째 줄"), "첫 줄 둘째 줄")
        XCTAssertEqual(MarkdownPlain.text("- 가\n- 나"), "가 나")
        XCTAssertEqual(MarkdownPlain.text("[문서](https://a.com) 보기"), "문서 보기")
    }

    func testPlainDropsFencesAndTableSyntax() {
        XCTAssertEqual(MarkdownPlain.text("앞\n\n```swift\nlet a = 1\n```\n\n뒤"), "앞 let a = 1 뒤")
        XCTAssertEqual(MarkdownPlain.text("| 이름 | 값 |\n|---|---|\n| a | 1 |"), "이름 값 a 1")
        XCTAssertEqual(MarkdownPlain.text("```py\nprint(1)"), "print(1)")
        XCTAssertEqual(MarkdownPlain.text(""), "")
    }
}

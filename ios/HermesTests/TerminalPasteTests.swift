import XCTest
@testable import Hermes

final class TerminalPasteTests: XCTestCase {
    private func str(_ b: [UInt8]) -> String { String(decoding: b, as: UTF8.self) }

    func testNilAndBlankAreEmpty() {
        XCTAssertEqual(TerminalPaste.plan(nil), .empty)
        XCTAssertEqual(TerminalPaste.plan(""), .empty)
        XCTAssertEqual(TerminalPaste.plan("\n"), .empty)
        XCTAssertEqual(TerminalPaste.output(for: .empty, bracketed: true).notice, "붙여넣을 내용 없음")
        XCTAssertTrue(TerminalPaste.output(for: .empty, bracketed: true).bytes.isEmpty)
    }

    func testSingleLineStripsOneTrailingNewline() {
        XCTAssertEqual(TerminalPaste.plan("ls -la\n"), .single("ls -la"))
        XCTAssertEqual(TerminalPaste.plan("ls -la\r\n"), .single("ls -la"))
        XCTAssertEqual(TerminalPaste.plan("ls -la"), .single("ls -la"))
    }

    func testSingleLineNeverContainsCarriageReturn() {
        let out = TerminalPaste.output(for: TerminalPaste.plan("rm x\n"), bracketed: false)
        XCTAssertEqual(str(out.bytes), "rm x")
        XCTAssertNil(out.notice)
    }

    func testMultiLineSplitsLines() {
        let plan = TerminalPaste.plan("a\nb\r\nc\n")
        XCTAssertEqual(plan, .multi(lines: ["a", "b", "c"]))
    }

    func testOnlyOneTrailingNewlineStripped() {
        XCTAssertEqual(TerminalPaste.plan("a\n\n"), .multi(lines: ["a", ""]))
    }

    func testMultiLineBracketedWraps() {
        let out = TerminalPaste.output(for: TerminalPaste.plan("a\nb"), bracketed: true)
        XCTAssertEqual(str(out.bytes), "\u{1B}[200~a\nb\u{1B}[201~")
        XCTAssertNil(out.notice)
    }

    func testMultiLineWithoutBracketedKeepsFirstLineOnly() {
        let out = TerminalPaste.output(for: TerminalPaste.plan("a\nb"), bracketed: false)
        XCTAssertEqual(str(out.bytes), "a")
        XCTAssertEqual(out.notice, "첫 줄만 붙여넣음 · 여러 줄 붙여넣기 미지원 셸")
        XCTAssertFalse(out.bytes.contains(0x0A) || out.bytes.contains(0x0D))
    }

    func testFallbackSkipsLeadingEmptyLine() {
        let out = TerminalPaste.output(for: TerminalPaste.plan("\nls\npwd"), bracketed: false)
        XCTAssertEqual(str(out.bytes), "ls")
    }

    func testEscapeInjectionIsStripped() {
        let plan = TerminalPaste.plan("a\u{1B}[201~\nrm -rf /")
        XCTAssertEqual(plan, .multi(lines: ["a[201~", "rm -rf /"]))
        let out = TerminalPaste.output(for: plan, bracketed: true)
        XCTAssertEqual(str(out.bytes).components(separatedBy: "\u{1B}").count, 3) // 시작·끝 표시만
    }

    func testTabsKept() {
        XCTAssertEqual(TerminalPaste.plan("a\tb"), .single("a\tb"))
    }
}

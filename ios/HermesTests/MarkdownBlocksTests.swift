import XCTest
@testable import Hermes

final class MarkdownBlocksTests: XCTestCase {
    private func plain(_ s: AttributedString) -> String { String(s.characters) }

    func testHeadingsListsQuote() {
        let blocks = MarkdownBlocks.parse("# 제목\n\n본문 **굵게**\n\n- 가\n- 나\n\n1. 하나\n2. 둘\n\n> 인용")
        XCTAssertEqual(blocks.count, 5)
        guard case .heading(let level, let title) = blocks[0] else { return XCTFail("heading") }
        XCTAssertEqual(level, 1)
        XCTAssertEqual(plain(title), "제목")
        guard case .paragraph(let para) = blocks[1] else { return XCTFail("paragraph") }
        XCTAssertEqual(plain(para), "본문 굵게")
        XCTAssertTrue(para.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        guard case .list(let ordered, _, let items) = blocks[2] else { return XCTFail("list") }
        XCTAssertFalse(ordered)
        XCTAssertEqual(items.count, 2)
        guard case .list(let ordered2, _, let items2) = blocks[3] else { return XCTFail("ordered") }
        XCTAssertTrue(ordered2)
        XCTAssertEqual(items2.count, 2)
        guard case .quote(let inner) = blocks[4], case .paragraph(let q) = inner[0] else { return XCTFail("quote") }
        XCTAssertEqual(plain(q), "인용")
    }

    func testNestedListTwoLevels() {
        let blocks = MarkdownBlocks.parse("- a\n  - b\n  - c\n- d")
        guard case .list(_, _, let items) = blocks[0] else { return XCTFail("list") }
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(items[0].count, 2)
        guard case .list(_, _, let nested) = items[0][1] else { return XCTFail("nested") }
        XCTAssertEqual(nested.count, 2)
    }

    func testCodeBlockLanguageAndText() {
        let blocks = MarkdownBlocks.parse("```swift\nlet a = 1\nlet b = 2\n```")
        XCTAssertEqual(blocks, [.code(language: "swift", text: "let a = 1\nlet b = 2")])
        XCTAssertEqual(MarkdownBlocks.parse("```\nx\n```"), [.code(language: nil, text: "x")])
    }

    func testTableHeaderAndRows() {
        let blocks = MarkdownBlocks.parse("| 이름 | 값 |\n|---|---|\n| a | 1 |\n| b | 2 |")
        guard case .table(let header, let rows) = blocks[0] else { return XCTFail("table") }
        XCTAssertEqual(header.map(plain), ["이름", "값"])
        XCTAssertEqual(rows.map { $0.map(plain) }, [["a", "1"], ["b", "2"]])
    }

    func testUnclosedFenceRendersAsCode() {
        let blocks = MarkdownBlocks.parse("먼저\n\n```py\nprint(1)")
        XCTAssertEqual(blocks.last, .code(language: "py", text: "print(1)"))
        // 닫힌 펜스 뒤의 글은 따로 문단이 된다.
        XCTAssertEqual(MarkdownBlocks.parse("```\na\n```\n뒤").count, 2)
    }

    func testPartialTableFallsBackToText() {
        for partial in ["| a | b |", "| a | b |\n|--"] {
            let blocks = MarkdownBlocks.parse(partial)
            guard case .paragraph = blocks[0] else { return XCTFail("\(partial) → \(blocks)") }
        }
    }

    func testRaggedRowsPadded() {
        let blocks = MarkdownBlocks.parse("| a | b | c |\n|---|---|---|\n| 1 | 2 |\n| 1 | 2 | 3 | 4 |")
        guard case .table(let header, let rows) = blocks[0] else { return XCTFail("\(blocks)") }
        XCTAssertEqual(header.count, 3)
        XCTAssertEqual(rows.map { $0.map(plain) }, [["1", "2", ""], ["1", "2", "3"]])
    }

    func testEmptyCellsKeepTheirColumns() {
        // 첫 머리 칸이 빈 비교 표: 빈 칸이 빠지면 머리가 한 칸씩 왼쪽으로 밀린다.
        let md = "| | A | B |\n|---|---|---|\n| **강점** | 가 | 나 |\n| 연결 |  | 다 |"
        guard case .table(let header, let rows) = MarkdownBlocks.parse(md)[0] else { return XCTFail("table") }
        XCTAssertEqual(header.map(plain), ["", "A", "B"])
        XCTAssertEqual(rows.map { $0.map(plain) }, [["강점", "가", "나"], ["연결", "", "다"]])
    }

    func testHeaderOnlyTableIsTableWithNoRows() {
        let blocks = MarkdownBlocks.parse("| a | b |\n|---|---|")
        guard case .table(let header, let rows) = blocks[0] else { return XCTFail("\(blocks)") }
        XCTAssertEqual(header.map(plain), ["a", "b"])
        XCTAssertTrue(rows.isEmpty)
    }

    func testCodeBlockInsideListAndQuote() {
        let list = MarkdownBlocks.parse("- 항목\n\n  ```sh\n  ls\n  ```")
        guard case .list(_, _, let items) = list[0] else { return XCTFail("list") }
        XCTAssertEqual(items[0].last, .code(language: "sh", text: "ls"))
        let quote = MarkdownBlocks.parse("> ```\n> x\n> ```")
        guard case .quote(let inner) = quote[0] else { return XCTFail("quote") }
        XCTAssertEqual(inner, [.code(language: nil, text: "x")])
    }

    func testOrderedListKeepsStartNumber() {
        guard case .list(true, let start, let items) = MarkdownBlocks.parse("3. c\n4. d")[0] else { return XCTFail("list") }
        XCTAssertEqual(start, 3)
        XCTAssertEqual(items.count, 2)
    }

    func testUnclosedFenceInsideListIsCode() {
        let blocks = MarkdownBlocks.parse("- x\n  ```\n  code")
        guard case .list(_, _, let items) = blocks[0] else { return XCTFail("list") }
        XCTAssertEqual(items[0].last, .code(language: nil, text: "code"))
    }

    func testSoftAndHardLineBreaksStayVisible() {
        for source in ["l1\nl2", "l1  \nl2"] {
            guard case .paragraph(let text) = MarkdownBlocks.parse(source)[0] else { return XCTFail("paragraph") }
            XCTAssertEqual(plain(text), "l1\nl2", source)
        }
    }

    func testSyntheticParagraphDoesNotMergeAcrossBlocks() {
        // 인라인 서식이 섞인 문단 둘이 하나로 합쳐지지 않는다.
        let blocks = MarkdownBlocks.parse("a **b**\n\n# h\n\nc *d*")
        XCTAssertEqual(blocks.count, 3)
    }

    func testAnswerContentSpokenCodesAndLinks() {
        let md = "소개 [A](https://a.com/x) [A2](https://a.com/y) [N](ftp://f.com) [A](https://a.com/x)\n\n```\n1\n2\n```\n\n| h | i |\n|---|---|\n| 1 | 2 |"
        let content = AnswerContent(blocks: MarkdownBlocks.parse(md))
        XCTAssertEqual(content.codes, ["1\n2"])
        XCTAssertEqual(content.links.map(\.absoluteString), ["https://a.com/x", "https://a.com/y"])
        XCTAssertTrue(content.spoken.contains("코드 블록 · 2줄"))
        XCTAssertTrue(content.spoken.contains("h, i"))
        XCTAssertFalse(content.spoken.contains("```"))
    }

    func testOnlySafeSchemesAreOpenable() {
        XCTAssertTrue(AnswerContent.isOpenable(URL(string: "https://a.com")!))
        XCTAssertTrue(AnswerContent.isOpenable(URL(string: "mailto:a@b.c")!))
        XCTAssertFalse(AnswerContent.isOpenable(URL(string: "javascript:alert(1)")!))
        XCTAssertFalse(AnswerContent.isOpenable(URL(string: "tel:1")!))
    }

    func testLinksKeepURL() {
        let blocks = MarkdownBlocks.parse("[문서](https://example.com/a)")
        guard case .paragraph(let text) = blocks[0] else { return XCTFail("paragraph") }
        XCTAssertEqual(text.runs.first?.link, URL(string: "https://example.com/a"))
        XCTAssertEqual(plain(text), "문서")
    }

    func testRuleAndEmpty() {
        XCTAssertEqual(MarkdownBlocks.parse("a\n\n---\n\nb").count, 3)
        XCTAssertEqual(MarkdownBlocks.parse("a\n\n---\n\nb")[1], .rule)
        XCTAssertEqual(MarkdownBlocks.parse(""), [])
    }

    func testCursorGoesAtEndOfLastBlock() {
        let cursor = AttributedString(" ▍")
        let blocks = MarkdownBlocks.parse("- a\n- b")
        let withCursor = MarkdownBlocks.appendingCursor(blocks, cursor: cursor)
        guard case .list(_, _, let items) = withCursor[0], case .paragraph(let last) = items[1][0] else { return XCTFail("list") }
        XCTAssertEqual(plain(last), "b ▍")
        let code = MarkdownBlocks.appendingCursor(MarkdownBlocks.parse("```\nx\n```"), cursor: cursor)
        XCTAssertEqual(code.count, 2)
    }
}

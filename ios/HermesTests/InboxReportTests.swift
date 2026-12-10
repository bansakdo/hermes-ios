import XCTest
@testable import Hermes

/// 편지함 리포트 시스템 메시지(`📥 제목\n\n본문`) 나누기, 시스템 메시지 모양 고르기, 긴 리포트 접기 판정, 리포트 본문 파싱.
final class InboxReportTests: XCTestCase {
    private static let nasBody = """
    # 🔍 NAS NFS 마운트 감시 오류 분석

    - **무엇이 실패했나**: media, files, docs, archive 공유 4개를 확인하지 못해 감시 작업이 종료 코드 1로 끝났습니다.
    - **원인 추정 (확신도: 높음)**: NAS 응답이 느려 `ls`가 10초를 넘겨도 끝나지 않았습니다.

    ## 해결 방법 제안
    - **[위험도 낮음]** 감시 시간 제한을 30초로 늘리기
    """

    private func message(_ role: Role, _ content: String) -> ChatMessage {
        ChatMessage(id: "m", chatId: "c", role: role, content: content, status: .final,
                    createdAt: "2026-11-20T09:00:00.000000+09:00", updatedAt: "2026-11-20T09:00:00.000000+09:00",
                    clientMsgId: nil)
    }

    // MARK: 나누기

    func testParsesTitleAndBodyAfterBlankLine() {
        let report = InboxReport.parse("📥 NAS NFS 마운트 감시 실패 분석\n\n" + Self.nasBody)
        XCTAssertEqual(report?.title, "NAS NFS 마운트 감시 실패 분석")
        XCTAssertEqual(report?.body, Self.nasBody)
    }

    func testTitleOnlyHasEmptyBody() {
        XCTAssertEqual(InboxReport.parse("📥 아침 뉴스 요약"), InboxReport(title: "아침 뉴스 요약", body: ""))
        XCTAssertEqual(InboxReport.parse("📥 아침 뉴스 요약\n\n"), InboxReport(title: "아침 뉴스 요약", body: ""))
    }

    func testBodyWithoutBlankLineStillSplitsAtFirstLine() {
        XCTAssertEqual(InboxReport.parse("📥 제목\n본문 한 줄"), InboxReport(title: "제목", body: "본문 한 줄"))
    }

    func testBodyKeepsInnerBlankLinesAndIndentedCode() {
        let body = "첫 문단\n\n```\n  ls /mnt/nas\n```"
        XCTAssertEqual(InboxReport.parse("📥 제목\n\n" + body)?.body, body)
    }

    func testBodyStartingWithIndentedCodeKeepsFirstIndent() {
        XCTAssertEqual(InboxReport.parse("📥 제목\n\n    ls /mnt/nas\n    df -h\n\n")?.body, "    ls /mnt/nas\n    df -h")
    }

    func testCRLFContent() {
        let report = InboxReport.parse("📥 제목\r\n\r\n- 첫째\r\n- 둘째\r\n")
        XCTAssertEqual(report?.title, "제목")
        XCTAssertEqual(report?.body, "- 첫째\r\n- 둘째")
        guard case .list(false, _, let items) = AnswerContent(markdown: report?.body ?? "").blocks.first else {
            return XCTFail("CRLF 본문도 목록으로 읽힌다")
        }
        XCTAssertEqual(items.count, 2)
    }

    func testContentWithoutPrefixIsNotAReport() {
        XCTAssertNil(InboxReport.parse("답변 중단됨"))
        XCTAssertNil(InboxReport.parse("이 메시지는 새 대화로 이동됨"))
        XCTAssertNil(InboxReport.parse("📥제목\n\n본문"), "머리 뒤 공백이 없으면 리포트가 아니다")
        XCTAssertNil(InboxReport.parse(" 📥 제목\n\n본문"), "맨 앞이 아니면 리포트가 아니다")
        XCTAssertNil(InboxReport.parse(""))
    }

    func testSpokenHeader() {
        XCTAssertEqual(InboxReport(title: "NAS 점검", body: "").spokenHeader, "편지함에서 가져옴, NAS 점검")
        XCTAssertEqual(InboxReport(title: "", body: "x").spokenHeader, "편지함에서 가져옴")
    }

    // MARK: 시스템 메시지 모양

    func testSystemReportBecomesCard() {
        XCTAssertEqual(SystemMessageStyle.of(message(.system, "📥 제목\n\n본문")),
                       .report(InboxReport(title: "제목", body: "본문")))
    }

    func testShortSystemNoticesStayNotices() {
        XCTAssertEqual(SystemMessageStyle.of(message(.system, ChatStore.stoppedText)), .notice(stop: true))
        XCTAssertEqual(SystemMessageStyle.of(message(.system, "이 메시지는 새 대화로 이동됨")), .notice(stop: false))
    }

    func testNonSystemMessagesHaveNoSystemStyle() {
        XCTAssertNil(SystemMessageStyle.of(message(.assistant, "📥 제목\n\n본문")))
        XCTAssertNil(SystemMessageStyle.of(message(.user, "📥 제목\n\n본문")))
    }

    // MARK: 접기

    func testCollapsesOnlyWhenMoreThanOneLineOverLimit() {
        let line: CGFloat = 29, limit = 29 * ReportCollapse.collapsedLines
        XCTAssertFalse(ReportCollapse.isLong(contentHeight: 0, collapsedHeight: limit, lineHeight: line))
        XCTAssertFalse(ReportCollapse.isLong(contentHeight: limit, collapsedHeight: limit, lineHeight: line))
        XCTAssertFalse(ReportCollapse.isLong(contentHeight: limit + line, collapsedHeight: limit, lineHeight: line))
        XCTAssertTrue(ReportCollapse.isLong(contentHeight: limit + line + 1, collapsedHeight: limit, lineHeight: line))
    }

    func testClippedUntilMeasuredSoRowsDoNotFlashFullHeight() {
        let line: CGFloat = 29, limit = 29 * ReportCollapse.collapsedLines
        func clipped(_ expanded: Bool, _ h: CGFloat?) -> Bool {
            ReportCollapse.isClipped(expanded: expanded, measuredHeight: h, collapsedHeight: limit, lineHeight: line)
        }
        XCTAssertTrue(clipped(false, nil), "재기 전에는 잘라 둔다")
        XCTAssertTrue(clipped(false, limit * 3))
        XCTAssertFalse(clipped(false, limit / 2), "짧은 리포트는 자르지 않는다")
        XCTAssertFalse(clipped(true, nil), "펼친 카드는 재기 전에도 전체")
        XCTAssertFalse(clipped(true, limit * 3))
    }

    func testToggleShownForLongOrExpandedOnly() {
        let line: CGFloat = 29, limit = 29 * ReportCollapse.collapsedLines
        func toggle(_ expanded: Bool, _ h: CGFloat?) -> Bool {
            ReportCollapse.showsToggle(expanded: expanded, measuredHeight: h, collapsedHeight: limit, lineHeight: line)
        }
        XCTAssertFalse(toggle(false, nil), "재기 전에는 버튼·흐림 없음")
        XCTAssertFalse(toggle(false, limit / 2))
        XCTAssertTrue(toggle(false, limit * 3))
        XCTAssertTrue(toggle(true, nil), "다시 만들어진 펼친 카드는 바로 `접기`")
    }

    // MARK: 카드 안 제목 크기

    func testCompactHeadingsAreOneStepSmaller() {
        XCTAssertEqual(MarkdownStyle.headingFont(level: 1, compact: true), .title3.weight(.semibold))
        XCTAssertEqual(MarkdownStyle.headingFont(level: 2, compact: true), .headline)
        // H3 이하는 본문보다 작아지지 않는다.
        XCTAssertEqual(MarkdownStyle.headingFont(level: 3, compact: true), .body.weight(.semibold))
        XCTAssertEqual(MarkdownStyle.headingFont(level: 5, compact: true), .body.weight(.semibold))
    }

    func testNormalHeadingsKeepChatSizes() {
        XCTAssertEqual(MarkdownStyle.headingFont(level: 1, compact: false), .title2.bold())
        XCTAssertEqual(MarkdownStyle.headingFont(level: 2, compact: false), .title3.bold())
        XCTAssertEqual(MarkdownStyle.headingFont(level: 3, compact: false), .headline)
    }

    // MARK: 본문 렌더링(편지함 상세와 카드가 같이 쓰는 답변 파서)

    func testReportBodyRendersHeadingsAndListsNotRawMarkers() throws {
        let blocks = AnswerContent(markdown: Self.nasBody).blocks
        XCTAssertEqual(blocks.count, 4)
        guard case .heading(1, let h1) = blocks[0] else { return XCTFail("첫 블록은 제목") }
        XCTAssertEqual(String(h1.characters), "🔍 NAS NFS 마운트 감시 오류 분석")
        guard case .list(false, _, let items) = blocks[1] else { return XCTFail("둘째 블록은 글머리 목록") }
        XCTAssertEqual(items.count, 2)
        guard case .paragraph(let first) = items[0].first else { return XCTFail("목록 항목은 문단") }
        XCTAssertTrue(String(first.characters).hasPrefix("무엇이 실패했나: media"), "글머리 기호(- )와 ** 가 글에 남지 않는다")
        XCTAssertTrue(first.runs.contains { $0.inlinePresentationIntent?.contains(.stronglyEmphasized) == true })
        guard case .paragraph(let second) = items[1].first else { return XCTFail("목록 항목은 문단") }
        XCTAssertTrue(second.runs.contains { $0.inlinePresentationIntent?.contains(.code) == true && String(second[$0.range].characters) == "ls" })
        guard case .heading(2, let h2) = blocks[2] else { return XCTFail("셋째 블록은 소제목") }
        XCTAssertEqual(String(h2.characters), "해결 방법 제안")
    }
}

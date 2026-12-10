// 구현 목적: 목록 칸 값(ChatRowModel) 단위 테스트: 칸 순서·특수 칸(이전 메시지 더 보기·입력 중), 칸별 화면 상태, 짐작 높이,
// 그리고 다시 구성할 칸 계산(스트리밍 조각은 한 칸만, 강조·펼침은 그 칸만, 새로 생긴 칸은 넣기로).
import XCTest
@testable import Hermes

final class ChatRowModelTests: XCTestCase {
    private func message(_ id: String, _ role: Role, content: String? = nil, status: Status = .final,
                         promptId: String? = nil, at: Int) -> ChatMessage {
        let t = String(format: "2026-11-26T09:00:%02d.000000+09:00", at)
        var m = ChatMessage(id: id, chatId: "c_1", role: role, content: content ?? id, status: status,
                            createdAt: t, updatedAt: t, clientMsgId: nil)
        m.promptId = promptId
        if role == .tool { m.tool = ToolCall(name: "terminal", status: "ok") }
        return m
    }

    private var q1: ChatMessage { message("q1", .user, at: 1) }
    private var t1: ChatMessage { message("t1", .tool, at: 2) }
    private var a1: ChatMessage { message("a1", .assistant, at: 3) }
    private var q2: ChatMessage { message("q2", .user, at: 4) }

    private var activity: TurnActivity {
        TurnActivity(id: "t1", finalId: "a1", messages: [t1], reasoning: nil, reasoningMs: nil, toolCount: 1, failedCount: 0, elapsedMs: nil)
    }

    private var items: [ChatListItem] {
        [.message(q1, hideReasoning: false), .activity(activity), .message(a1, hideReasoning: true), .message(q2, hideReasoning: false)]
    }

    // MARK: - 칸 만들기

    func testRowsKeepItemOrderAndAddSpecialRowsAtTheEdges() {
        let rows = ChatRowModel.rows(items: items, hasOlder: true, loadingOlder: true, typing: true)
        XCTAssertEqual(rows.map(\.id), ["chat.loadOlder", "q1", "activity:t1", "a1", "q2", "chat.typing"])
        XCTAssertEqual(rows.first?.content, .loadOlder(loading: true))
        XCTAssertFalse(rows.first!.isRegular)
        XCTAssertFalse(rows.last!.isRegular)
        XCTAssertTrue(rows[1].isRegular && rows[2].isRegular)
        XCTAssertEqual(ChatRowModel.rows(items: items).map(\.id), ["q1", "activity:t1", "a1", "q2"], "기본은 특수 칸 없음")
    }

    /// 창이 최신에 붙지 않았으면 맨 아래(입력 중 표시 앞)에 `이후 메시지 더 보기` 칸.
    func testLoadNewerRowSitsAtTheBottomWhenWindowHasNewer() {
        let rows = ChatRowModel.rows(items: items, hasNewer: true, loadingNewer: true)
        XCTAssertEqual(rows.map(\.id), ["q1", "activity:t1", "a1", "q2", "chat.loadNewer"])
        XCTAssertEqual(rows.last?.content, .loadNewer(loading: true))
        XCTAssertFalse(rows.last!.isRegular, "앵커가 되지 않는다")
        XCTAssertEqual(rows.last?.estimatedHeight, 44)
        XCTAssertTrue(rows.last!.messages.isEmpty)
    }

    func testNewTurnQuestionsGetExtraSpacing() {
        let rows = ChatRowModel.rows(items: items)
        XCTAssertEqual(rows.filter(\.isTurnStart).map(\.id), ["q2"], "첫 질문은 빼고 새 턴을 여는 질문만")
    }

    /// 창 위에 앞 기록이 더 있으면 첫 질문도 새 턴이다(앞 페이지가 붙어도 그 칸 높이가 바뀌지 않는다).
    func testFirstQuestionIsATurnStartWhenOlderHistoryExists() {
        let rows = ChatRowModel.rows(items: items, hasOlder: true)
        XCTAssertEqual(rows.filter(\.isTurnStart).map(\.id), ["q1", "q2"])
    }

    func testScreenStateGoesOnlyToTheRowThatContainsIt() {
        let rows = ChatRowModel.rows(items: items, highlightedId: "t1", expandedTurns: ["t1"], expandedReports: ["a1", "zz"])
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0) })
        XCTAssertEqual(byId["activity:t1"]?.highlightedId, "t1", "묶음 안 메시지 강조는 묶음 칸에")
        XCTAssertNil(byId["q1"]?.highlightedId)
        XCTAssertEqual(byId["activity:t1"]?.expanded, true)
        XCTAssertEqual(byId["a1"]?.expandedReports, ["a1"])
        XCTAssertEqual(byId["q1"]?.expandedReports, [])
    }

    func testRevisingPlanGoesToTheRowWithThatPrompt() {
        let plan = message("p1", .assistant, promptId: "pr_1", at: 5)
        let rows = ChatRowModel.rows(items: [.message(q1, hideReasoning: false), .message(plan, hideReasoning: false)],
                                     revisingPlan: "pr_1")
        XCTAssertNil(rows[0].revisingPlan)
        XCTAssertEqual(rows[1].revisingPlan, "pr_1")
    }

    func testDuplicateIdsKeepTheFirstRow() {
        let rows = ChatRowModel.rows(items: [.message(q1, hideReasoning: false), .message(q1, hideReasoning: true)])
        XCTAssertEqual(rows.map(\.id), ["q1"])
    }

    func testEstimatedHeights() {
        let rows = ChatRowModel.rows(items: items, hasOlder: true)
        let byId = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.estimatedHeight) })
        XCTAssertEqual(byId["q1"], 60, "질문")
        XCTAssertEqual(byId["activity:t1"], 44, "도구 묶음")
        XCTAssertEqual(byId["a1"], 240, "답")
        XCTAssertEqual(ChatRowModel.rows(items: [.message(t1, hideReasoning: false)]).first?.estimatedHeight, 44, "도구")
    }

    // MARK: - 다시 구성할 칸

    func testStreamingChunkReconfiguresOnlyTheGrowingAnswer() {
        let before = ChatRowModel.rows(items: items)
        var growing = a1
        growing.content += " 다음 조각"
        growing.status = .streaming
        let after = ChatRowModel.rows(items: [items[0], items[1], .message(growing, hideReasoning: true), items[3]])
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: before, new: after), ["a1"])
    }

    func testHighlightReconfiguresTheRowsItEntersAndLeaves() {
        let plain = ChatRowModel.rows(items: items)
        let lit = ChatRowModel.rows(items: items, highlightedId: "q1")
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: plain, new: lit), ["q1"])
        let moved = ChatRowModel.rows(items: items, highlightedId: "t1")
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: lit, new: moved), ["q1", "activity:t1"])
    }

    func testExpandingATurnReconfiguresThatGroup() {
        let folded = ChatRowModel.rows(items: items)
        let open = ChatRowModel.rows(items: items, expandedTurns: ["t1"])
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: folded, new: open), ["activity:t1"])
    }

    func testInsertedOrRemovedRowsAreNotReconfigured() {
        let before = ChatRowModel.rows(items: Array(items.prefix(3)))
        let after = ChatRowModel.rows(items: items, typing: true)
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: before, new: after), [], "q2·입력 중은 넣기, 나머지는 그대로")
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: after, new: before), [], "지우기도 다시 구성이 아니다")
    }

    func testContextChangeReconfiguresEveryRow() {
        let before = ChatRowModel.rows(items: items)
        let after = ChatRowModel.rows(items: items, context: ChatRowContext(canReadAloud: false))
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: before, new: after), ["q1", "activity:t1", "a1", "q2"])
    }
}

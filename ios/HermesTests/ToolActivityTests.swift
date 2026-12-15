// 구현 목적: 도구 활동 줄(ToolActivity) 단위 테스트: 잇단 도구 메시지를 한 묶음(ToolRun)으로 모으기(경계·옛 도구 줄·그룹 질문 줄),
// 도는 중 문구(도구 종류별, 긴 명령 자르기), 요약 글(모두 성공·실패·승인 대기), `생각 중` 고르기와 입력 중 칸 하나로 합치기.
import XCTest
@testable import Hermes

final class ToolActivityTests: XCTestCase {
    private let t0 = "2026-12-15T09:00:00.000000+09:00"

    private func msg(_ id: String, _ role: Role, status: Status = .final, content: String? = nil,
                     author: String? = nil, promptId: String? = nil, dispatch: String? = nil) -> ChatMessage {
        var m = ChatMessage(id: id, chatId: "c_1", role: role, content: content ?? id, status: status,
                            createdAt: t0, updatedAt: t0, clientMsgId: nil)
        m.authorProfile = author
        m.promptId = promptId
        m.dispatchState = dispatch
        return m
    }

    private func tool(_ id: String, _ status: String = "ok", name: String = "terminal", summary: String? = nil,
                      args: String? = nil, result: String? = nil, durationMs: Int? = nil, author: String? = nil) -> ChatMessage {
        var m = msg(id, .tool, author: author)
        m.tool = ToolCall(name: name, summary: summary, args: args, status: status, durationMs: durationMs, result: result)
        return m
    }

    private func items(_ messages: [ChatMessage]) -> [ChatListItem] { messages.map { .message($0, hideReasoning: false) } }

    /// 비교용 모양: 메시지는 id, 도구 묶음은 `{id,id}`(도는 중이면 `{id,id}*`), 턴 묶음은 `[..]`.
    private func shape(_ list: [ChatListItem]) -> [String] {
        list.map {
            switch $0 {
            case let .message(m, _): m.id
            case let .activity(a): "[" + a.messages.map(\.id).joined(separator: ",") + "]"
            case let .tools(run): "{" + run.messages.map(\.id).joined(separator: ",") + "}" + (run.live ? "*" : "")
            }
        }
    }

    private func call(_ name: String, summary: String? = nil, args: String? = nil, status: String = "running") -> ToolCall {
        ToolCall(name: name, summary: summary, args: args, status: status)
    }

    // MARK: - 묶기

    func testConsecutiveToolsBetweenOtherMessagesFormOneRun() {
        let list = items([msg("u", .user), tool("t1"), tool("t2"), msg("a1", .assistant), tool("t3"), msg("a2", .assistant)])
        XCTAssertEqual(shape(ToolActivity.items(list, active: false)), ["u", "{t1,t2}", "a1", "{t3}", "a2"])
    }

    func testRunIdIsStableFromTheFirstTool() {
        let one = ToolActivity.items(items([msg("u", .user), tool("t1")]), active: true)
        let two = ToolActivity.items(items([msg("u", .user), tool("t1"), tool("t2")]), active: true)
        XCTAssertEqual(one.last?.id, "tools:t1")
        XCTAssertEqual(two.last?.id, "tools:t1", "도구가 늘어도 같은 칸")
    }

    func testLegacyToolRowsJoinTheRun() {
        let legacy = msg("lt", .tool, content: "옛 도구 줄")
        let list = items([msg("u", .user), tool("t1"), legacy, tool("t2")])
        XCTAssertEqual(shape(ToolActivity.items(list, active: false)), ["u", "{t1,lt,t2}"])
    }

    func testTurnActivityItemsAreLeftAlone() {
        let activity = TurnActivity(id: "t1", finalId: "a", messages: [tool("t1")], reasoning: nil, reasoningMs: nil,
                                    toolCount: 1, failedCount: 0, elapsedMs: nil)
        let list: [ChatListItem] = [.message(msg("u", .user), hideReasoning: false), .activity(activity),
                                    .message(msg("a", .assistant), hideReasoning: true)]
        XCTAssertEqual(shape(ToolActivity.items(list, active: false)), ["u", "[t1]", "a"])
    }

    func testGroupAskLinesStayOutsideTheRunAndAuthorsSplitRuns() {
        let ask = tool("ask", name: "group_ask", args: #"{"member": "coder"}"#, author: "host")
        let list = items([msg("u", .user), tool("h1", author: "host"), ask, tool("h2", author: "host"),
                          tool("c1", author: "coder"), tool("c2", author: "coder")])
        let grouped = ToolActivity.items(list, active: false, isGroup: true)
        XCTAssertEqual(shape(grouped), ["u", "{h1}", "ask", "{h2}", "{c1,c2}"])
        if case let .tools(run) = grouped.last { XCTAssertEqual(run.author, "coder") } else { XCTFail() }
        // 그룹이 아니면 같은 도구도 묶음에 든다(질문 줄은 그룹에서만 따로 보인다).
        XCTAssertEqual(shape(ToolActivity.items(list, active: false)), ["u", "{h1,ask,h2,c1,c2}"])
    }

    func testFailedGroupAskIsAnOrdinaryToolInTheRun() {
        let ask = tool("ask", "failed", name: "group_ask", args: #"{"member": "coder"}"#, author: "host")
        let list = items([tool("h1", author: "host"), ask])
        XCTAssertEqual(shape(ToolActivity.items(list, active: false, isGroup: true)), ["{h1,ask}"])
    }

    func testToolsWithPromptsStayAsMessages() {
        let list = items([tool("t1"), msg("p", .tool, promptId: "p_1")])
        XCTAssertEqual(shape(ToolActivity.items(list, active: false)), ["{t1}", "p"])
    }

    // MARK: - 도는 중

    func testRunIsLiveWhileAToolRunsOrWhileAnsweringAtTheBottom() {
        let running = items([msg("u", .user), tool("t1"), tool("t2", "running")])
        XCTAssertEqual(shape(ToolActivity.items(running, active: false)), ["u", "{t1,t2}*"], "도는 도구가 있으면 도는 중")
        let between = items([msg("u", .user), tool("t1"), tool("t2")])
        XCTAssertEqual(shape(ToolActivity.items(between, active: true)), ["u", "{t1,t2}*"], "도구 사이(답변 중): 생각 중")
        XCTAssertEqual(shape(ToolActivity.items(between, active: false)), ["u", "{t1,t2}"], "끝남: 요약 줄")
    }

    func testEarlierRunIsSettledOnceSomethingFollows() {
        let list = items([msg("u", .user), tool("t1"), msg("a1", .assistant), tool("t2")])
        XCTAssertEqual(shape(ToolActivity.items(list, active: true)), ["u", "{t1}", "a1", "{t2}*"])
        let answer = items([msg("u", .user), tool("t1"), msg("a", .assistant, status: .streaming)])
        XCTAssertEqual(shape(ToolActivity.items(answer, active: true)), ["u", "{t1}", "a"], "답이 나오기 시작하면 요약")
    }

    func testQueuedOrLocalQuestionAfterTheRunKeepsItLive() {
        var local = msg("ul", .user)
        local.clientMsgId = "ul"
        let queued = msg("uq", .user, dispatch: "queued")
        let list = items([msg("u", .user), tool("t1"), queued, local])
        XCTAssertEqual(shape(ToolActivity.items(list, active: true)), ["u", "{t1}*", "uq", "ul"])
        let delivered = items([msg("u", .user), tool("t1"), msg("u2", .user, dispatch: "delivered")])
        XCTAssertEqual(shape(ToolActivity.items(delivered, active: true)), ["u", "{t1}", "u2"], "새 턴이 시작됐다")
    }

    func testLivePhraseFollowsTheRunningToolElseThinking() {
        var run = ToolRun(id: "t1", messages: [tool("t1", name: "read_file", summary: "read_file /etc/hermes/config.yaml"),
                                               tool("t2", "running", name: "web_search", summary: "web_search mcp 서버 목록")],
                          live: true)
        XCTAssertEqual(ToolActivity.livePhrase(run), "웹에서 검색 중 · mcp 서버 목록")
        run.messages[1].tool?.status = "ok"
        XCTAssertEqual(ToolActivity.livePhrase(run), "생각 중")
        XCTAssertEqual(ToolActivity.thinking, "생각 중")
    }

    // MARK: - 문구

    func testPhrasePerToolKind() {
        XCTAssertEqual(ToolActivity.phrase(call("read_file", summary: "read_file /srv/hermes/config.yaml")), "config.yaml 읽는 중")
        XCTAssertEqual(ToolActivity.phrase(call("read_file", args: #"{"path": "notes/todo.md"}"#)), "todo.md 읽는 중")
        XCTAssertEqual(ToolActivity.phrase(call("read_file")), "파일 읽는 중")
        XCTAssertEqual(ToolActivity.phrase(call("search_files", summary: "search_files mcp_servers")), "파일 검색 중 · mcp_servers")
        XCTAssertEqual(ToolActivity.phrase(call("search_files")), "파일 검색 중")
        XCTAssertEqual(ToolActivity.phrase(call("web_search", summary: "web_search hermes agent")), "웹에서 검색 중 · hermes agent")
        XCTAssertEqual(ToolActivity.phrase(call("web_search")), "웹에서 검색 중")
        XCTAssertEqual(ToolActivity.phrase(call("web_extract", summary: "web_extract https://docs.example.com/a/b")),
                       "docs.example.com 읽는 중")
        XCTAssertEqual(ToolActivity.phrase(call("web_extract")), "웹 페이지 읽는 중")
        XCTAssertEqual(ToolActivity.phrase(call("terminal", summary: "terminal hermes mcp list", args: #"{"command": "hermes mcp list"}"#)),
                       "명령 실행 중 · hermes mcp list")
        XCTAssertEqual(ToolActivity.phrase(call("terminal")), "명령 실행 중")
        XCTAssertEqual(ToolActivity.phrase(call("patch", summary: "patch ios/App.swift")), "App.swift 수정 중")
        XCTAssertEqual(ToolActivity.phrase(call("write_file", args: #"{"path": "out/report.md", "content": "x"}"#)), "report.md 쓰는 중")
        XCTAssertEqual(ToolActivity.phrase(call("kanban_create", summary: "kanban_create 할 일")), "칸반 카드 생성 실행 중")
        XCTAssertEqual(ToolActivity.phrase(call("mcp__notion__search")), "MCP 도구 실행 중")
        XCTAssertEqual(ToolActivity.phrase(call("frobnicate_widget")), "frobnicate widget 실행 중")
    }

    func testLongCommandIsCutToOneLine() {
        let long = "cd /srv/hermes && " + String(repeating: "grep -rn needle . | ", count: 10) + "head"
        let args = String(data: try! JSONSerialization.data(withJSONObject: ["command": long + "\nsecond line"]), encoding: .utf8)!
        let phrase = ToolActivity.phrase(call("terminal", args: args))
        XCTAssertTrue(phrase.hasPrefix("명령 실행 중 · cd /srv/hermes && grep"), phrase)
        XCTAssertTrue(phrase.hasSuffix("…"), phrase)
        XCTAssertFalse(phrase.contains("\n"))
        XCTAssertFalse(phrase.contains("second line"))
        XCTAssertLessThanOrEqual(phrase.count, "명령 실행 중 · ".count + ToolActivity.detailLimit)
        // 여러 줄 명령의 첫 줄이 비면 다음 줄, 겹친 공백은 하나로.
        let spaced = String(data: try! JSONSerialization.data(withJSONObject: ["command": "\n  ls    -la\nrm x"]), encoding: .utf8)!
        XCTAssertEqual(ToolActivity.phrase(call("terminal", args: spaced)), "명령 실행 중 · ls -la")
    }

    // MARK: - 요약

    private func run(_ messages: [ChatMessage], live: Bool = false) -> ToolRun { ToolRun(id: messages[0].id, messages: messages, live: live) }

    private let staged = #"{"staged": true, "message": "승인 대기"}"#

    func testSummaryTextAllOkFailedAndStaged() {
        XCTAssertEqual(ToolActivity.summaryText(run([tool("t1"), tool("t2")])), "도구 2개")
        let failed = run([tool("t1"), tool("t2", "failed"), tool("t3"), tool("t4", "failed")])
        XCTAssertEqual(ToolActivity.summaryText(failed), "도구 4개 · 실패 2")
        XCTAssertEqual(ToolActivity.summaryParts(failed).map(\.isWarning), [false, true])
        let memory = run([tool("t1"), tool("m", name: "memory", result: staged)])
        XCTAssertEqual(ToolActivity.summaryText(memory), "도구 2개 · 승인 대기 1")
        XCTAssertEqual(ToolActivity.summaryParts(memory).map(\.isWarning), [false, false])
        let both = run([tool("t1", "failed"), tool("m", name: "memory", result: staged)])
        XCTAssertEqual(ToolActivity.summaryText(both), "도구 2개 · 실패 1 · 승인 대기 1")
        XCTAssertEqual(ToolActivity.summaryText(run([msg("lt", .tool, content: "옛 줄")])), "도구 1개", "옛 도구 줄도 센다")
    }

    func testAccessibilityLabelAndHint() {
        let failed = run([tool("t1"), tool("t2", "failed"), tool("t3"), tool("t4")])
        XCTAssertEqual(ToolActivity.accessibilityLabel(failed), "도구 4개, 실패 1")
        XCTAssertEqual(ToolActivity.accessibilityHint(expanded: false), "내역 펼치기")
        XCTAssertEqual(ToolActivity.accessibilityHint(expanded: true), "내역 접기")
        let live = run([tool("t1"), tool("t2", "running", name: "read_file", summary: "read_file a/config.yaml")], live: true)
        XCTAssertEqual(ToolActivity.accessibilityLabel(live), "config.yaml 읽는 중, 도구 2개")
    }

    func testAnnouncementThrottle() {
        var throttle = AnnouncementThrottle(interval: 3)
        let t = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(throttle.shouldAnnounce(at: t))
        XCTAssertFalse(throttle.shouldAnnounce(at: t.addingTimeInterval(1)), "3초 안에는 다시 알리지 않는다")
        XCTAssertFalse(throttle.shouldAnnounce(at: t.addingTimeInterval(2.9)))
        XCTAssertTrue(throttle.shouldAnnounce(at: t.addingTimeInterval(3.1)))
        XCTAssertFalse(throttle.shouldAnnounce(at: t.addingTimeInterval(4)), "마지막 알림부터 다시 센다")
    }

    // MARK: - 멈춘·끊긴 턴에 남은 running 도구

    func testStuckRunningToolInAnOlderTurnIsNotLive() {
        let list = items([msg("u", .user), tool("t1"), tool("t2", "running"), msg("stop", .system),
                          msg("u2", .user), msg("a2", .assistant)])
        let grouped = ToolActivity.items(list, active: false)
        XCTAssertEqual(shape(grouped), ["u", "{t1,t2}", "stop", "u2", "a2"], "앞 턴의 남은 running은 도는 중이 아니다")
        guard case let .tools(r) = grouped[1] else { return XCTFail() }
        XCTAssertEqual(r.stuckCount, 1)
        XCTAssertEqual(ToolActivity.summaryText(r), "도구 2개 · 중단 1")
        XCTAssertEqual(ToolActivity.summaryParts(r).map(\.isWarning), [false, false], "실패 색이 아니다")
        XCTAssertEqual(ToolActivity.rowStatus(ToolCall(name: "terminal", status: "running"), live: false).text, "중단")
        // 다음 턴이 답변 중이어도 앞 묶음은 그대로 끝난 묶음이다.
        let next = items([msg("u", .user), tool("t1", "running"), msg("u2", .user)])
        XCTAssertEqual(shape(ToolActivity.items(next, active: true)), ["u", "{t1}", "u2"])
    }

    func testOnlyTheBottomRunCanBeLive() {
        let list = items([msg("u", .user), tool("t1", "running"), msg("a1", .assistant), tool("t2")])
        XCTAssertEqual(shape(ToolActivity.items(list, active: true)), ["u", "{t1}", "a1", "{t2}*"])
        let run = ToolActivity.items(list, active: true)
        if case let .tools(r) = run[3] { XCTAssertEqual(r.stuckCount, 0, "도는 중 묶음은 중단을 세지 않는다") }
        XCTAssertEqual(shape(ToolActivity.items(items([tool("t1", "running")]), active: false)), ["{t1}*"],
                       "맨 아래 도는 도구는 답변 중 표시가 꺼져도 도는 중")
    }

    func testStuckToolInAnOlderTurnDoesNotHideThinkingForTheNextTurn() {
        let list = ToolActivity.items(items([msg("u", .user), tool("t1", "running"), msg("stop", .system), msg("u2", .user)]),
                                      active: true)
        XCTAssertEqual(ChatRowModel.rows(items: list, typing: true).map(\.id), ["u", "tools:t1", "stop", "u2", "chat.typing"])
    }

    func testTurnActivitySummaryShowsStagedApprovals() {
        let activity = TurnActivity(id: "t1", finalId: "a", messages: [tool("t1", "failed"), tool("m", name: "memory", result: staged)],
                                    reasoning: nil, reasoningMs: nil, toolCount: 2, failedCount: 1, elapsedMs: nil)
        XCTAssertEqual(TurnActivitySummary.text(activity), "도구 2개 · 실패 1 · 승인 대기 1")
    }

    func testRowStatusShowsDurationFailureRunningAndStaged() {
        XCTAssertEqual(ToolActivity.rowStatus(ToolCall(name: "t", status: "ok", durationMs: 400)).text, "0.4초")
        XCTAssertEqual(ToolActivity.rowStatus(ToolCall(name: "t", status: "ok")).text, "완료")
        let failed = ToolActivity.rowStatus(ToolCall(name: "t", status: "failed", durationMs: 400))
        XCTAssertEqual(failed.text, "실패")
        XCTAssertTrue(failed.isFailure)
        XCTAssertEqual(ToolActivity.rowStatus(ToolCall(name: "t", status: "running")).text, "실행 중")
        XCTAssertEqual(ToolActivity.rowStatus(ToolCall(name: "memory", status: "ok", durationMs: 10, result: staged)).text, "승인 대기")
    }

    // MARK: - 턴 묶음 안의 나눔

    func testSegmentsSplitToolsAndInterimAnswersInsideATurn() {
        let segments = ToolActivity.segments([tool("t1"), tool("t2"), msg("a1", .assistant), msg("lt", .tool), tool("t3")])
        let ids = segments.map { segment -> String in
            switch segment {
            case let .tools(run): "{" + run.messages.map(\.id).joined(separator: ",") + "}"
            case let .message(m): m.id
            }
        }
        XCTAssertEqual(ids, ["{t1,t2}", "a1", "{lt,t3}"])
    }

    // MARK: - 입력 중 칸과 합치기

    private func q(_ id: String) -> ChatListItem { .message(msg(id, .user), hideReasoning: false) }

    func testTypingRowIsDroppedWhileALiveRunShowsTheLine() {
        let live = ToolActivity.items(items([msg("u", .user), tool("t1")]), active: true)
        XCTAssertEqual(ChatRowModel.rows(items: live, typing: true).map(\.id), ["u", "tools:t1"], "생각 중은 도구 줄이 보인다")
        let settled = ToolActivity.items(items([msg("u", .user), tool("t1"), msg("a1", .assistant)]), active: false)
        XCTAssertEqual(ChatRowModel.rows(items: settled, typing: true).map(\.id), ["u", "tools:t1", "a1", "chat.typing"])
        XCTAssertEqual(ChatRowModel.rows(items: [q("u")], typing: true).map(\.id), ["u", "chat.typing"], "도구 전: 생각 중 칸")
    }

    func testTypingRowLooksOnlyAtTheBottomItem() {
        // 맨 아래가 대기 중인 내 메시지여도 그 위 도는 중 묶음이 활동 줄이다.
        let list = ToolActivity.items(items([msg("u", .user), tool("t1"), msg("uq", .user, dispatch: "queued")]), active: true)
        XCTAssertEqual(ChatRowModel.rows(items: list, typing: true).map(\.id), ["u", "tools:t1", "uq"])
        XCTAssertEqual(ChatRowModel.rows(items: [q("u")], typing: true).last?.estimatedHeight, 54)
    }

    func testTypingRowIsDroppedUnderAStreamingAnswer() {
        let streaming: [ChatListItem] = [q("u"), .message(msg("a", .assistant, status: .streaming), hideReasoning: false)]
        XCTAssertEqual(ChatRowModel.rows(items: streaming, typing: true).map(\.id), ["u", "a"])
    }

    /// 진행 중인 턴(TurnGrouping.liveRun): 활동 줄은 중간 답 아래가 아니어도 입력 중 칸을 대신하고, 칸 id는 턴이 끝난 뒤의
    /// 묶음 줄과 같아 끝날 때 줄이 빠졌다 들어오지 않고 그 칸만 다시 그린다.
    func testLiveTurnLineReplacesTypingRowAndBecomesTheSummaryInPlace() {
        let open = [msg("u", .user, dispatch: "delivered"), tool("t1"), msg("a1", .assistant), tool("t2")]
        let live = ToolActivity.items(TurnGrouping.items(messages: open, answering: true), active: true)
        XCTAssertEqual(shape(live), ["u", "{t1,t2}*", "a1"])
        let liveRows = ChatRowModel.rows(items: live, typing: true)
        XCTAssertEqual(liveRows.map(\.id), ["u", "activity:u", "a1"], "중간 답 아래 생각 중 칸을 따로 붙이지 않는다")
        // 첫 도구 전에도 같은 칸이 `생각 중`이다(입력 중 칸이 아니다).
        let start = ToolActivity.items(TurnGrouping.items(messages: [open[0]], answering: true, waiting: true), active: true)
        XCTAssertEqual(ChatRowModel.rows(items: start, typing: true).map(\.id), ["u", "activity:u"])
        if case let .tools(r) = start[1] {
            XCTAssertEqual(ToolActivity.livePhrase(r), ToolActivity.thinking)
            XCTAssertEqual(ToolActivity.accessibilityLabel(r), ToolActivity.thinking)
        } else { XCTFail("활동 줄이 없다") }
        // 턴이 끝나면 같은 칸이 묶음 줄이 된다: 넣기·지우기가 아니라 다시 구성.
        let done = open + [msg("a2", .assistant)]
        let endRows = ChatRowModel.rows(items: ToolActivity.items(TurnGrouping.items(messages: done, answering: false), active: false))
        XCTAssertEqual(endRows.map(\.id), ["u", "activity:u", "a2"])
        XCTAssertEqual(ChatRowModel.reconfigureIds(old: liveRows, new: endRows), ["activity:u"])
    }

    func testToolsRowCarriesItsMessagesForHighlightAndHeight() {
        let list = ToolActivity.items(items([msg("u", .user), tool("t1"), tool("t2")]), active: false)
        let rows = ChatRowModel.rows(items: list, highlightedId: "t2")
        XCTAssertEqual(rows[1].messages.map(\.id), ["t1", "t2"])
        XCTAssertEqual(rows[1].highlightedId, "t2")
        XCTAssertEqual(rows[1].estimatedHeight, 54, "활동 줄 44 + 셀 여백 10")
        XCTAssertTrue(rows[1].isRegular)
    }
}

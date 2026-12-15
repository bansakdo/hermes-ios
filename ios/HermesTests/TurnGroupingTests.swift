import XCTest
@testable import Hermes

final class TurnGroupingTests: XCTestCase {
    private var clock = 0

    /// 1초씩 늘어나는 서버 시각. user는 createdAt, assistant는 updatedAt으로 시간을 잰다.
    private func stamp(_ seconds: Int) -> String {
        String(format: "2026-11-19T09:%02d:%02d.000000+09:00", seconds / 60, seconds % 60)
    }

    private func make(_ id: String, _ role: Role, status: Status = .final, tool: String? = nil,
                      reasoning: String? = nil, dispatch: String? = nil, at: Int? = nil) -> ChatMessage {
        clock += 1
        let t = stamp(at ?? clock)
        var m = ChatMessage(id: id, chatId: "c_1", role: role, content: id, status: status,
                            createdAt: t, updatedAt: t, clientMsgId: nil)
        if let tool { m.tool = ToolCall(name: "terminal", status: tool) }
        m.reasoning = reasoning
        m.dispatchState = dispatch
        return m
    }

    private func user(_ id: String, dispatch: String? = "delivered", at: Int? = nil) -> ChatMessage {
        make(id, .user, dispatch: dispatch, at: at)
    }
    private func tool(_ id: String, _ status: String = "ok") -> ChatMessage { make(id, .tool, tool: status) }
    private func assistant(_ id: String, status: Status = .final, reasoning: String? = nil, at: Int? = nil) -> ChatMessage {
        make(id, .assistant, status: status, reasoning: reasoning, at: at)
    }

    /// 비교용 모양: 메시지는 `id`(생각 과정을 숨기면 `id/hide`), 묶음은 `[id,id]`.
    private func shape(_ messages: [ChatMessage], answering: Bool = false, live: TurnGrouping.LiveFold? = nil) -> [String] {
        TurnGrouping.items(messages: messages, answering: answering, live: live).map {
            switch $0 {
            case let .message(m, hideReasoning): hideReasoning ? "\(m.id)/hide" : m.id
            case let .activity(a): "[" + a.messages.map(\.id).joined(separator: ",") + "]"
            case let .tools(r): "{" + r.messages.map(\.id).joined(separator: ",") + "}"
            }
        }
    }

    private func activity(_ messages: [ChatMessage], answering: Bool = false) -> TurnActivity? {
        for item in TurnGrouping.items(messages: messages, answering: answering) {
            if case let .activity(a) = item { return a }
        }
        return nil
    }

    func testFinishedTurnGroupsToolsAndInterim() {
        let list = [user("u"), assistant("a1"), tool("t1"), tool("t2", "failed"), tool("t3"), assistant("final")]
        XCTAssertEqual(shape(list), ["u", "[a1,t1,t2,t3]", "final/hide"])
        let a = activity(list)
        XCTAssertEqual(a?.id, "a1")
        XCTAssertEqual(a?.toolCount, 3)
        XCTAssertEqual(a?.failedCount, 1)
    }

    func testOnlyLastAssistantIsFinal() {
        let list = [user("u"), tool("t1"), assistant("a1"), assistant("a2"), tool("t2"), assistant("a3")]
        XCTAssertEqual(shape(list), ["u", "[t1,a1,a2,t2]", "a3/hide"])
        // 두 번째 턴도 각자 따로 묶는다.
        let two = list + [user("u2"), tool("t3"), assistant("b1")]
        XCTAssertEqual(shape(two), ["u", "[t1,a1,a2,t2]", "a3/hide", "u2", "[t3]", "b1/hide"])
    }

    func testRunningTurnNotCollapsed() {
        // 도구가 도는 중이거나, 도구 뒤에 아직 답이 없으면 펼친다.
        let runningTool = [user("u"), assistant("a1"), tool("t1", "running"), assistant("a2")]
        XCTAssertEqual(shape(runningTool), ["u", "a1", "t1", "a2"])
        XCTAssertEqual(shape(runningTool, answering: true), ["u", "a1", "t1", "a2"])
        let toolDone = [user("u"), assistant("a1"), tool("t1")]
        XCTAssertEqual(shape(toolDone, answering: true), ["u", "a1", "t1"])
        // 답변 중이어도 앞의 끝난 턴은 접힌다.
        let next = [user("u"), tool("t1"), assistant("a"), user("u2"), tool("t2", "running")]
        XCTAssertEqual(shape(next, answering: true), ["u", "[t1]", "a/hide", "u2", "t2"])
    }

    func testFinalAnswerStartingCollapsesLastTurn() {
        // 도는 도구 없이 답이 나오기 시작하면 그 순간 접는다(시간은 답이 끝날 때까지 뺀다).
        let streaming = [user("u", at: 0), tool("t1"), assistant("a", status: .streaming, at: 30)]
        XCTAssertEqual(shape(streaming, answering: true), ["u", "[t1]", "a/hide"])
        XCTAssertEqual(shape(streaming), ["u", "[t1]", "a/hide"])
        XCTAssertNil(activity(streaming, answering: true)?.elapsedMs)
        var done = streaming
        done[2].status = .final
        XCTAssertEqual(shape(done, answering: true), ["u", "[t1]", "a/hide"])
        // 답이 끝나도 답변 중(중간 답일 수 있다)이면 시간을 아직 뺀다. 답변 중이 끝나면 보인다.
        XCTAssertNil(activity(done, answering: true)?.elapsedMs)
        XCTAssertEqual(activity(done)?.elapsedMs, 30000)
        // 앞 턴의 시간은 마지막 턴이 답변 중이어도 보인다.
        let earlier = [user("p", at: 0), tool("t0"), assistant("b", at: 10), user("u2", at: 20), tool("t2", "running")]
        XCTAssertEqual(activity(earlier, answering: true)?.elapsedMs, 10000)
        // 같은 턴, 같은 묶음 id: 답이 끝나도 접힌 줄이 다시 만들어지지 않는다.
        XCTAssertEqual(activity(streaming, answering: true)?.id, activity(done)?.id)
        // 앞 턴의 스트리밍 행(끊긴 스트림)은 접지 않는다.
        let stale = [user("u"), tool("t1"), assistant("a", status: .streaming), user("u2"), assistant("b")]
        XCTAssertEqual(shape(stale), ["u", "t1", "a", "u2", "b"])
    }

    func testToolAfterAnswerStartReopensTurnWhileAnswering() {
        // 접힌 뒤 도구가 시작되면 그 답은 중간 답이었다: 다시 펼친다.
        let interim = [user("u"), tool("t1"), assistant("a1"), tool("t2", "running")]
        XCTAssertEqual(shape(interim, answering: true), ["u", "t1", "a1", "t2"])
        var finished = interim
        finished[3].tool?.status = "ok"
        XCTAssertEqual(shape(finished, answering: true), ["u", "t1", "a1", "t2"])
        // 다음 답이 나오기 시작하면 다시 접는다(중간 답도 묶음으로).
        let next = finished + [assistant("a2", status: .streaming)]
        XCTAssertEqual(shape(next, answering: true), ["u", "[t1,a1,t2]", "a2/hide"])
    }

    func testLastTurnState() {
        XCTAssertNil(TurnGrouping.lastTurn(messages: [], answering: false))
        let open = [user("u"), tool("t1", "running")]
        XCTAssertEqual(TurnGrouping.lastTurn(messages: open, answering: true), .init(id: "u", collapses: false, finalId: nil))
        let started = [user("u"), tool("t1"), assistant("a", status: .streaming)]
        XCTAssertEqual(TurnGrouping.lastTurn(messages: started, answering: true), .init(id: "u", collapses: true, finalId: "a"))
        // 묶을 것이 없으면 접히는 모양이 아니다.
        XCTAssertEqual(TurnGrouping.lastTurn(messages: [user("u"), assistant("a", status: .streaming)], answering: true),
                       .init(id: "u", collapses: false, finalId: "a"))
        // 답변 중에 보낸 아직 확인 안 된 내 메시지는 새 턴이 아니다.
        var local = make("l", .user)
        local.clientMsgId = "l"
        XCTAssertEqual(TurnGrouping.lastTurn(messages: open + [local], answering: true)?.id, "u")
        XCTAssertEqual(TurnGrouping.lastTurn(messages: started + [user("u2")], answering: false)?.id, "u2")
    }

    func testQueuedNextTurnDoesNotCollapseCurrent() {
        // 서버 순서(created_at): 대기 메시지는 보낸 시각 그대로 진행 중인 턴 사이에 있다. 화면은 ChatStore.ordered로
        // 대기 메시지를 맨 아래로 옮긴다.
        let raw = [user("u"), tool("t1"), user("q", dispatch: "queued"), tool("t2"), assistant("a1", status: .streaming)]
        let shown = ChatStore.ordered(raw)
        XCTAssertEqual(shown.map(\.id), ["u", "t1", "t2", "a1", "q"])
        // 답이 나오기 시작했으니 접히지만, 대기 메시지는 턴을 나누지 않는다.
        XCTAssertEqual(shape(shown, answering: true), ["u", "[t1,t2]", "a1/hide", "q"])
        // 답이 끝나면(대기 메시지는 아직 대기) 묶음과 최종 답변 사이에 대기 메시지가 끼지 않는다.
        var done = shown
        done[3].status = .final
        XCTAssertEqual(shape(done), ["u", "[t1,t2]", "a1/hide", "q"])
        // 넘겨지면 서버가 created_at을 넘긴 시각으로 바꿔 다음 턴의 시작이 된다. 앞 턴만 접힌다.
        var handed = done
        handed[4].dispatchState = "pending"
        handed += [tool("t3", "running")]
        XCTAssertEqual(shape(handed, answering: true), ["u", "[t1,t2]", "a1/hide", "q", "t3"])
        handed[5].tool?.status = "ok"
        handed += [assistant("b")]
        XCTAssertEqual(shape(handed), ["u", "[t1,t2]", "a1/hide", "q", "[t3]", "b/hide"])
    }

    func testLocalUserDoesNotEndRunningTurn() {
        // 답변 중에 보낸 아직 확인 안 된 내 메시지는 턴을 끝내지 않는다(대기열로 갈 수 있다).
        var local = make("l", .user)
        local.clientMsgId = "l"
        let list = [user("u"), assistant("a1"), tool("t1"), local]
        XCTAssertEqual(shape(list, answering: true), ["u", "a1", "t1", "l"])
        // 답변 중이 아니면 새 턴의 시작이라 앞 턴은 접힌 채로 둔다.
        XCTAssertEqual(shape(list), ["u", "[t1]", "a1/hide", "l"])
    }

    func testToolRunningAfterFinalDoesNotReopenTurn() {
        // 앞 턴의 최종 답변 뒤에 도는 도구(예전 플러그인의 자체 점검)는 턴을 다시 펼치지 않고 최종 답변 아래 따로 보인다.
        let earlier = [user("u"), tool("t1"), assistant("a"), tool("t2", "running"), user("u2"), assistant("b")]
        XCTAssertEqual(shape(earlier), ["u", "[t1]", "a/hide", "t2", "u2", "b"])
        // 마지막 턴에서는 답 뒤에 시작된 도구라 그 답은 중간 답이다: 답변 중 표시가 잠깐 꺼져 있어도 펼친다.
        let list = [user("u"), tool("t1"), assistant("a"), tool("t2", "running")]
        XCTAssertEqual(shape(list), ["u", "t1", "a", "t2"])
        // 끝나면 묶음으로 들어간다.
        let done = [user("u"), tool("t1"), assistant("a"), tool("t2")]
        XCTAssertEqual(shape(done), ["u", "[t1,t2]", "a/hide"])
        // 최종 답변 앞의 도구가 아직 돌면 접지 않는다.
        XCTAssertEqual(shape([user("u"), tool("t1", "running"), assistant("a")]), ["u", "t1", "a"])
    }

    func testTurnWithoutAssistantNotGrouped() {
        let list = [user("u"), tool("t1", "failed"), make("s", .system), user("u2"), tool("t2"), assistant("a")]
        XCTAssertEqual(shape(list), ["u", "t1", "s", "u2", "[t2]", "a/hide"])
    }

    func testNothingToGroupNoActivity() {
        let list = [user("u"), assistant("a")]
        XCTAssertEqual(shape(list), ["u", "a"])
        XCTAssertNil(activity(list))
    }

    func testReasoningOnFinalMovesIntoActivity() {
        var final = assistant("a", reasoning: "먼저 확인한다")
        final.reasoningMs = 6000
        let list = [user("u"), final]
        XCTAssertEqual(shape(list), ["u", "[]", "a/hide"])
        let a = activity(list)
        XCTAssertEqual(a?.id, "a")
        XCTAssertEqual(a?.reasoning, "먼저 확인한다")
        XCTAssertEqual(a?.reasoningMs, 6000)
        XCTAssertEqual(a?.toolCount, 0)
        // 빈칸뿐인 생각 과정은 없는 것으로 본다.
        XCTAssertEqual(shape([user("u"), assistant("b", reasoning: " \n")]), ["u", "b"])
    }

    func testElapsedFromUserToFinal() {
        let list = [user("u", at: 0), tool("t1"), assistant("a", at: 48)]
        XCTAssertEqual(activity(list)?.elapsedMs, 48000)
        // 턴 앞이 잘려 user가 없거나 시각이 없으면(로컬) 시간을 모른다.
        XCTAssertNil(activity([tool("t0"), assistant("a0")])?.elapsedMs)
        var local = user("l")
        local.createdAt = ""
        XCTAssertNil(activity([local, tool("t2"), assistant("a2")])?.elapsedMs)
    }

    func testSummaryText() {
        func act(tools: Int, failed: Int, reasoning: String?, ms: Int?) -> TurnActivity {
            TurnActivity(id: "x", finalId: "f", messages: [], reasoning: reasoning, reasoningMs: nil,
                         toolCount: tools, failedCount: failed, elapsedMs: ms)
        }
        XCTAssertEqual(TurnActivitySummary.text(act(tools: 12, failed: 1, reasoning: "r", ms: 48000)),
                       "도구 12개 · 실패 1 · 생각 과정 · 48초")
        XCTAssertEqual(TurnActivitySummary.text(act(tools: 3, failed: 0, reasoning: nil, ms: 75000)), "도구 3개 · 1분 15초")
        XCTAssertEqual(TurnActivitySummary.text(act(tools: 3, failed: 0, reasoning: "r", ms: nil)), "도구 3개 · 생각 과정")
        XCTAssertEqual(TurnActivitySummary.text(act(tools: 0, failed: 0, reasoning: "r", ms: 6000)), "생각 과정 · 6초")
        // 실패만 warn으로 그린다.
        XCTAssertEqual(TurnActivitySummary.parts(act(tools: 2, failed: 1, reasoning: nil, ms: nil)).map(\.isWarning),
                       [false, true])
    }

    func testLiveFoldPhasesHoldTheAnswerUntilFolded() {
        let list = [user("u"), tool("t1"), assistant("a", status: .streaming)]
        // 접기 전: 펼친 그대로, 막 나오기 시작한 답만 숨긴다.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u")), ["u", "t1"])
        // 접는 중: 묶음, 답은 아직 숨김.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u", folded: true)), ["u", "[t1]"])
        // 접기가 끝나면 답이 보인다.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u", folded: true, revealed: true)),
                       ["u", "[t1]", "a/hide"])
        // 펼친 모양(도구가 다시 시작됨)이면 단계와 상관없이 다 보인다.
        let reopened = [user("u"), tool("t1"), assistant("a"), tool("t2", "running")]
        XCTAssertEqual(shape(reopened, answering: true, live: .init(turnId: "u", folded: true)), ["u", "t1", "a", "t2"])
    }

    func testLiveFoldKeepsAnAnswerThatWasAlreadyShown() {
        // 끝난 답 위로 남아 있던 도는 카드가 정리돼 접히는 모양이 됐다: 이미 보이던 답은 어느 단계에서도 숨기지 않는다.
        let settled = [user("u"), tool("t1"), assistant("a")]
        XCTAssertEqual(shape(settled, live: .init(turnId: "u", shownFinalId: "a")), ["u", "t1", "a"])
        XCTAssertEqual(shape(settled, live: .init(turnId: "u", shownFinalId: "a", folded: true)), ["u", "[t1]", "a/hide"])
        // 보이던 것이 앞의 중간 답이면 새 답은 숨긴다.
        let next = [user("u"), tool("t1"), assistant("a1"), tool("t2"), assistant("a2", status: .streaming)]
        XCTAssertEqual(shape(next, answering: true, live: .init(turnId: "u", shownFinalId: "a1", folded: true)),
                       ["u", "[t1,a1,t2]"])
    }

    func testLiveFoldAppliesOnlyToItsTurn() {
        let two = [user("u1"), tool("t1"), assistant("a1"), user("u2"), tool("t2"), assistant("a2", status: .streaming)]
        // 다른 턴의 단계(앞 턴 id)는 무시한다.
        XCTAssertEqual(shape(two, answering: true, live: .init(turnId: "u1")),
                       ["u1", "[t1]", "a1/hide", "u2", "[t2]", "a2/hide"])
        XCTAssertEqual(shape(two, answering: true, live: .init(turnId: "u2")), ["u1", "[t1]", "a1/hide", "u2", "t2"])
    }

    func testSummaryInterimOnly() {
        let a = activity([user("u"), assistant("i1"), assistant("i2"), assistant("final")])
        XCTAssertEqual(a.map(TurnActivitySummary.text), "중간 답변 2개 · 3초")
        XCTAssertFalse(TurnActivitySummary.text(a!).contains("도구"))
    }

    func testSystemRowsStayOutside() {
        let list = [user("u"), tool("t1"), make("s", .system), tool("t2"), assistant("a"), make("s2", .system)]
        XCTAssertEqual(shape(list), ["u", "[t1,t2]", "s", "a/hide", "s2"])
    }

    // MARK: - 턴 사이 간격

    func testNewTurnSpacingSkipsFirstItemAndConsecutiveQuestions() {
        let messages = [user("u1"), tool("t1"), assistant("a1"), user("u2"), user("u3", dispatch: "queued"),
                        assistant("a2"), user("u4")]
        let items = TurnGrouping.items(messages: messages, answering: false)
        // u1은 첫 항목, u3은 질문 바로 뒤라 띄우지 않는다.
        XCTAssertEqual(ChatTurnSpacing.newTurnIds(items), ["u2", "u4"])
        XCTAssertEqual(ChatTurnSpacing.newTurnIds([]), [])
        XCTAssertEqual(ChatTurnSpacing.extraBeforeQuestion + 10, 32)
    }
}

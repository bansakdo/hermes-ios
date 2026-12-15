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
            case let .tools(r): (r.turnId == nil ? "{" : "live{") + r.messages.map(\.id).joined(separator: ",") + "}"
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
        XCTAssertEqual(a?.id, "u")  // 턴을 여는 질문 id: 진행 중 활동 줄과 같은 칸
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
        // 진행 중인 턴(답변 중이거나 도는 도구가 있다)은 접지 않는다: 활동 줄 하나가 첫 도구·답 자리에 있고 답은 보인다.
        let runningTool = [user("u"), assistant("a1"), tool("t1", "running"), assistant("a2")]
        // 답변 중이 아니면 끝난 답 앞에 `running`으로 남은 도구는 멈춘 턴의 흔적이다: 열어 두지 않는다(요약 줄이 `중단`).
        XCTAssertEqual(shape(runningTool), ["u", "a1", "t1", "a2"])
        XCTAssertEqual(shape(runningTool, answering: true), ["u", "live{t1}", "a1", "a2"])
        let toolDone = [user("u"), assistant("a1"), tool("t1")]
        XCTAssertEqual(shape(toolDone, answering: true), ["u", "live{t1}", "a1"])
        // 답변 중이어도 앞의 끝난 턴은 접힌다.
        let next = [user("u"), tool("t1"), assistant("a"), user("u2"), tool("t2", "running")]
        XCTAssertEqual(shape(next, answering: true), ["u", "[t1]", "a/hide", "u2", "live{t2}"])
    }

    func testTurnCollapsesOnlyWhenItEnds() {
        // 도구를 쓴 턴은 답이 나오기 시작해도 답변 중인 동안 접지 않는다(그 답이 중간 답일 수 있다). 끝나면 접는다.
        let streaming = [user("u", at: 0), tool("t1"), assistant("a", status: .streaming, at: 30)]
        XCTAssertEqual(shape(streaming, answering: true), ["u", "live{t1}", "a"])
        XCTAssertEqual(shape(streaming), ["u", "[t1]", "a/hide"])
        // 끊긴 스트림이라도 시간은 답이 끝날 때까지 뺀다.
        XCTAssertNil(activity(streaming)?.elapsedMs)
        var done = streaming
        done[2].status = .final
        XCTAssertEqual(shape(done, answering: true), ["u", "live{t1}", "a"])
        XCTAssertEqual(shape(done), ["u", "[t1]", "a/hide"])
        XCTAssertEqual(activity(done)?.elapsedMs, 30000)
        // 앞 턴의 시간은 마지막 턴이 답변 중이어도 보인다.
        let earlier = [user("p", at: 0), tool("t0"), assistant("b", at: 10), user("u2", at: 20), tool("t2", "running")]
        XCTAssertEqual(activity(earlier, answering: true)?.elapsedMs, 10000)
        // 같은 턴, 같은 칸 id: 진행 중 활동 줄이 끝나면 그 칸이 묶음 줄이 된다(빠졌다 들어오지 않는다).
        let liveId = TurnGrouping.items(messages: streaming, answering: true)[1].id
        XCTAssertEqual(liveId, "activity:u")
        XCTAssertEqual(TurnGrouping.items(messages: done, answering: false)[1].id, liveId)
        // 도구 없이 생각 과정만 있는 턴은 예전처럼 답이 나오기 시작하면 접는다.
        let thought = [user("v", at: 0), assistant("r", status: .streaming, reasoning: "확인", at: 3)]
        XCTAssertEqual(shape(thought, answering: true), ["v", "[]", "r/hide"])
        // 앞 턴의 스트리밍 행(끊긴 스트림)은 접지 않는다.
        let stale = [user("u"), tool("t1"), assistant("a", status: .streaming), user("u2"), assistant("b")]
        XCTAssertEqual(shape(stale), ["u", "t1", "a", "u2", "b"])
    }

    func testEmptyThinkingLineOnlyWhileTheServerIsWorking() {
        // 질문이 넘어가 답변 중이어도, 입력 중 틱·열린 턴이 없으면(에이전트가 응답하지 않음) 빈 `생각 중` 줄은 없다.
        XCTAssertEqual(shape([user("u")], answering: true), ["u"])
        XCTAssertEqual(TurnGrouping.items(messages: [user("u")], answering: true, waiting: true).map(\.id), ["u", "activity:u"])
        // 처리 중이어도 답변 중이 아니면(턴 끝) 없다.
        XCTAssertEqual(TurnGrouping.items(messages: [user("u")], answering: false, waiting: true).map(\.id), ["u"])
        // 도구가 있으면 처리 중 표시와 상관없이 답변 중인 동안 한 줄이다.
        XCTAssertEqual(shape([user("u"), tool("t1")], answering: true), ["u", "live{t1}"])
    }

    func testInterimAnswerKeepsOneLiveLine() {
        // 중간 답 뒤에 도구가 시작돼도 활동 줄은 하나, 같은 자리다(접었다 펼치지 않는다).
        let interim = [user("u"), tool("t1"), assistant("a1"), tool("t2", "running")]
        XCTAssertEqual(shape(interim, answering: true), ["u", "live{t1,t2}", "a1"])
        var finished = interim
        finished[3].tool?.status = "ok"
        XCTAssertEqual(shape(finished, answering: true), ["u", "live{t1,t2}", "a1"])
        let next = finished + [assistant("a2", status: .streaming)]
        XCTAssertEqual(shape(next, answering: true), ["u", "live{t1,t2}", "a1", "a2"])
        // 턴이 끝나면 중간 답까지 묶음으로 들어간다.
        var done = next
        done[4].status = .final
        XCTAssertEqual(shape(done), ["u", "[t1,a1,t2]", "a2/hide"])
    }

    /// 실서버에서 본 순서 그대로(Haiku, 도구 사이 중간 답): 단계마다 활동 줄은 같은 칸 하나이고, 접히는 것은 끝에서 한 번.
    /// 답변 중(answering)은 ChatStore가 열린 턴 동안 켜 둔다(중간 답이 끝나도 끄지 않는다).
    func testLiveTurnEventSequenceKeepsOneStableLine() {
        var list = [user("u")]
        var steps: [(items: [ChatListItem], collapses: Bool?)] = []
        func step(answering: Bool = true) {
            steps.append((TurnGrouping.items(messages: list, answering: answering, waiting: answering),
                          TurnGrouping.lastTurn(messages: list, answering: answering, waiting: answering)?.collapses))
        }
        step()                                                   // 보냄 → `생각 중`
        list.append(tool("t1", "running")); step()               // 도구 시작
        list.append(assistant("a1")); step()                     // 중간 답(바로 끝남)
        list[1].tool?.status = "ok"; step()                      // 도구 끝
        list.append(assistant("a2", status: .streaming)); step() // 다음 중간 답이 흐름
        list.append(tool("t2", "running")); step()               // 다음 도구
        list[3].status = .final; step()                          // 중간 답 끝
        list[4].tool?.status = "ok"; step()                      // 도구 끝(입력 중 틱 사이)
        list.append(assistant("final", status: .streaming)); step()
        list[5].status = .final; step()                          // 최종 답(아직 끝 이벤트 전)
        let open = steps
        step(answering: false)                                   // typing.stopped: 턴 끝
        for (n, s) in open.enumerated() {
            let lines = s.items.filter { if case .tools = $0 { true } else { false } }
            XCTAssertEqual(lines.map(\.id), ["activity:u"], "단계 \(n): 활동 줄은 같은 칸 하나")
            if case let .tools(r) = lines.first { XCTAssertEqual(r.id, "u", "단계 \(n): 펼침 키도 그대로") }
            XCTAssertFalse(s.items.contains { if case .activity = $0 { true } else { false } }, "단계 \(n): 진행 중에는 접지 않는다")
            XCTAssertEqual(s.collapses, false, "단계 \(n)")
            if case let .tools(r) = lines.first { XCTAssertTrue(r.live) }
        }
        // 활동 줄의 글: 생각 중 → 명령 실행 중 → … → 생각 중.
        let phrases = open.compactMap { s in s.items.lazy.compactMap { if case let .tools(r) = $0 { ToolActivity.livePhrase(r) } else { nil } }.first }
        XCTAssertEqual(phrases.first, ToolActivity.thinking)
        XCTAssertEqual(phrases[1], "명령 실행 중")
        XCTAssertEqual(phrases.last, ToolActivity.thinking)
        // 끝: 같은 칸이 묶음 줄이 되고 최종 답만 남는다.
        let end = steps.last!
        XCTAssertEqual(end.items.map(\.id), ["u", "activity:u", "final"])
        XCTAssertEqual(end.collapses, true)
    }

    func testLastTurnState() {
        XCTAssertNil(TurnGrouping.lastTurn(messages: [], answering: false))
        let open = [user("u"), tool("t1", "running")]
        XCTAssertEqual(TurnGrouping.lastTurn(messages: open, answering: true), .init(id: "u", collapses: false, finalId: nil))
        let started = [user("u"), tool("t1"), assistant("a", status: .streaming)]
        XCTAssertEqual(TurnGrouping.lastTurn(messages: started, answering: true), .init(id: "u", collapses: false, finalId: "a"))
        XCTAssertEqual(TurnGrouping.lastTurn(messages: started, answering: false), .init(id: "u", collapses: true, finalId: "a"))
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
        // 진행 중인 턴의 활동 줄 아래에 답, 대기 메시지는 턴을 나누지 않는다.
        XCTAssertEqual(shape(shown, answering: true), ["u", "live{t1,t2}", "a1", "q"])
        // 답이 끝나면(대기 메시지는 아직 대기) 묶음과 최종 답변 사이에 대기 메시지가 끼지 않는다.
        var done = shown
        done[3].status = .final
        XCTAssertEqual(shape(done), ["u", "[t1,t2]", "a1/hide", "q"])
        // 넘겨지면 서버가 created_at을 넘긴 시각으로 바꿔 다음 턴의 시작이 된다. 앞 턴만 접힌다.
        var handed = done
        handed[4].dispatchState = "pending"
        handed += [tool("t3", "running")]
        XCTAssertEqual(shape(handed, answering: true), ["u", "[t1,t2]", "a1/hide", "q", "live{t3}"])
        handed[5].tool?.status = "ok"
        handed += [assistant("b")]
        XCTAssertEqual(shape(handed), ["u", "[t1,t2]", "a1/hide", "q", "[t3]", "b/hide"])
    }

    func testLocalUserDoesNotEndRunningTurn() {
        // 답변 중에 보낸 아직 확인 안 된 내 메시지는 턴을 끝내지 않는다(대기열로 갈 수 있다).
        var local = make("l", .user)
        local.clientMsgId = "l"
        let list = [user("u"), assistant("a1"), tool("t1"), local]
        XCTAssertEqual(shape(list, answering: true), ["u", "live{t1}", "a1", "l"])
        // 답변 중이 아니면 새 턴의 시작이라 앞 턴은 접힌 채로 둔다.
        XCTAssertEqual(shape(list), ["u", "[t1]", "a1/hide", "l"])
    }

    func testToolRunningAfterFinalDoesNotReopenTurn() {
        // 앞 턴의 최종 답변 뒤에 도는 도구(예전 플러그인의 자체 점검)는 턴을 다시 펼치지 않고 최종 답변 아래 따로 보인다.
        let earlier = [user("u"), tool("t1"), assistant("a"), tool("t2", "running"), user("u2"), assistant("b")]
        XCTAssertEqual(shape(earlier), ["u", "[t1]", "a/hide", "t2", "u2", "b"])
        // 마지막 턴에서는 답 뒤에 시작된 도구라 그 답은 중간 답이다: 답변 중 표시가 잠깐 꺼져 있어도 진행 중으로 본다.
        let list = [user("u"), tool("t1"), assistant("a"), tool("t2", "running")]
        XCTAssertEqual(shape(list), ["u", "live{t1,t2}", "a"])
        // 끝나면 묶음으로 들어간다.
        let done = [user("u"), tool("t1"), assistant("a"), tool("t2")]
        XCTAssertEqual(shape(done), ["u", "[t1,t2]", "a/hide"])
        // 최종 답변 앞의 도구가 아직 돌면 접지 않는다.
        XCTAssertEqual(shape([user("u"), tool("t1", "running"), assistant("a")]), ["u", "t1", "a"])
        // 끝난 답 앞에 남은 도는 도구는 끝난 턴에서 `중단`으로 센다(도는 중 알약이 아니다).
        let stuck = ToolActivity.items(TurnGrouping.items(messages: [user("u"), tool("t1", "running"), assistant("a")],
                                                          answering: false), active: false)
        guard case let .tools(run) = stuck[1] else { return XCTFail("도구 줄이 없다") }
        XCTAssertFalse(run.live)
        XCTAssertEqual(ToolActivity.summaryText(run), "도구 1개 · 중단 1")
        // 질문이 없는 잘린 턴은 활동 줄 없이 펼친 그대로.
        XCTAssertEqual(shape([tool("t0", "running"), assistant("a0")]), ["t0", "a0"])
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
        XCTAssertEqual(a?.id, "u")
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
        // 접기 단계는 접히는 모양일 때만 쓴다: 생각 과정만 있는 턴은 답이 나오기 시작하면 접힌다.
        let list = [user("u"), assistant("a", status: .streaming, reasoning: "확인")]
        // 접기 전: 펼친 그대로, 막 나오기 시작한 답만 숨긴다.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u")), ["u"])
        // 접는 중: 묶음, 답은 아직 숨김.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u", folded: true)), ["u", "[]"])
        // 접기가 끝나면 답이 보인다.
        XCTAssertEqual(shape(list, answering: true, live: .init(turnId: "u", folded: true, revealed: true)),
                       ["u", "[]", "a/hide"])
        // 진행 중인 도구 턴은 단계와 상관없이 활동 줄과 답이 다 보인다.
        let reopened = [user("u"), tool("t1"), assistant("a"), tool("t2", "running")]
        XCTAssertEqual(shape(reopened, answering: true, live: .init(turnId: "u", folded: true)), ["u", "live{t1,t2}", "a"])
    }

    func testLiveFoldKeepsAnAnswerThatWasAlreadyShown() {
        // 끝난 답 위로 남아 있던 도는 카드가 정리돼 접히는 모양이 됐다: 이미 보이던 답은 어느 단계에서도 숨기지 않는다.
        let settled = [user("u"), tool("t1"), assistant("a")]
        XCTAssertEqual(shape(settled, live: .init(turnId: "u", shownFinalId: "a")), ["u", "t1", "a"])
        XCTAssertEqual(shape(settled, live: .init(turnId: "u", shownFinalId: "a", folded: true)), ["u", "[t1]", "a/hide"])
        // 보이던 것이 앞의 중간 답이면 새 답은 숨긴다(끊긴 스트림처럼 답변 중이 아닌데 접히는 경우).
        let next = [user("u"), tool("t1"), assistant("a1"), tool("t2"), assistant("a2", status: .streaming)]
        XCTAssertEqual(shape(next, live: .init(turnId: "u", shownFinalId: "a1", folded: true)),
                       ["u", "[t1,a1,t2]"])
    }

    func testLiveFoldAppliesOnlyToItsTurn() {
        let two = [user("u1"), tool("t1"), assistant("a1"), user("u2"), tool("t2"), assistant("a2", status: .streaming)]
        // 다른 턴의 단계(앞 턴 id)는 무시한다.
        XCTAssertEqual(shape(two, live: .init(turnId: "u1")),
                       ["u1", "[t1]", "a1/hide", "u2", "[t2]", "a2/hide"])
        XCTAssertEqual(shape(two, live: .init(turnId: "u2")), ["u1", "[t1]", "a1/hide", "u2", "t2"])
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

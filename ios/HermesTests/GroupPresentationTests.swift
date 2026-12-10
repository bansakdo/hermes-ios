import XCTest
@testable import Hermes

@MainActor
final class GroupPresentationTests: XCTestCase {
    private let info = GroupInfo(facilitator: "default", members: ["dev", "ops"], planConfirm: true, requestState: "idle")
    private let names = ["default": "기본", "dev": "dev", "ops": "ops"]

    func testMemberLineFacilitatorFirst() {
        XCTAssertEqual(GroupPresentation.memberLine(info, names: names), "기본·dev·ops")
        let other = GroupInfo(facilitator: "ops", members: ["default"], planConfirm: false, requestState: "idle")
        XCTAssertEqual(GroupPresentation.memberLine(other, names: names), "ops·기본")
        XCTAssertEqual(GroupPresentation.memberLine(other, names: [:]), "ops·default")
    }

    func testStateText() {
        XCTAssertEqual(GroupPresentation.stateText("running"), "진행 중")
        XCTAssertEqual(GroupPresentation.stateText("executing"), "진행 중")
        XCTAssertEqual(GroupPresentation.stateText("awaiting_plan"), "계획 확인 대기")
        XCTAssertNil(GroupPresentation.stateText("idle"))
        XCTAssertNil(GroupPresentation.stateText("weird"))
    }

    func testMention() {
        XCTAssertEqual(GroupPresentation.mention(in: "@dev 이거 봐줘", members: ["dev", "ops"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@개발 이거", members: ["dev"], names: ["dev": "개발"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@dev", members: ["dev"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@dev, 해줘", members: ["dev"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@dev: 해줘", members: ["dev"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@dev， 해줘", members: ["dev"]), "dev")
        XCTAssertEqual(GroupPresentation.mention(in: "@개발, 해줘", members: ["dev"], names: ["dev": "개발"]), "dev")
        XCTAssertNil(GroupPresentation.mention(in: " @dev 해줘", members: ["dev"]))
        XCTAssertNil(GroupPresentation.mention(in: "안녕 @dev", members: ["dev"]))
        XCTAssertNil(GroupPresentation.mention(in: "@devops 해줘", members: ["dev"]))
        XCTAssertNil(GroupPresentation.mention(in: "@zzz 해줘", members: ["dev"]))
        XCTAssertNil(GroupPresentation.mention(in: "그냥 말", members: ["dev"]))
    }

    func testValidate() {
        XCTAssertEqual(GroupPresentation.validate(facilitator: nil, members: ["a"]), "진행자 선택 필요")
        XCTAssertEqual(GroupPresentation.validate(facilitator: "f", members: []), "멤버 1~5명")
        XCTAssertEqual(GroupPresentation.validate(facilitator: "f", members: ["a", "b", "c", "d", "e", "g"]), "멤버 1~5명")
        XCTAssertEqual(GroupPresentation.validate(facilitator: "a", members: ["a", "b"]), "진행자는 멤버와 달라야 함")
        XCTAssertEqual(GroupPresentation.validate(facilitator: "f", members: ["a", "b", "a"]), "멤버 중복")
        XCTAssertNil(GroupPresentation.validate(facilitator: "f", members: ["a", "b", "c", "d", "e"]))
    }

    func testStrings() {
        XCTAssertEqual(GroupPresentation.composerPlaceholder, "진행자에게 · @로 멤버 지정")
        XCTAssertEqual(GroupPresentation.askLine(member: "개발"), "→ 개발")
    }

    // MARK: 디코딩

    private var dec: JSONDecoder { let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase; return d }

    func testDecodesGroupConversation() throws {
        let json = #"{"chat_id":"g_1","created_at":"a","last_active_at":"b","archived":0,"kind":"group","group":{"facilitator":"default","members":["dev"],"plan_confirm":true,"request_state":"awaiting_plan"}}"#
        let c = try dec.decode(Conversation.self, from: Data(json.utf8))
        XCTAssertTrue(c.isGroup)
        XCTAssertEqual(c.group, GroupInfo(facilitator: "default", members: ["dev"], planConfirm: true, requestState: "awaiting_plan"))
        let plain = try dec.decode(Conversation.self, from: Data(#"{"chat_id":"c","created_at":"a","last_active_at":"b","archived":0}"#.utf8))
        XCTAssertFalse(plain.isGroup)
        XCTAssertNil(plain.group)
    }

    func testDecodesAuthorProfile() throws {
        let json = #"{"id":"m1","chat_id":"g","role":"assistant","content":"x","status":"final","created_at":"a","updated_at":"b","author_profile":"dev"}"#
        XCTAssertEqual(try dec.decode(ChatMessage.self, from: Data(json.utf8)).authorProfile, "dev")
    }

    func testDecodesPlanPayload() throws {
        let json = #"{"request_id":"r1","assignments":[{"member":"dev","task":"구현"}],"note":"메모"}"#
        let p = try dec.decode(PromptPayload.self, from: Data(json.utf8))
        XCTAssertEqual(p.requestId, "r1")
        XCTAssertEqual(p.assignments, [GroupAssignment(member: "dev", task: "구현")])
        XCTAssertEqual(p.note, "메모")
    }

    func testGroupUpdatedEvent() {
        let e = EventStream.decode(#"{"type":"group.updated","data":{"chat_id":"g_1","request_state":"running"}}"#)
        XCTAssertEqual(e, .groupUpdated(chatId: "g_1", requestState: "running"))
    }

    func testStoreAppliesGroupUpdated() async {
        let api = FakeAPI()
        api.conversationsList = [Conversation(chatId: "g_1", title: nil, summary: nil, createdAt: "a", lastActiveAt: "b", archived: 0,
                                              lastMessage: nil, kind: "group",
                                              group: GroupInfo(facilitator: "default", members: ["dev"], planConfirm: false, requestState: "idle"))]
        let store = ChatStore(api: api)
        await store.refresh()
        store.apply(.groupUpdated(chatId: "g_1", requestState: "executing"))
        XCTAssertEqual(store.conversations.first?.group?.requestState, "executing")
    }

    // MARK: - 화면 도우미

    private func profile(_ name: String, display: String = "", isDefault: Bool = false, served: Bool = true, parked: Bool = false,
                         standalone: Bool = false, chat: Bool = true) -> ProfileSummary {
        ProfileSummary(name: name, displayName: display, description: "", isDefault: isDefault, model: nil, provider: nil,
                       standalone: standalone, parked: parked, served: served, skillCount: 0, cronCount: 0, alias: nil,
                       appChat: ProfileAppChat(enabled: chat, autoRoute: false))
    }

    func testNamesAndCandidates() {
        let list = [profile("default", isDefault: true), profile("dev", display: "개발"), profile("off", parked: true),
                    profile("own", standalone: true), profile("nochat", chat: false)]
        XCTAssertEqual(GroupPresentation.names(list)["default"], "기본")
        XCTAssertEqual(GroupPresentation.names(list)["dev"], "개발")
        XCTAssertEqual(GroupPresentation.candidates(list).map(\.id), ["default", "dev"])
        // 구성에 이미 들어 있는 프로필은 못 쓰게 됐어도 남는다.
        XCTAssertEqual(GroupPresentation.candidates(list, keeping: ["off"]).map(\.id), ["default", "dev", "off"])
    }

    func testToggledCapsAtFiveAndSkipsFacilitator() {
        XCTAssertEqual(GroupPresentation.toggled(["a"], "b", facilitator: "f"), ["a", "b"])
        XCTAssertEqual(GroupPresentation.toggled(["a", "b"], "a", facilitator: "f"), ["b"])
        XCTAssertEqual(GroupPresentation.toggled(["a"], "f", facilitator: "f"), ["a"])
        XCTAssertEqual(GroupPresentation.toggled(["a", "b", "c", "d", "e"], "z", facilitator: "f").count, 5)
    }

    func testAskMemberAndRowLine() {
        XCTAssertEqual(GroupPresentation.askMember(args: #"{"member":"ops","message":"로그"}"#), "ops")
        XCTAssertNil(GroupPresentation.askMember(args: #"{"member":"#))
        XCTAssertNil(GroupPresentation.askMember(args: nil))
        var running = info
        running.requestState = "running"
        XCTAssertEqual(GroupPresentation.rowLine(running, names: names), "기본·dev·ops · 진행 중")
        XCTAssertEqual(GroupPresentation.rowLine(info, names: names), "기본·dev·ops")
        XCTAssertTrue(GroupPresentation.isActive(running))
        XCTAssertFalse(GroupPresentation.isActive(info))
        XCTAssertFalse(GroupPresentation.isActive(nil))
    }

    func testFailureText() {
        XCTAssertEqual(GroupPresentation.failureText(APIError.conflict(nil), creating: false), "진행 중에는 바꿀 수 없음")
        XCTAssertEqual(GroupPresentation.failureText(APIError.badRequest("profile not eligible: dev"), creating: true),
                       "멤버 프로필 사용 불가 · 앱 대화 확인 필요")
        XCTAssertEqual(GroupPresentation.failureText(APIError.badRequest("x"), creating: true), "입력 확인 필요")
        XCTAssertEqual(GroupPresentation.failureText(APIError.unreachable, creating: true), "만들기 실패 · 연결 확인 필요")
        XCTAssertEqual(GroupPresentation.failureText(APIError.unreachable, creating: false), "저장 실패 · 연결 확인 필요")
    }

    func testPlanStatusLabel() {
        func prompt(_ state: String, _ answer: String?) -> Prompt {
            Prompt(id: "p", kind: "group_plan", chatId: "g", state: state, answer: answer, createdAt: "a", resolvedAt: nil,
                   payload: PromptPayload())
        }
        XCTAssertNil(GroupPlanText.statusLabel(prompt("open", nil)))
        XCTAssertEqual(GroupPlanText.statusLabel(prompt("answered", "approve")), "승인됨")
        XCTAssertEqual(GroupPlanText.statusLabel(prompt("answered", "revise")), "고치기 요청")
        XCTAssertEqual(GroupPlanText.statusLabel(prompt("expired", nil)), "만료됨")
    }

    func testStoreCreateAndUpdateGroup() async {
        let api = FakeAPI()
        let made = Conversation(chatId: "g_9", title: "점검", summary: nil, createdAt: "a", lastActiveAt: "b", archived: 0,
                                lastMessage: nil, kind: "group",
                                group: GroupInfo(facilitator: "default", members: ["dev"], planConfirm: true, requestState: "idle"))
        api.groupResult = .success(made)
        let store = ChatStore(api: api)
        let created = await store.createGroup(title: "점검", facilitator: "default", members: ["dev"], planConfirm: true)
        XCTAssertEqual(try? created.get().chatId, "g_9")
        XCTAssertEqual(store.conversations.first?.chatId, "g_9")
        var renamed = made
        renamed.title = "새 이름"
        renamed.group?.members = ["dev", "ops"]
        api.groupResult = .success(renamed)
        _ = await store.updateGroup("g_9", title: "새 이름", facilitator: nil, members: ["dev", "ops"], planConfirm: nil)
        XCTAssertEqual(store.conversation("g_9")?.title, "새 이름")
        XCTAssertEqual(store.conversation("g_9")?.group?.members, ["dev", "ops"])
        api.groupResult = .failure(.conflict(nil))
        let locked = await store.updateGroup("g_9", title: nil, facilitator: "ops", members: nil, planConfirm: nil)
        guard case .failure(let failure) = locked else { return XCTFail("expected failure") }
        XCTAssertEqual(failure.text, "진행 중에는 바꿀 수 없음")
        XCTAssertEqual(store.conversation("g_9")?.title, "새 이름")
    }

    func testPlanCardRoutesBeforeWaitLine() {
        // 플러그인은 계획 카드를 system 메시지로 저장한다.
        XCTAssertEqual(GroupPresentation.card(isGroup: true, role: .system, promptId: "p", promptKind: "group_plan"), .plan)
        XCTAssertEqual(GroupPresentation.card(isGroup: true, role: .system, promptId: "p", promptKind: "approval"), .waitLine)
        XCTAssertEqual(GroupPresentation.card(isGroup: true, role: .system, promptId: "p", promptKind: nil), .waitLine)
        XCTAssertEqual(GroupPresentation.card(isGroup: false, role: .system, promptId: "p", promptKind: "approval"), .prompt)
        XCTAssertEqual(GroupPresentation.card(isGroup: false, role: .system, promptId: "p", promptKind: nil), .message)
        XCTAssertEqual(GroupPresentation.card(isGroup: true, role: .assistant, promptId: nil, promptKind: nil), .message)
    }

    func testReviseFailureClosedVersusRetry() {
        XCTAssertEqual(GroupPresentation.reviseFailure(promptStillOpen: false), .closed)
        XCTAssertEqual(GroupPresentation.reviseFailure(promptStillOpen: true), .retry)
        XCTAssertEqual(GroupPresentation.planClosedText, "이미 처리된 계획")
    }

    // MARK: - 최종 리뷰 수정

    private func planPrompt(state: String = "open") -> Prompt {
        Prompt(id: "p_g", kind: "group_plan", chatId: "g_1", state: state, answer: nil, createdAt: "a", resolvedAt: nil,
               payload: PromptPayload(requestId: "r1", assignments: [GroupAssignment(member: "dev", task: "고치기")]))
    }

    func testInboxPromptCardStyleForPlan() {
        // 편지함의 계획 카드는 질문 카드(자유 입력 → text)가 아니라 계획 카드(choice approve)로 그린다.
        XCTAssertEqual(PromptText.style(planPrompt()), .plan)
        var other = planPrompt()
        other.kind = "approval"; XCTAssertEqual(PromptText.style(other), .approval)
        other.kind = "memory"; XCTAssertEqual(PromptText.style(other), .memory)
        other.kind = "clarify"; XCTAssertEqual(PromptText.style(other), .question)
        XCTAssertEqual(PromptText.title(other), "❓ 질문")
        other.kind = "approval"; XCTAssertEqual(PromptText.title(other), "⚠️ 승인 요청")
        XCTAssertEqual(PromptText.title(planPrompt()), "실행 계획")
        // 고치기는 그룹 대화에서: 계획 카드의 chatId가 그룹이다.
        XCTAssertEqual(GroupPlanText.reviseChatId(planPrompt()), "g_1")
        var orphan = planPrompt(); orphan.chatId = ""
        XCTAssertNil(GroupPlanText.reviseChatId(orphan))
        XCTAssertEqual(inboxIcon("group_plan"), "list.bullet.clipboard")
    }

    func testHomeRowForPlan() {
        let item = InboxItem(id: "i", kind: "group_plan", title: "계획 확인: 점검 팀", body: "- dev: 고치기", sourceJob: nil,
                             chatId: "g_1", createdAt: "a", readAt: nil, resolvedAt: nil, prompt: planPrompt())
        XCTAssertEqual(HomePresentation.promptTitle(item), "점검 팀")
        XCTAssertEqual(HomePresentation.promptSubtitle(item, conversationTitle: "점검 팀"), "계획 확인", "같은 이름은 한 번만")
        XCTAssertEqual(HomePresentation.promptSubtitle(item, conversationTitle: "다른 이름"), "다른 이름 · 계획 확인")
        XCTAssertEqual(HomePresentation.promptSubtitle(item, conversationTitle: nil), "계획 확인")
    }

    func testAskLineOnlyForSuccessfulAsk() {
        let args = #"{"member":"ops","message":"로그"}"#
        var call = ToolCall(name: "group_ask", args: args, status: "ok", result: #"{"ok": true, "status": "requested"}"#)
        XCTAssertEqual(GroupPresentation.askMember(call), "ops")
        call.status = "running"; call.result = nil
        XCTAssertEqual(GroupPresentation.askMember(call), "ops", "도는 중에는 줄")
        call.status = "ok"; call.result = #"{"error": "그룹 멤버 아님", "members": ["dev"]}"#
        XCTAssertNil(GroupPresentation.askMember(call), "도구가 error를 돌려주면 일반 도구 카드")
        call.status = "failed"; call.result = nil; call.error = "blocked"
        XCTAssertNil(GroupPresentation.askMember(call))
        let other = ToolCall(name: "group_plan", args: args, status: "ok")
        XCTAssertNil(GroupPresentation.askMember(other))
    }

    func testGroupToolDisplayNames() {
        XCTAssertEqual(ToolCallPresentation.displayName("group_ask"), "멤버에게 묻기")
        XCTAssertEqual(ToolCallPresentation.displayName("group_plan"), "계획 올리기")
        XCTAssertEqual(ToolCallPresentation.displayName("group_finish"), "마무리 보고")
        XCTAssertEqual(ToolCallPresentation.displayName("group_propose"), "그룹 제안")
    }

    func testPlanConfirmLockedWhileRequestRuns() {
        // 요청이 도는 동안은 진행자·멤버와 같이 계획 확인도 못 바꾼다(서버 409). 이름은 바꿀 수 있다.
        XCTAssertTrue(GroupPresentation.changeLocked(lineupChanged: false, planConfirmChanged: true, active: true))
        XCTAssertTrue(GroupPresentation.changeLocked(lineupChanged: true, planConfirmChanged: false, active: true))
        XCTAssertFalse(GroupPresentation.changeLocked(lineupChanged: false, planConfirmChanged: false, active: true))
        XCTAssertFalse(GroupPresentation.changeLocked(lineupChanged: true, planConfirmChanged: true, active: false))
    }
}

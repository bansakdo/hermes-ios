import XCTest
@testable import Hermes

private let t0 = "2026-11-25T09:00:00.000000+09:00"

private func proposal(state: String = "open", answer: String? = nil, error: String? = nil, group: String? = nil) -> Prompt {
    Prompt(id: "p_g", kind: "group_proposal", chatId: "c_1", state: state, answer: answer, createdAt: t0,
           resolvedAt: state == "open" ? nil : t0,
           payload: PromptPayload(error: error, title: "배포 점검", facilitator: "default", members: ["dev", "ops"],
                                  planConfirm: true, brief: "배포 지연 봐 줘", groupChatId: group))
}

private func decoder() -> JSONDecoder {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return d
}

@MainActor
final class GroupProposalTests: XCTestCase {
    private var api: FakeAPI!
    private var store: InboxStore!

    override func setUp() async throws {
        api = FakeAPI()
        store = InboxStore(api: api)
    }

    func testPayloadDecodesProposalFields() throws {
        let json = #"""
        {"id":"p_g","kind":"group_proposal","chat_id":"c_1","state":"answered","answer":"create","created_at":"t","resolved_at":"t",
         "payload":{"title":"점검","facilitator":"default","members":["dev"],"plan_confirm":false,"brief":"b","group_chat_id":"g_9"}}
        """#
        let p = try decoder().decode(Prompt.self, from: Data(json.utf8))
        XCTAssertEqual(p.payload.title, "점검")
        XCTAssertEqual(p.payload.facilitator, "default")
        XCTAssertEqual(p.payload.members, ["dev"])
        XCTAssertEqual(p.payload.planConfirm, false)
        XCTAssertEqual(p.payload.brief, "b")
        XCTAssertEqual(p.payload.groupChatId, "g_9")
    }

    func testMessageDecodesLinkChatId() throws {
        let base = #"{"id":"m","chat_id":"c_1","role":"system","content":"그룹으로 이어감","status":"final","created_at":"t","updated_at":"t","client_msg_id":null"#
        let linked = try decoder().decode(ChatMessage.self, from: Data((base + #","link_chat_id":"g_9"}"#).utf8))
        XCTAssertEqual(linked.linkChatId, "g_9")
        XCTAssertEqual(GroupProposalText.linkTarget(linked), "g_9")
        let plain = try decoder().decode(ChatMessage.self, from: Data((base + #","link_chat_id":null}"#).utf8))
        XCTAssertNil(GroupProposalText.linkTarget(plain))
        let legacy = try decoder().decode(ChatMessage.self, from: Data((base + "}").utf8))
        XCTAssertNil(legacy.linkChatId)
        var user = linked
        user.role = .user
        XCTAssertNil(GroupProposalText.linkTarget(user))
    }

    func testStatusLabels() {
        XCTAssertNil(GroupProposalText.statusLabel(proposal()))
        XCTAssertEqual(GroupProposalText.statusLabel(proposal(state: "answered", answer: "create")), "만들어짐")
        XCTAssertEqual(GroupProposalText.statusLabel(proposal(state: "answered", answer: "dismiss")), "넘김")
        XCTAssertEqual(GroupProposalText.statusLabel(proposal(state: "closed")), "처리됨")
        XCTAssertEqual(PromptText.statusLabel(proposal(state: "closed")), "처리됨")
        XCTAssertEqual(PromptText.style(proposal()), .proposal)
        XCTAssertEqual(PromptText.title(proposal()), "👥 그룹 제안")
    }

    func testLineupLineAndPlanConfirm() {
        XCTAssertEqual(GroupProposalText.lineLine(proposal(), names: ["default": "기본"]), "기본·dev·ops")
        XCTAssertEqual(GroupProposalText.planConfirmText(proposal()), "계획 확인 켬")
        var off = proposal()
        off.payload.planConfirm = false
        XCTAssertEqual(GroupProposalText.planConfirmText(off), "계획 확인 끔")
    }

    func testLineupJSONHasWireKeys() throws {
        let text = try XCTUnwrap(GroupProposalText.lineupJSON(title: "새 이름", facilitator: "ops", members: ["dev"], planConfirm: false))
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        XCTAssertEqual(Set(obj.keys), ["title", "facilitator", "members", "plan_confirm"])
        XCTAssertEqual(obj["title"] as? String, "새 이름")
        XCTAssertEqual(obj["facilitator"] as? String, "ops")
        XCTAssertEqual(obj["members"] as? [String], ["dev"])
        XCTAssertEqual(obj["plan_confirm"] as? Bool, false)
    }

    func testChooseSendsChoiceNotText() async {
        api.answerResult = .success(proposal(state: "answered", answer: "dismiss"))
        let ok = await store.choose(proposal(), "dismiss")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.answerCalls.count, 1)
        XCTAssertEqual(api.answerCalls[0].choice, "dismiss")
        XCTAssertNil(api.answerCalls[0].text)
        XCTAssertEqual(store.prompt("p_g")?.state, "answered")
    }

    func testCreateSendsCreateAndReturnsGroupId() async {
        api.answerResult = .success(proposal(state: "answered", answer: "create", group: "g_9"))
        let r = await store.createProposal("p_g")
        XCTAssertEqual(try? r.get(), "g_9")
        XCTAssertEqual(api.answerCalls[0].choice, "create")
        XCTAssertNil(api.answerCalls[0].text)
    }

    func testEditedCreateSendsLineupText() async {
        api.answerResult = .success(proposal(state: "answered", answer: "create", group: "g_9"))
        let json = GroupProposalText.lineupJSON(title: "고침", facilitator: "default", members: ["dev"], planConfirm: true)
        _ = await store.createProposal("p_g", lineupJSON: json)
        XCTAssertEqual(api.answerCalls[0].choice, "create")
        XCTAssertEqual(api.answerCalls[0].text, json)
    }

    func testFailedCreateKeepsCardOpenWithReason() async {
        store.apply(.promptCreated(proposal()))
        let failed = proposal(error: "profile not eligible: dev")
        api.answerResult = .failure(.promptFailed(failed))
        let r = await store.createProposal("p_g")
        guard case .failure(let f) = r else { return XCTFail("should fail") }
        XCTAssertEqual(f.text, "프로필 사용 불가 · 앱 대화 확인 필요")
        XCTAssertTrue(store.prompt("p_g")?.isOpen == true)
        XCTAssertEqual(store.prompt("p_g")?.payload.error, "profile not eligible: dev")
    }

    func testBadLineupShowsReasonAndKeepsCardOpen() async {
        store.apply(.promptCreated(proposal()))
        api.answerResult = .failure(.badRequest("profile not eligible: dev"))
        let r = await store.createProposal("p_g", lineupJSON: "{}")
        guard case .failure(let f) = r else { return XCTFail("should fail") }
        XCTAssertEqual(f.text, "멤버 프로필 사용 불가 · 앱 대화 확인 필요")
        XCTAssertTrue(store.prompt("p_g")?.isOpen == true)
    }

    func testAlreadyAnsweredConflictClosesCard() async {
        store.apply(.promptCreated(proposal()))
        api.answerResult = .failure(.conflict(proposal(state: "answered", answer: "create", group: "g_9")))
        let r = await store.createProposal("p_g")
        guard case .failure(let f) = r else { return XCTFail("should fail") }
        XCTAssertEqual(f.text, GroupProposalText.closedText)
        XCTAssertFalse(store.prompt("p_g")?.isOpen == true)
    }

    func testOpenConflictWhileAnotherAnswerRunsShowsClosedText() async {
        store.apply(.promptCreated(proposal()))
        api.answerResult = .failure(.conflict(proposal()))
        let r = await store.createProposal("p_g")
        guard case .failure(let f) = r else { return XCTFail("should fail") }
        XCTAssertEqual(f.text, GroupProposalText.closedText)
    }

    func testServerSideReasonsGetOwnText() {
        XCTAssertEqual(GroupProposalText.errorText("profiles unavailable"), "만들기 실패 · 잠시 후 다시")
        XCTAssertEqual(GroupProposalText.errorText("profile not eligible: x"), "프로필 사용 불가 · 앱 대화 확인 필요")
        XCTAssertEqual(GroupProposalText.errorText("title must be a string"), "만들기 실패 · 입력 확인 필요")
    }

    func testPromptUpdatedEventDecodesAndReplacesStoredPrompt() {
        let json = #"""
        {"type":"prompt.updated","data":{"id":"p_g","kind":"group_proposal","chat_id":"c_1","state":"open","answer":null,
         "created_at":"t","resolved_at":null,"payload":{"title":"점검","error":"profile not eligible: dev"}}}
        """#
        store.apply(.promptCreated(proposal()))
        let event = EventStream.decode(json)
        guard case .promptUpdated(let p) = event else { return XCTFail("\(event)") }
        store.apply(event)
        XCTAssertEqual(p.payload.error, "profile not eligible: dev")
        XCTAssertEqual(store.prompt("p_g")?.payload.error, "profile not eligible: dev")
    }

    func testProposalRoutesToCardInOrdinaryChatNotWaitLine() {
        XCTAssertEqual(GroupPresentation.card(isGroup: false, role: .system, promptId: "p_g", promptKind: "group_proposal"), .prompt)
        XCTAssertEqual(GroupPresentation.card(isGroup: true, role: .system, promptId: "p_g", promptKind: "group_proposal"), .prompt)
    }
}

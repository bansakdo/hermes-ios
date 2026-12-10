import XCTest
@testable import Hermes

private let t0 = "2026-11-14T09:00:00.000000+09:00"

private func prompt(_ id: String = "p_1", state: String = "open", answer: String? = nil) -> Prompt {
    Prompt(id: id, kind: "approval", chatId: "c_1", state: state, answer: answer, createdAt: t0,
           resolvedAt: state == "open" ? nil : t0,
           payload: PromptPayload(command: "rm -rf x", description: "삭제",
                                  actions: [PromptAction(label: "허용", choice: "once")], smartDenied: false))
}

private func clarify(_ id: String = "p_2") -> Prompt {
    Prompt(id: id, kind: "clarify", chatId: "c_1", state: "open", answer: nil, createdAt: t0, resolvedAt: nil,
           payload: PromptPayload(question: "어느 과일?", choices: ["배", "사과"]))
}

private func item(_ id: String, kind: String = "notice", read: Bool = false, prompt: Prompt? = nil) -> InboxItem {
    InboxItem(id: id, kind: kind, title: "t", body: "b", sourceJob: nil, chatId: "c_1", createdAt: t0,
              readAt: read ? t0 : nil, resolvedAt: nil, prompt: prompt)
}

@MainActor
final class InboxStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: InboxStore!

    override func setUp() async throws {
        api = FakeAPI()
        store = InboxStore(api: api)
    }

    func testRefreshLoadsItemsAndUnreadCount() async {
        api.inboxItems = [item("i_1"), item("i_2", kind: "approval", prompt: prompt())]
        api.inboxUnread = 2
        await store.refresh()
        XCTAssertEqual(store.items.map(\.id), ["i_1", "i_2"])
        XCTAssertEqual(store.unread, 2)
        XCTAssertEqual(store.prompt("p_1")?.state, "open")
        XCTAssertEqual(store.openItems.map(\.id), ["i_2"])
        XCTAssertEqual(store.otherItems.map(\.id), ["i_1"])
    }

    func testLastRefreshSucceededOnlyWhenListApplied() async {
        XCTAssertFalse(store.lastRefreshSucceeded)
        api.inboxUnread = 1
        await store.refresh()
        XCTAssertTrue(store.lastRefreshSucceeded)
        api.inboxError = .unreachable
        await store.refresh()
        XCTAssertFalse(store.lastRefreshSucceeded, "실패하면 배지를 예전 수로 덮지 않게")
        api.inboxError = nil
        api.cancelReads = true
        await store.refresh()
        XCTAssertFalse(store.lastRefreshSucceeded, "취소도 성공이 아니다")
    }

    func testInboxCreatedEventPrependsAndCountsUnread() {
        store.apply(.inboxCreated(item("i_0")))
        store.apply(.inboxCreated(item("i_1")))
        store.apply(.inboxCreated(item("i_1")))
        XCTAssertEqual(store.items.map(\.id), ["i_1", "i_0"])
        XCTAssertEqual(store.unread, 2)
    }

    func testInboxCreatedAlreadyReadDoesNotCount() {
        store.apply(.inboxCreated(item("i_1", read: true)))
        XCTAssertEqual(store.unread, 0)
    }

    func testPromptResolvedUpdatesItemAndMap() {
        store.apply(.inboxCreated(item("i_1", kind: "approval", prompt: prompt())))
        store.apply(.promptResolved(prompt(state: "answered", answer: "once")))
        XCTAssertEqual(store.prompt("p_1")?.state, "answered")
        XCTAssertEqual(store.items[0].prompt?.answer, "once")
        XCTAssertTrue(store.openItems.isEmpty)
        XCTAssertEqual(store.otherItems.map(\.id), ["i_1"])
    }

    func testMarkReadDecrementsUnread() async {
        api.inboxItems = [item("i_1")]
        api.inboxUnread = 1
        await store.refresh()
        await store.markRead("i_1")
        XCTAssertEqual(store.unread, 0)
        XCTAssertNotNil(store.items[0].readAt)
        await store.markRead("i_1")
        XCTAssertEqual(api.markReadCalls, ["i_1"])
    }

    func testMarkReadFailureRefreshes() async {
        api.inboxItems = [item("i_1")]
        api.inboxUnread = 1
        await store.refresh()
        api.markReadError = .unreachable
        await store.markRead("i_1")
        XCTAssertEqual(store.unread, 1)
        XCTAssertNil(store.items[0].readAt)
        XCTAssertEqual(api.inboxCalls, 2)
    }

    /// 서버와 스토어에 같은 항목을 둔다(읽음 표시가 서버 호출을 거치므로).
    private func load(_ items: [InboxItem], unread: Int) async {
        api.inboxItems = items
        api.inboxUnread = unread
        await store.refresh()
    }

    func testAnswerSuccessUpdatesPrompt() async {
        await load([item("i_1", kind: "approval", prompt: prompt())], unread: 1)
        api.answerResult = .success(prompt(state: "answered", answer: "once"))
        let ok = await store.answer("p_1", choice: "once")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.prompt("p_1")?.state, "answered")
    }

    func testAnswerConflictAppliesServerPrompt() async {
        await load([item("i_1", kind: "approval", prompt: prompt())], unread: 1)
        api.answerResult = .failure(.conflict(prompt(state: "expired")))
        let ok = await store.answer("p_1", choice: "once")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.prompt("p_1")?.state, "expired")
        XCTAssertEqual(store.items[0].prompt?.state, "expired")
        XCTAssertNil(store.answerErrors["p_1"])
    }

    func testMemoryCardRefusalKeepsReturnedPromptOpenAndUnread() async {
        await load([item("i_1", kind: "memory", prompt: prompt())], unread: 1)
        var refused = prompt()
        refused.payload.error = "over_limit"
        api.answerResult = .failure(.promptFailed(refused))
        let ok = await store.answer("p_1", choice: "approve")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.prompt("p_1")?.payload.error, "over_limit")
        XCTAssertEqual(store.prompt("p_1")?.state, "open")
        XCTAssertEqual(store.unread, 1)
        XCTAssertTrue(api.markReadCalls.isEmpty)
    }

    func testAnswerMarksLinkedItemRead() async {
        await load([item("i_0"), item("i_1", kind: "approval", prompt: prompt())], unread: 2)
        api.answerResult = .success(prompt(state: "answered", answer: "once"))
        _ = await store.answer("p_1", choice: "once")
        XCTAssertEqual(store.unread, 1)
        XCTAssertNotNil(store.items.first { $0.id == "i_1" }?.readAt)
        XCTAssertNil(store.items.first { $0.id == "i_0" }?.readAt)
        XCTAssertEqual(api.markReadCalls, ["i_1"])
    }

    func testAnswerConflictMarksLinkedItemRead() async {
        await load([item("i_1", kind: "approval", prompt: prompt())], unread: 1)
        api.answerResult = .failure(.conflict(prompt(state: "expired")))
        _ = await store.answer("p_1", choice: "once")
        XCTAssertEqual(store.unread, 0)
        XCTAssertNotNil(store.items[0].readAt)
        XCTAssertEqual(api.markReadCalls, ["i_1"])
    }

    func testClarifyChoiceIsSentAsText() async {
        await load([item("i_2", kind: "clarify", prompt: clarify())], unread: 1)
        api.answerResult = .success(clarify())
        _ = await store.choose(clarify(), "배")
        XCTAssertEqual(api.answerCalls.map(\.id), ["p_2"])
        XCTAssertNil(api.answerCalls[0].choice)
        XCTAssertEqual(api.answerCalls[0].text, "배")
    }

    func testApprovalChoiceIsSentAsChoice() async {
        await load([item("i_1", kind: "approval", prompt: prompt())], unread: 1)
        api.answerResult = .success(prompt(state: "answered", answer: "once"))
        _ = await store.choose(prompt(), "once")
        XCTAssertEqual(api.answerCalls[0].choice, "once")
        XCTAssertNil(api.answerCalls[0].text)
    }

    func testMemoryChoiceIsSentAsChoice() async {
        let m = Prompt(id: "p_m", kind: "memory", chatId: "", state: "open", answer: nil, createdAt: t0, resolvedAt: nil,
                       payload: PromptPayload(target: "user", lines: [MemoryChangeLine(op: "add", text: "x")]))
        await load([item("i_m", kind: "memory", prompt: m)], unread: 1)
        api.answerResult = .success(m)
        _ = await store.choose(m, "approve")
        XCTAssertEqual(api.answerCalls[0].choice, "approve")
        XCTAssertNil(api.answerCalls[0].text)
    }

    func testGroupPlanChoiceIsSentAsChoice() async {
        let g = Prompt(id: "p_g", kind: "group_plan", chatId: "g_1", state: "open", answer: nil, createdAt: t0, resolvedAt: nil,
                       payload: PromptPayload(requestId: "r1", assignments: [GroupAssignment(member: "dev", task: "x")]))
        await load([item("i_g", kind: "group_plan", prompt: g)], unread: 1)
        api.answerResult = .success(g)
        _ = await store.choose(g, "approve")
        XCTAssertEqual(api.answerCalls[0].choice, "approve")
        XCTAssertNil(api.answerCalls[0].text)
    }

    func testAnswerFailureShowsMessageUntilNextAttempt() async {
        await load([item("i_1", kind: "approval", prompt: prompt())], unread: 1)
        api.answerResult = .failure(.badRequest("text required"))
        let ok = await store.answer("p_1", choice: "once")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.answerErrors["p_1"], "응답 전송 실패 · 다시 시도 필요")
        XCTAssertEqual(store.unread, 1)
        XCTAssertTrue(api.markReadCalls.isEmpty)
        api.answerResult = .success(prompt(state: "answered", answer: "once"))
        _ = await store.answer("p_1", choice: "once")
        XCTAssertNil(store.answerErrors["p_1"])
    }

    func testFollowupReturnsChatId() async {
        let chatId = await store.followup("i_1")
        XCTAssertEqual(chatId, "c_follow")
        XCTAssertNil(store.followupErrors["i_1"])
    }

    func testFollowupFailureShowsMessageUntilNextAttempt() async {
        api.followupError = .unreachable
        let chatId = await store.followup("i_1")
        XCTAssertNil(chatId)
        XCTAssertEqual(store.followupErrors["i_1"], "대화 생성 실패 · 다시 시도 필요")
        api.followupError = nil
        _ = await store.followup("i_1")
        XCTAssertNil(store.followupErrors["i_1"])
    }

    func testFirstLoadFailureThenSuccess() async {
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(store.loadFailed)
        api.inboxError = .unreachable
        await store.refresh()
        XCTAssertFalse(store.loaded)
        XCTAssertTrue(store.loadFailed)
        api.inboxError = nil
        api.inboxItems = [item("i_1")]
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
        api.inboxError = .unreachable
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
    }

    /// 취소(화면을 떠나 작업이 끝남)는 실패가 아니다: 상태를 건드리지 않는다.
    func testCancelledRefreshLeavesStateUntouched() async {
        api.cancelReads = true
        await store.refresh()
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(store.loadFailed)
    }

    func testClosedPromptClearsAnswerError() async {
        api.answerResult = .failure(.server(500))
        let p = prompt()
        store.apply(.promptCreated(p))
        _ = await store.answer(p.id, choice: "once")
        XCTAssertNotNil(store.answerErrors[p.id])
        // 다른 기기에서 처리돼 닫힌 이벤트가 오면 오류 문구도 사라진다.
        store.apply(.promptResolved(prompt(state: "answered", answer: "once")))
        XCTAssertNil(store.answerErrors[p.id])
    }
}

final class InboxDecodingTests: XCTestCase {
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    private let approvalJSON = """
    {"id":"i_1","kind":"approval","title":"승인 요청","body":"b","source_job":null,"chat_id":"c_1",\
    "created_at":"2026-11-14T09:00:00Z","read_at":null,"resolved_at":null,\
    "prompt":{"id":"p_1","kind":"approval","chat_id":"c_1","state":"open","answer":null,\
    "created_at":"2026-11-14T09:00:00Z","resolved_at":null,\
    "payload":{"command":"rm x","description":"삭제","actions":[{"label":"허용","choice":"once"}],"smart_denied":true}}}
    """
    private let clarifyJSON = """
    {"id":"i_2","kind":"clarify","title":"질문","body":"b","source_job":"job1","chat_id":null,\
    "created_at":"2026-11-14T09:00:00Z","read_at":"2026-11-14T09:01:00Z","resolved_at":null,\
    "prompt":{"id":"p_2","kind":"clarify","chat_id":"c_1","state":"answered","answer":"a",\
    "created_at":"2026-11-14T09:00:00Z","resolved_at":"2026-11-14T09:02:00Z",\
    "payload":{"question":"어느 것?","choices":["a","b"]}}}
    """

    func testDecodesApprovalItem() throws {
        let item = try decoder.decode(InboxItem.self, from: Data(approvalJSON.utf8))
        XCTAssertEqual(item.prompt?.payload.command, "rm x")
        XCTAssertEqual(item.prompt?.payload.actions, [PromptAction(label: "허용", choice: "once")])
        XCTAssertEqual(item.prompt?.payload.smartDenied, true)
        XCTAssertEqual(item.prompt?.isOpen, true)
        XCTAssertNil(item.readAt)
    }

    func testDecodesClarifyItem() throws {
        let item = try decoder.decode(InboxItem.self, from: Data(clarifyJSON.utf8))
        XCTAssertEqual(item.sourceJob, "job1")
        XCTAssertNil(item.chatId)
        XCTAssertEqual(item.prompt?.payload.choices, ["a", "b"])
        XCTAssertEqual(item.prompt?.isOpen, false)
    }

    func testDecodesMessageWithPromptId() throws {
        let json = """
        {"id":"m_1","chat_id":"c_1","role":"assistant","content":"x","status":"final",\
        "created_at":"t","updated_at":"t","client_msg_id":null,"prompt_id":"p_1"}
        """
        XCTAssertEqual(try decoder.decode(ChatMessage.self, from: Data(json.utf8)).promptId, "p_1")
    }

    func testDecodesServerEvents() {
        let created = EventStream.decode("{\"type\":\"inbox.created\",\"data\":\(approvalJSON)}")
        guard case .inboxCreated(let item) = created else { return XCTFail("\(created)") }
        XCTAssertEqual(item.id, "i_1")
        let promptJSON = """
        {"id":"p_1","kind":"clarify","chat_id":"c_1","state":"open","answer":null,"created_at":"t","resolved_at":null,\
        "payload":{"question":"q","choices":[]}}
        """
        guard case .promptCreated = EventStream.decode("{\"type\":\"prompt.created\",\"data\":\(promptJSON)}") else {
            return XCTFail("prompt.created")
        }
        guard case .promptResolved = EventStream.decode("{\"type\":\"prompt.resolved\",\"data\":\(promptJSON)}") else {
            return XCTFail("prompt.resolved")
        }
        XCTAssertEqual(EventStream.decode("{\"type\":\"prompt.created\",\"data\":{\"bad\":1}}"), .unknown)
    }

    func testPromptPayloadDecodesClarifyExtras() throws {
        let json = #"""
        {"question":"q","choices":["a","b"],"recommended":[1],"skippable":true,"skip_text":"skip"}
        """#
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let p = try d.decode(PromptPayload.self, from: Data(json.utf8))
        XCTAssertEqual(p.recommended, [1])
        XCTAssertEqual(p.skippable, true)
        XCTAssertEqual(p.skipText, "skip")
        let old = try d.decode(PromptPayload.self, from: Data(#"{"question":"q","choices":["a"]}"#.utf8))
        XCTAssertNil(old.skippable)
        XCTAssertNil(old.recommended)
        XCTAssertNil(old.skipText)
        let nullSkip = try d.decode(PromptPayload.self, from: Data(#"{"question":"q","skippable":false,"skip_text":null}"#.utf8))
        XCTAssertNil(nullSkip.skipText)
    }
}

final class InboxAPIClientTests: XCTestCase {
    /// 카드 선택지 버튼이 실제로 보내는 요청 본문: 질문은 {"text"}, 승인은 {"choice"}.
    @MainActor
    func testChoiceRequestBodies() async throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        defer {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
            try? keychain.set("", for: "token")
        }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let store = InboxStore(api: APIClient(settings: settings, session: URLSession(configuration: cfg)))
        func body() throws -> [String: String] {
            try JSONSerialization.jsonObject(with: StubURLProtocol.lastBody ?? Data()) as? [String: String] ?? [:]
        }
        let answered = """
        {"id":"p_2","kind":"clarify","chat_id":"c_1","state":"answered","answer":"배",\
        "created_at":"t","resolved_at":"t","payload":{"question":"q","choices":["배"]}}
        """
        StubURLProtocol.handler = { _ in (200, Data(answered.utf8)) }
        _ = await store.choose(clarify(), "배")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/prompts/p_2/answer")
        XCTAssertEqual(try body(), ["text": "배"])
        _ = await store.choose(prompt(), "once")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/prompts/p_1/answer")
        XCTAssertEqual(try body(), ["choice": "once"])
    }

    func testConflictCarriesPrompt() async throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        let body = """
        {"error":"expired","prompt":{"id":"p_1","kind":"approval","chat_id":"c_1","state":"expired","answer":null,\
        "created_at":"t","resolved_at":"t","payload":{"command":"x"}}}
        """
        StubURLProtocol.handler = { _ in (409, Data(body.utf8)) }
        do {
            _ = try await client.answerPrompt(id: "p_1", choice: "once", text: nil)
            XCTFail("should throw")
        } catch APIError.conflict(let p) {
            XCTAssertEqual(p?.state, "expired")
        }
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/prompts/p_1/answer")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? keychain.set("", for: "token")
    }
}

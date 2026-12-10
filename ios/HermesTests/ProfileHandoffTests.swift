import XCTest
@testable import Hermes

// 다른 프로필로 이어 가기(넘기기): ··· 메뉴 조건, 프로필 시트, 넘기기 요청·실패 안내, 새 대화로 바꾸기,
// 이어짐 카드의 세 상태·갱신·펼치기, 카드 링크 두 방향, 요약 대기 중 보낸 메시지 아래 안내.

private func profile(_ name: String, display: String = "", isDefault: Bool = false, served: Bool = true,
                     parked: Bool = false, appChat: Bool = true) -> ProfileSummary {
    ProfileSummary(name: name, displayName: display, description: "", isDefault: isDefault, model: nil, provider: nil,
                   standalone: false, parked: parked, served: served, skillCount: 0, cronCount: 0, alias: nil,
                   appChat: ProfileAppChat(enabled: appChat || isDefault, autoRoute: false))
}

private let base = profile("default", isDefault: true)
private let coding = profile("coding", display: "코딩")
private let research = profile("research", display: "리서치")
private let parkedOne = profile("old", display: "옛 프로필", parked: true)
private let closedOne = profile("closed", display: "앱 대화 끔", appChat: false)
private let allProfiles = [base, coding, research, parkedOne, closedOne]

private func source(_ id: String = "c_src", profile: String? = nil) -> Conversation {
    var c = conv(id)
    c.title = "앱 출시 일정 정리"
    c.profile = profile
    c.lastMessage = "이걸 CI 스크립트로 바로 고치고 싶은데"
    return c
}

private func created(_ id: String = "c_new", from src: String = "c_src", profile: String = "coding") -> Conversation {
    var c = conv(id)
    c.title = "앱 출시 일정 정리"
    c.profile = profile
    c.lastActiveAt = "2026-11-28T14:31:00.000000+09:00"
    c.continuedFrom = ChatLink(chatId: src, profile: nil)
    return c
}

private let at = "2026-11-28T14:31:00.000000+09:00"

private func card(_ state: String, summary: String? = nil, cut: Bool = false, turns: Int = 25, recent: Int = 6,
                  chat: String = "c_new", link: String? = "c_src", content: String = "default 대화에서 이어짐",
                  updated: String = at) -> ChatMessage {
    var m = ChatMessage(id: "m_card", chatId: chat, role: .system, content: content, status: .final,
                        createdAt: at, updatedAt: updated, clientMsgId: nil)
    m.via = ChatMessage.handoffInVia
    m.linkChatId = link
    m.handoff = HandoffInfo(state: state, turns: turns, summary: summary, cut: cut,
                            recentTurns: (0..<recent).map { HandoffTurn(user: "질문 \($0)", assistant: "답 \($0)") })
    return m
}

private func marker(chat: String = "c_src", link: String? = "c_new", content: String = "coding 프로필로 넘김") -> ChatMessage {
    var m = ChatMessage(id: "m_marker", chatId: chat, role: .system, content: content, status: .final,
                        createdAt: at, updatedAt: at, clientMsgId: nil)
    m.via = ChatMessage.handoffOutVia
    m.linkChatId = link
    return m
}

private func user(_ id: String = "m_u", dispatch: String? = "pending", local: Bool = false) -> ChatMessage {
    var m = ChatMessage(id: id, chatId: "c_new", role: .user, content: "그럼 CI 스크립트에 빌드 번호 넣는 것부터 해 줘",
                        status: .final, createdAt: at, updatedAt: at, clientMsgId: local ? id : "k_\(id)")
    m.dispatchState = dispatch
    return m
}

// MARK: - ··· 메뉴

final class ProfileHandoffMenuTests: XCTestCase {
    private func can(_ c: Conversation?, hasMessages: Bool = true, readOnly: Bool = false, inCall: Bool = false,
                     profiles: [ProfileSummary] = allProfiles) -> Bool {
        ProfileHandoff.canHandOff(conversation: c, hasMessages: hasMessages, readOnly: readOnly, inCall: inCall, profiles: profiles)
    }

    func testMenuShowsForAnOrdinaryChatWithAnotherProfile() {
        XCTAssertTrue(can(source()))
        XCTAssertEqual(ProfileHandoff.menuTitle, "다른 프로필로 이어 가기")
    }

    func testMenuHiddenForANewChat() {
        XCTAssertFalse(can(nil))
    }

    func testMenuHiddenWhileTheChatHasNoMessages() {
        XCTAssertFalse(can(source(), hasMessages: false))
    }

    func testMenuHiddenForAGroup() {
        var g = source()
        g.kind = "group"
        g.group = GroupInfo(facilitator: "default", members: ["coding"], planConfirm: true, requestState: "idle")
        XCTAssertFalse(can(g))
    }

    func testMenuHiddenWhenTheChatIsReadOnly() {
        XCTAssertFalse(can(source(profile: "old"), readOnly: true))
    }

    func testMenuHiddenDuringACall() {
        XCTAssertFalse(can(source(), inCall: true))
    }

    func testMenuHiddenWithNoOtherProfileToPick() {
        // 기본 대화인데 고를 수 있는 다른 프로필이 없다(꺼짐·앱 대화 끔만 남음).
        XCTAssertFalse(can(source(), profiles: [base, parkedOne, closedOne]))
        // 코딩 대화면 기본이 남아 있다.
        XCTAssertTrue(can(source(profile: "coding"), profiles: [base, coding]))
    }

    func testAnArchivedChatCanBeHandedOffAgain() {
        var c = source()
        c.archived = 1
        c.continuedTo = ChatLink(chatId: "c_new", profile: "coding")
        XCTAssertTrue(can(c))
    }

    func testHasMessagesCountsOnlyConfirmedTurns() {
        XCTAssertFalse(ProfileHandoff.hasTurns([]))
        XCTAssertFalse(ProfileHandoff.hasTurns([user("local", dispatch: nil, local: true)]))
        XCTAssertTrue(ProfileHandoff.hasTurns([user()]))
        XCTAssertTrue(ProfileHandoff.hasTurns([msg("m_a", role: .assistant, at: at)]))
    }
}

// MARK: - 프로필 시트

final class ProfileHandoffPickerTests: XCTestCase {
    func testCurrentProfileIsDimmedAsTalkingNowAndLast() {
        let rows = ProfileHandoff.choices(profiles: allProfiles, current: nil)
        XCTAssertEqual(rows.map(\.name), ["coding", "research", "default"])
        XCTAssertEqual(rows.last?.isCurrent, true)
        XCTAssertEqual(rows.last?.subtitle, "지금 대화 중")
        XCTAssertEqual(rows.filter(\.isCurrent).count, 1)
        XCTAssertEqual(rows.first?.title, "코딩")
    }

    func testANamedConversationMarksItsOwnProfile() {
        let rows = ProfileHandoff.choices(profiles: allProfiles, current: "coding")
        XCTAssertEqual(rows.map(\.name), ["default", "research", "coding"])
        XCTAssertEqual(rows.map(\.isCurrent), [false, false, true])
    }

    func testDefaultNameCountsAsTheDefaultProfile() {
        XCTAssertEqual(ProfileHandoff.choices(profiles: allProfiles, current: "default").filter(\.isCurrent).map(\.name), ["default"])
    }

    func testOffAndClosedProfilesAreLeftOut() {
        let names = ProfileHandoff.choices(profiles: allProfiles, current: nil).map(\.name)
        XCTAssertFalse(names.contains("old"))
        XCTAssertFalse(names.contains("closed"))
    }

    func testSheetCopy() {
        XCTAssertEqual(ProfileHandoff.sheetTitle, "이어 갈 프로필")
        XCTAssertEqual(ProfileHandoff.sheetNotes, ["지금 대화 내용을 요약해 새 대화로 넘김.",
                                                    "고르면 바로 새 대화로 이동, 원래 대화는 보관함으로.",
                                                    "첨부 파일은 이름만 넘김."])
        XCTAssertEqual(ProfileHandoff.sendingText, "넘기는 중")
    }
}

// MARK: - 넘기기 요청과 결과

@MainActor
final class ProfileHandoffStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [source(), conv("c_other")]
        api.profilesList = allProfiles
        api.handoffResult = .success(created())
        store = ChatStore(api: api)
        await store.refresh()
        await store.loadProfiles()
    }

    func testChoosingAProfileHandsOffRightAway() async {
        let picker = HandoffPicker(chatId: "c_src")
        let result = await picker.choose("coding", on: store)
        XCTAssertEqual(result?.chatId, "c_new")
        XCTAssertEqual(api.handoffCalls.count, 1)
        XCTAssertEqual(api.handoffCalls.first?.chatId, "c_src")
        XCTAssertEqual(api.handoffCalls.first?.profile, "coding")
        XCTAssertEqual(api.handoffCalls.first?.clientHandoffId, picker.clientHandoffId(for: "coding"))
        XCTAssertNil(picker.errorText)
    }

    func testATapWhileHandingOffSendsNothingMore() async {
        // 요청이 서버에 닿으면 알리고, 풀어 줄 때까지 응답을 붙든다(시간에 기대지 않는다).
        let (arrivals, arrived) = AsyncStream<Void>.makeStream()
        let (releases, release) = AsyncStream<Void>.makeStream()
        api.handoffGate = {
            arrived.yield()
            for await _ in releases { break }
        }
        let picker = HandoffPicker(chatId: "c_src")
        let first = Task { await picker.choose("coding", on: store) }
        for await _ in arrivals { break }
        XCTAssertEqual(picker.sending, "coding")
        let second = await picker.choose("research", on: store)
        XCTAssertNil(second)
        release.yield()
        release.finish()
        _ = await first.value
        XCTAssertEqual(api.handoffCalls.map(\.profile), ["coding"])
        XCTAssertNil(picker.sending)
    }

    func testOneClientHandoffIdPerSheetAndProfile() async {
        api.handoffResult = .failure(.unreachable)
        let picker = HandoffPicker(chatId: "c_src")
        _ = await picker.choose("coding", on: store)
        _ = await picker.choose("coding", on: store)    // 같은 프로필 다시 시도: 같은 id
        _ = await picker.choose("research", on: store)  // 실패 뒤 다른 프로필: 새 id
        let other = HandoffPicker(chatId: "c_src")
        _ = await other.choose("coding", on: store)     // 새 시트: 새 id
        let ids = api.handoffCalls.map(\.clientHandoffId)
        XCTAssertEqual(ids.count, 4)
        XCTAssertEqual(ids[0], ids[1])
        XCTAssertNotEqual(ids[0], ids[2])
        XCTAssertNotEqual(ids[0], ids[3])
        XCTAssertNotEqual(ids[2], ids[3])
        XCTAssertFalse(ids[0].isEmpty)
    }

    func testFailureShowsHandOffFailedAndKeepsTheSheet() async {
        api.handoffResult = .failure(.server(500))
        let picker = HandoffPicker(chatId: "c_src")
        let result = await picker.choose("coding", on: store)
        XCTAssertNil(result)
        XCTAssertEqual(picker.errorText, "넘기기 실패")
        XCTAssertNil(picker.sending)
        // 실패하면 아무것도 옮기지 않는다.
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_src", "c_other"])
        XCTAssertEqual(store.archivedCount, 0)
    }

    func testAnsweringConflictAsksToWaitForTheAnswer() async {
        api.handoffResult = .failure(.handoffConflict("answering"))
        let picker = HandoffPicker(chatId: "c_src")
        _ = await picker.choose("coding", on: store)
        XCTAssertEqual(picker.errorText, "응답 중 · 답이 끝난 뒤 다시")
    }

    func testOtherConflictsAndRefusalsAreAFailure() async {
        for error: APIError in [.handoffConflict("profile not available"), .badRequest("same profile"), .notFound] {
            api.handoffResult = .failure(error)
            let picker = HandoffPicker(chatId: "c_src")
            _ = await picker.choose("coding", on: store)
            XCTAssertEqual(picker.errorText, "넘기기 실패", "\(error)")
        }
    }

    func testAnotherTryClearsTheOldError() async {
        api.handoffResult = .failure(.handoffConflict("answering"))
        let picker = HandoffPicker(chatId: "c_src")
        _ = await picker.choose("coding", on: store)
        api.handoffResult = .success(created())
        let result = await picker.choose("coding", on: store)
        XCTAssertEqual(result?.chatId, "c_new")
        XCTAssertNil(picker.errorText)
    }

    func testSuccessListsTheNewChatAndArchivesTheSource() async {
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_new", "c_other"])
        XCTAssertEqual(store.archivedCount, 1)
        let src = store.conversation("c_src")
        XCTAssertEqual(src?.isArchived, true)
        XCTAssertEqual(src?.pinned, false)
        XCTAssertEqual(src?.continuedTo, ChatLink(chatId: "c_new", profile: "coding"))
        XCTAssertEqual(store.conversation("c_new")?.profile, "coding")
    }

    func testHandingOffAnArchivedChatKeepsTheArchiveCount() async {
        var archived = source()
        archived.archived = 1
        api.conversationsList = [conv("c_other")]
        api.archivedList = [archived]
        api.archivedCountValue = 1
        await store.refresh()
        _ = await store.archived()
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        XCTAssertEqual(store.archivedCount, 1)
        XCTAssertEqual(store.conversation("c_src")?.continuedTo?.chatId, "c_new")
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_new", "c_other"])
    }

    func testTheArchivedSourceTakesItsPlaceByLastActivity() async {
        var newer = conv("c_newer"); newer.archived = 1; newer.lastActiveAt = "2026-11-20T08:00:00.000000+09:00"
        var older = conv("c_older"); older.archived = 1; older.lastActiveAt = "2026-11-01T08:00:00.000000+09:00"
        api.archivedList = [newer, older]
        _ = await store.archived()
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        // 서버 보관 목록과 같은 최근 활동 순(넘기기는 원래 대화의 활동 시각을 바꾸지 않는다).
        XCTAssertEqual(store.archivedList.map(\.chatId), ["c_newer", "c_src", "c_older"])
    }

    /// 목록 다시 받기(refresh)는 이벤트 뒤 Task로 돈다: 넉넉히 양보한 뒤 호출 수를 본다.
    private func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    func testAMessageInTheArchivedSourceUpdatesItsRowWithoutReloading() async {
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        let later = "2026-11-28T15:00:00.000000+09:00"
        let before = api.conversationsPageCalls
        store.apply(.messageCreated(marker()))
        store.apply(.messageCreated(msg("m_late", chat: "c_src", role: .user, content: "보관된 대화에 보냄", at: later)))
        await settle()
        XCTAssertEqual(api.conversationsPageCalls, before, "보관된 채인 원래 대화의 메시지마다 목록을 다시 받지 않는다")
        let row = store.archivedList.first { $0.chatId == "c_src" }
        XCTAssertEqual(row?.lastActiveAt, later)
        XCTAssertEqual(row?.lastMessage, "보관된 대화에 보냄")
        XCTAssertFalse(store.conversations.contains { $0.chatId == "c_src" })
        // 대조: 목록 어디에도 없는 대화의 새 메시지는 지금처럼 목록을 다시 받는다.
        store.apply(.messageCreated(msg("m_unknown", chat: "c_unknown", role: .user, at: later)))
        await settle()
        XCTAssertGreaterThan(api.conversationsPageCalls, before)
    }

    func testAUserMessageInAnOrdinaryArchivedChatStillReloads() async {
        // 넘기지 않은 보관 대화는 보내면 서버가 보관을 푼다: 목록을 다시 받아 위로 올린다.
        var archived = conv("c_arch"); archived.archived = 1
        api.archivedList = [archived]
        _ = await store.archived()
        let before = api.conversationsPageCalls
        store.apply(.messageCreated(msg("m_back", chat: "c_arch", role: .user, at: at)))
        await settle()
        XCTAssertGreaterThan(api.conversationsPageCalls, before)
    }

    func testDeletingALinkedChatClearsTheLinksToIt() async {
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        let deleted = await store.delete("c_new")
        XCTAssertTrue(deleted)
        XCTAssertNil(store.conversation("c_src")?.continuedTo, "서버처럼 지운 대화를 가리키는 링크는 비운다")
        api.handoffResult = .success(created("c_new2"))
        _ = await HandoffPicker(chatId: "c_src").choose("coding", on: store)
        let deletedSource = await store.delete("c_src", fromArchive: true)
        XCTAssertTrue(deletedSource)
        XCTAssertNil(store.conversation("c_new2")?.continuedFrom)
    }

    func testTheCardUpdateEventRefreshesTheCard() async {
        api.serverMessages = [card("summarizing")]
        _ = await store.open("c_new")
        XCTAssertEqual(store.messages["c_new"]?.first?.handoff?.state, "summarizing")
        store.apply(.messageUpdated(card("ready", summary: "목표: 첫 배포", cut: true,
                                         updated: "2026-11-28T14:31:20.000000+09:00")))
        let updated = store.messages["c_new"]?.first?.handoff
        XCTAssertEqual(updated?.state, "ready")
        XCTAssertEqual(updated?.summary, "목표: 첫 배포")
        XCTAssertFalse(ProfileHandoff.summarizing(store.messages["c_new"] ?? []))
    }
}

// MARK: - 새 대화로 바꾸기

@MainActor
final class ProfileHandoffNavigationTests: XCTestCase {
    func testTheNewChatReplacesTheSourceScreen() {
        let nav = AppNavigation()
        nav.chatPath = [.chat("c_src")]
        nav.replaceChat("c_src", with: "c_new")
        XCTAssertEqual(nav.chatPath, [.chat("c_new")])
    }

    func testAChatOpenedFromSearchIsReplacedToo() {
        let nav = AppNavigation()
        nav.chatPath = [.archived, .message(chatId: "c_src", messageId: "m_1")]
        nav.replaceChat("c_src", with: "c_new")
        XCTAssertEqual(nav.chatPath, [.archived, .chat("c_new")])
    }

    func testAChatOpenedFromHomeStillGoesBackHome() {
        let nav = AppNavigation()
        nav.chatPath = [.fromHome(.chat("c_src"))]
        nav.replaceChat("c_src", with: "c_new")
        XCTAssertEqual(nav.chatPath, [.fromHome(.chat("c_new"))])
    }

    func testOpensTheNewChatWhenTheSourceIsNotOnTop() {
        let nav = AppNavigation(tab: .home)
        nav.chatPath = [.chat("c_other")]
        nav.replaceChat("c_src", with: "c_new")
        XCTAssertEqual(nav.chatPath, [.chat("c_new")])
        XCTAssertEqual(nav.tab, .chat)
    }
}

// MARK: - 이어짐 카드와 넘김 표시

@MainActor
final class ProfileHandoffCardTests: XCTestCase {
    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }

    func testDecodesLinksAndTheCard() throws {
        let convJSON = """
        {"chat_id":"c_new","title":"t","summary":null,"created_at":"a","last_active_at":"a","archived":0,
         "last_message":null,"profile":"coding",
         "continued_from":{"chat_id":"c_src","profile":null},"continued_to":null}
        """
        let c = try decoder().decode(Conversation.self, from: Data(convJSON.utf8))
        XCTAssertEqual(c.continuedFrom, ChatLink(chatId: "c_src", profile: nil))
        XCTAssertNil(c.continuedTo)
        let old = try decoder().decode(Conversation.self, from: Data("""
        {"chat_id":"c_1","title":null,"summary":null,"created_at":"a","last_active_at":"a","archived":0,"last_message":null}
        """.utf8))
        XCTAssertNil(old.continuedFrom)

        let msgJSON = """
        {"id":"m_1","chat_id":"c_new","role":"system","content":"default 대화에서 이어짐","status":"final",
         "created_at":"a","updated_at":"a","client_msg_id":null,"via":"handoff_in","link_chat_id":"c_src",
         "handoff":{"state":"summarizing","turns":34,"summary":null,"cut":true,
                    "recent_turns":[{"user":"질문","assistant":null}]}}
        """
        let m = try decoder().decode(ChatMessage.self, from: Data(msgJSON.utf8))
        XCTAssertTrue(m.isHandoffCard)
        XCTAssertFalse(m.isHandoffMarker)
        XCTAssertEqual(m.handoff, HandoffInfo(state: "summarizing", turns: 34, summary: nil, cut: true,
                                              recentTurns: [HandoffTurn(user: "질문", assistant: nil)]))
        let plain = try decoder().decode(ChatMessage.self, from: Data("""
        {"id":"m_2","chat_id":"c_1","role":"system","content":"x","status":"final","created_at":"a","updated_at":"a",
         "client_msg_id":null,"via":"handoff_out","link_chat_id":"c_new","handoff":null}
        """.utf8))
        XCTAssertTrue(plain.isHandoffMarker)
        XCTAssertNil(plain.handoff)
    }

    func testSummarizingCardShowsTheTurnCount() {
        let body = ProfileHandoff.body(card("summarizing", turns: 34).handoff)!
        XCTAssertEqual(body, .summarizing(turns: 34))
        XCTAssertEqual(ProfileHandoff.statusText(body), "요약 만드는 중 · 34턴")
        XCTAssertFalse(ProfileHandoff.canExpand(body))
    }

    func testReadyCardShowsTheSummary() {
        let body = ProfileHandoff.body(card("ready", summary: "목표: 12월 둘째 주 첫 배포", cut: true).handoff)!
        XCTAssertEqual(body, .summary("목표: 12월 둘째 주 첫 배포"))
        XCTAssertNil(ProfileHandoff.statusText(body))
        XCTAssertTrue(ProfileHandoff.canExpand(body))
        XCTAssertEqual(ProfileHandoff.expandText(expanded: false), "넘긴 내용 전체 보기")
        XCTAssertEqual(ProfileHandoff.expandText(expanded: true), "접기")
    }

    func testReadyCardWithoutSummaryCarriedTheWholeConversation() {
        let body = ProfileHandoff.body(card("ready", cut: false, turns: 4, recent: 4).handoff)!
        XCTAssertEqual(body, .whole(turns: 4))
        XCTAssertEqual(ProfileHandoff.statusText(body), "대화 원문 4턴 그대로 넘김")
        XCTAssertTrue(ProfileHandoff.canExpand(body))
    }

    func testReadyCutCardWithoutSummaryCarriedRecentTurnsOnly() {
        let body = ProfileHandoff.body(card("ready", cut: true, turns: 5, recent: 5).handoff)!
        XCTAssertEqual(body, .recent(turns: 5))
        XCTAssertEqual(ProfileHandoff.statusText(body), "최근 대화 원문 5턴만 넘김")
    }

    func testFailedCardWarnsRecentTurnsOnly() {
        let body = ProfileHandoff.body(card("failed", cut: true).handoff)!
        XCTAssertEqual(body, .failed(turns: 6))
        XCTAssertEqual(ProfileHandoff.statusText(body), "요약 실패 · 최근 대화 원문 6턴만 넘김")
        XCTAssertTrue(ProfileHandoff.canExpand(body))
    }

    func testACardWithoutCarriedDetailShowsOnlyItsHeader() {
        // 넘긴 내용(handoff)이 없는 카드: `대화 원문 0턴 그대로 넘김` 같은 줄을 만들지 않는다.
        var bare = card("ready")
        bare.handoff = nil
        XCTAssertNil(ProfileHandoff.body(bare.handoff))
        XCTAssertEqual(ProfileHandoff.cardTitle(bare, conversation: created(), profiles: allProfiles), "기본 프로필 대화에서 이어짐")
        XCTAssertEqual(ProfileHandoff.link(bare, conversation: created()), "c_src")
    }

    func testExpandingTheCardIsRememberedPerCard() {
        let memory = ChatRowMemory()
        let key = ChatRowMemory.handoffKey("m_card")
        XCTAssertFalse(memory.isExpanded(key))
        memory.toggle(key)
        XCTAssertTrue(memory.isExpanded(key))
        XCTAssertFalse(memory.isExpanded(ChatRowMemory.handoffKey("m_other")))
    }

    func testTheCardLinksBackToTheSource() {
        XCTAssertEqual(ProfileHandoff.link(card("ready"), conversation: created()), "c_src")
        // 원래 대화가 지워지면 서버가 continued_from을 null로 보낸다: 링크를 거둔다.
        var orphan = created()
        orphan.continuedFrom = nil
        XCTAssertNil(ProfileHandoff.link(card("ready"), conversation: orphan))
        // 대화를 아직 모르면 메시지의 링크를 그대로 쓴다.
        XCTAssertEqual(ProfileHandoff.link(card("ready"), conversation: nil), "c_src")
    }

    func testTheMarkerLinksToTheNewChat() {
        var src = source()
        src.continuedTo = ChatLink(chatId: "c_new", profile: "coding")
        XCTAssertEqual(ProfileHandoff.link(marker(), conversation: src), "c_new")
        // 새 대화가 지워지면 continued_to가 null이다.
        XCTAssertNil(ProfileHandoff.link(marker(), conversation: source()))
        XCTAssertNil(ProfileHandoff.link(marker(link: nil), conversation: src))
        XCTAssertNil(ProfileHandoff.link(user(), conversation: src))
    }

    func testCardAndMarkerTitlesUseDisplayNames() {
        XCTAssertEqual(ProfileHandoff.cardTitle(card("ready"), conversation: created(), profiles: allProfiles),
                       "기본 프로필 대화에서 이어짐")
        // 원래 대화가 지워져 링크가 없으면 카드 글에서 프로필을 읽는다.
        XCTAssertEqual(ProfileHandoff.cardTitle(card("ready", content: "research 대화에서 이어짐"), conversation: nil,
                                                profiles: allProfiles), "리서치 프로필 대화에서 이어짐")
        XCTAssertEqual(ProfileHandoff.markerTitle(marker(), profiles: allProfiles), "코딩 프로필로 넘김")
        XCTAssertEqual(ProfileHandoff.markerTitle(marker(content: "default 프로필로 넘김"), profiles: allProfiles), "기본 프로필로 넘김")
        XCTAssertEqual(ProfileHandoff.openSourceText, "원래 대화")
        XCTAssertEqual(ProfileHandoff.continueText, "새 대화에서 계속")
    }

    func testAMessageSentWhileSummarizingSaysItWaits() {
        XCTAssertEqual(ProfileHandoff.waitsForSummaryText, "요약 끝나면 전송")
        XCTAssertTrue(ProfileHandoff.summarizing([card("summarizing"), user()]))
        XCTAssertFalse(ProfileHandoff.summarizing([card("ready"), user()]))
        XCTAssertFalse(ProfileHandoff.summarizing([user()]))
        XCTAssertTrue(ProfileHandoff.waitsForSummary(user(), summarizing: true))
        XCTAssertTrue(ProfileHandoff.waitsForSummary(user("l", dispatch: nil, local: true), summarizing: true))
        XCTAssertFalse(ProfileHandoff.waitsForSummary(user(), summarizing: false))
        XCTAssertFalse(ProfileHandoff.waitsForSummary(user(dispatch: "delivered"), summarizing: true))
        XCTAssertFalse(ProfileHandoff.waitsForSummary(user(dispatch: "queued"), summarizing: true))
        XCTAssertFalse(ProfileHandoff.waitsForSummary(user(dispatch: "failed"), summarizing: true))
        XCTAssertFalse(ProfileHandoff.waitsForSummary(msg("m_a", chat: "c_new", role: .assistant, at: at), summarizing: true))
    }

    func testTheCardRowIsEstimatedTallerThanASystemLine() {
        let row = ChatRowModel(id: "m_card", content: .message(card("summarizing"), hideReasoning: false))
        XCTAssertGreaterThan(row.estimatedHeight, 44)
    }

    func testArchivedChatTitleLineSaysArchived() {
        XCTAssertEqual(ProfileChat.titleLineText("기본", archived: true), "기본 · 보관됨")
        XCTAssertEqual(ProfileChat.titleLineText("코딩", archived: false), "코딩")
    }
}

// MARK: - HTTP

final class ProfileHandoffAPITests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastBody = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func testHandoffPostsProfileAndClientId() async throws {
        StubURLProtocol.handler = { _ in (201, Data("""
        {"chat_id":"c_new","title":"t","summary":null,"created_at":"a","last_active_at":"a","archived":0,
         "last_message":null,"profile":"coding","continued_from":{"chat_id":"c_src","profile":null},"continued_to":null}
        """.utf8)) }
        let c = try await client.handoff(chatId: "c_src", profile: "coding", clientHandoffId: "h_1")
        XCTAssertEqual(c.chatId, "c_new")
        XCTAssertEqual(c.continuedFrom?.chatId, "c_src")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/conversations/c_src/handoff")
        let body = try JSONSerialization.jsonObject(with: StubURLProtocol.lastBody ?? Data()) as? [String: String]
        XCTAssertEqual(body, ["profile": "coding", "client_handoff_id": "h_1"])
    }

    func testHandoffConflictsCarryTheirReason() async {
        for reason in ["answering", "profile not available"] {
            StubURLProtocol.handler = { _ in (409, Data(#"{"error":"\#(reason)"}"#.utf8)) }
            do { _ = try await client.handoff(chatId: "c_src", profile: "coding", clientHandoffId: "h"); XCTFail() }
            catch { XCTAssertEqual(error as? APIError, .handoffConflict(reason)) }
        }
    }
}

import XCTest
@testable import Hermes

final class ConversationProfileFilterTests: XCTestCase {
    typealias F = ConversationProfileFilter

    private func conv(_ id: String, _ profile: String?, pinned: Bool = false, title: String? = nil) -> Conversation {
        Conversation(chatId: id, title: title ?? id, summary: nil, createdAt: "2026-11-14T08:00:00.000000+09:00",
                     lastActiveAt: "2026-11-14T08:00:00.000000+09:00", archived: 0, lastMessage: nil, pinned: pinned,
                     profile: profile)
    }

    private static func makeProfile(_ name: String, _ display: String = "", isDefault: Bool = false) -> ProfileSummary {
        ProfileSummary(name: name, displayName: display, description: "", isDefault: isDefault, model: nil, provider: nil,
                       standalone: false, parked: false, served: true, skillCount: 0, cronCount: 0, alias: nil)
    }

    private let profiles = [makeProfile("default", isDefault: true), makeProfile("trade", "업무"), makeProfile("media", "미디어"), makeProfile("lab")]

    func testHiddenWhenAllDefault() {
        XCTAssertTrue(F.chips([conv("a", nil), conv("b", "default"), conv("c", "")], profiles: profiles).isEmpty)
        XCTAssertTrue(F.chips([], profiles: profiles).isEmpty)
    }

    func testChipOrderAndCounts() {
        let list = [conv("1", "media"), conv("2", nil), conv("3", "trade"), conv("4", "media"), conv("5", "default")]
        let chips = F.chips(list, profiles: profiles)
        XCTAssertEqual(chips.map(\.title), ["전체", "기본", "업무", "미디어"])  // 프로필은 서버 목록 순서, lab은 대화 없어 빠짐
        XCTAssertEqual(chips.map(\.count), [5, 2, 1, 2])
        XCTAssertEqual(chips.map(\.selection), [F.Selection.all, .defaultProfile, .profile("trade"), .profile("media")])
        XCTAssertEqual(chips.map(\.avatarName), [nil, nil, "trade", "media"])
    }

    func testDefaultChipUsesDefaultDisplayNameOrFallback() {
        let list = [conv("1", nil), conv("2", "trade")]
        XCTAssertEqual(F.chips(list, profiles: profiles)[1].title, "기본")
        let named = [Self.makeProfile("default", "허미", isDefault: true), Self.makeProfile("trade", "업무")]
        XCTAssertEqual(F.chips(list, profiles: named)[1].title, "허미")
        // 프로필 목록을 아직 못 받았어도 기본 칩은 `기본`.
        XCTAssertEqual(F.chips(list, profiles: [])[1].title, "기본")
    }

    func testNoDefaultChipWhenNoDefaultConversations() {
        let chips = F.chips([conv("1", "trade"), conv("2", "media")], profiles: profiles)
        XCTAssertEqual(chips.map(\.title), ["전체", "업무", "미디어"])
    }

    func testUnknownProfileShownAsRawNameAfterKnownOnes() {
        // 지워졌거나 목록에 없는 프로필은 합치지 않고 영문 이름 그대로 알려진 프로필 뒤에 처음 나온 순서로.
        let list = [conv("1", "ghost"), conv("2", "trade"), conv("3", "old"), conv("4", "ghost")]
        let chips = F.chips(list, profiles: profiles)
        XCTAssertEqual(chips.map(\.title), ["전체", "업무", "ghost", "old"])
        XCTAssertEqual(chips.map(\.count), [4, 1, 2, 1])
    }

    func testProfileWithoutDisplayNameUsesName() {
        XCTAssertEqual(F.chips([conv("1", "lab")], profiles: profiles)[1].title, "lab")
    }

    func testApplyFilters() {
        let list = [conv("1", "media"), conv("2", nil), conv("3", "trade"), conv("4", "default")]
        XCTAssertEqual(F.apply(list, .all).map(\.chatId), ["1", "2", "3", "4"])
        XCTAssertEqual(F.apply(list, .defaultProfile).map(\.chatId), ["2", "4"])
        XCTAssertEqual(F.apply(list, .profile("media")).map(\.chatId), ["1"])
        XCTAssertTrue(F.apply(list, .profile("none")).isEmpty)
    }

    func testRememberedSelectionRoundTripAndFallback() {
        for s: F.Selection in [.all, .defaultProfile, .profile("trade"), .profile("all")] {
            XCTAssertEqual(F.Selection(raw: s.raw), s)
        }
        XCTAssertEqual(F.Selection(raw: "garbage"), .all)
        XCTAssertEqual(F.Selection(raw: "p:"), .all)
        let chips = F.chips([conv("1", nil), conv("2", "trade")], profiles: profiles)
        XCTAssertEqual(F.resolve("p:trade", chips: chips), .profile("trade"))
        XCTAssertEqual(F.resolve("default", chips: chips), .defaultProfile)
        // 그 프로필 대화가 사라졌다 → 전체.
        XCTAssertEqual(F.resolve("p:media", chips: chips), .all)
        // 줄이 숨겨지면(모두 기본) 어떤 기억값도 전체.
        XCTAssertEqual(F.resolve("p:trade", chips: F.chips([conv("1", nil)], profiles: profiles)), .all)
        XCTAssertEqual(F.resolve("p:trade", chips: []), .all)
    }

    func testCountsIgnorePinnedAndPinnedSectionFollowsFilter() {
        let list = [conv("1", "trade", pinned: true), conv("2", "trade"), conv("3", nil, pinned: true)]
        XCTAssertEqual(F.chips(list, profiles: profiles).map(\.count), [3, 1, 2])
        let s = ConversationListPresentation.sections(F.apply(list, .profile("trade")))
        XCTAssertEqual(s.pinned.map(\.chatId), ["1"])
        XCTAssertEqual(s.recent.map(\.chatId), ["2"])
        let d = ConversationListPresentation.sections(F.apply(list, .defaultProfile))
        XCTAssertEqual(d.pinned.map(\.chatId), ["3"])
        XCTAssertTrue(d.recent.isEmpty)
    }

    func testSearchResultsFilteredByProfileAndCountsComeFromFullList() {
        let list = [conv("1", "trade", title: "배포 로그"), conv("2", nil, title: "배포 정리"), conv("3", "media", title: "자막")]
        let found = SearchResults(
            conversations: [list[0], list[1]],
            messages: [MessageHit(id: "m1", chatId: "1", title: "t", snippet: "s", createdAt: "x", archived: false, profile: "trade"),
                       MessageHit(id: "m2", chatId: "2", title: "t", snippet: "s", createdAt: "x", archived: false),
                       MessageHit(id: "m3", chatId: "3", title: "t", snippet: "s", createdAt: "x", archived: false, profile: "media")])
        let known: (MessageHit) -> String? = { hit in hit.profile ?? list.first { $0.chatId == hit.chatId }?.profile }
        let trade = F.apply(found, .profile("trade"), profileOf: known)
        XCTAssertEqual(trade.conversations.map(\.chatId), ["1"])
        XCTAssertEqual(trade.messages.map(\.id), ["m1"])
        let def = F.apply(found, .defaultProfile, profileOf: known)
        XCTAssertEqual(def.conversations.map(\.chatId), ["2"])
        XCTAssertEqual(def.messages.map(\.id), ["m2"])
        XCTAssertEqual(F.apply(found, .all, profileOf: known), found)
        // 칩 개수는 검색 전 목록 기준.
        XCTAssertEqual(F.chips(list, profiles: profiles).map(\.count), [3, 1, 1, 1])
    }

    func testSelectAllLimitedToVisibleRows() {
        let list = [conv("1", "trade"), conv("2", nil), conv("3", "trade")]
        var sel = ConversationSelection()
        sel.selectAll(F.apply(list, .profile("trade")))
        XCTAssertEqual(sel.ids, ["1", "3"])
    }

    func testSettingsPersistFilters() {
        let suite = UserDefaults(suiteName: "profile-filter-\(UUID().uuidString)")!
        let a = AppSettings(defaults: suite, keychain: InMemoryKeychainForFilterTests())
        XCTAssertEqual(a.chatProfileFilter, "all")
        XCTAssertEqual(a.archiveProfileFilter, "all")
        a.chatProfileFilter = "p:trade"
        a.archiveProfileFilter = "default"
        let b = AppSettings(defaults: suite, keychain: InMemoryKeychainForFilterTests())
        XCTAssertEqual(b.chatProfileFilter, "p:trade")
        XCTAssertEqual(b.archiveProfileFilter, "default")
    }

    /// Duo 가로 옆 목록 폭·접힘도 앱을 다시 열면 그대로다(처음에는 260pt, 펼침).
    func testSettingsPersistDockedList() {
        let suite = UserDefaults(suiteName: "docked-list-\(UUID().uuidString)")!
        let a = AppSettings(defaults: suite, keychain: InMemoryKeychainForFilterTests())
        XCTAssertEqual(a.dockedListWidth, 260)
        XCTAssertFalse(a.dockedListCollapsed)
        a.dockedListWidth = 330
        a.dockedListCollapsed = true
        let b = AppSettings(defaults: suite, keychain: InMemoryKeychainForFilterTests())
        XCTAssertEqual(b.dockedListWidth, 330)
        XCTAssertTrue(b.dockedListCollapsed)
    }
}

/// 사용자가 다른 프로필에 대화를 시작하면 채팅 목록 칩을 `전체`로 되돌린다(남이 만든 대화는 그대로).
@MainActor
final class ChatFilterResetTests: XCTestCase {
    typealias F = ConversationProfileFilter

    func testRuleResetsOnlyWhenNewConversationIsHidden() {
        XCTAssertEqual(F.selectionAfterUserStarted("p:media", profile: "trade"), "all", "다른 프로필: 전체로")
        XCTAssertEqual(F.selectionAfterUserStarted("p:media", profile: nil), "all", "기본 대화도 그 칩에 안 보인다")
        XCTAssertEqual(F.selectionAfterUserStarted("p:media", profile: "media"), "p:media", "같은 프로필: 그대로")
        XCTAssertEqual(F.selectionAfterUserStarted("default", profile: nil), "default")
        XCTAssertEqual(F.selectionAfterUserStarted("default", profile: "default"), "default")
        XCTAssertEqual(F.selectionAfterUserStarted("default", profile: ""), "default", "빈 이름은 기본 묶음")
        XCTAssertEqual(F.selectionAfterUserStarted("default", profile: "trade"), "all")
        XCTAssertEqual(F.selectionAfterUserStarted("all", profile: "trade"), "all")
        XCTAssertEqual(F.selectionAfterUserStarted("p:", profile: "trade"), "p:", "못 읽는 값은 이미 `전체`로 읽힌다(그대로)")
    }

    private func make(_ filter: String) -> (FakeAPI, ChatStore, AppSettings) {
        let api = FakeAPI()
        let store = ChatStore(api: api)
        let settings = AppSettings(defaults: UserDefaults(suiteName: "filter-reset-\(UUID().uuidString)")!,
                                   keychain: InMemoryKeychainForFilterTests())
        settings.chatProfileFilter = filter
        F.followUserStarts(store: store, settings: settings)
        return (api, store, settings)
    }

    func testNewChatInOtherProfileResetsToAll() async {
        let (_, store, settings) = make("p:media")
        let outcome = await store.send(text: "아침 배포 확인", in: nil, profile: "trade")
        guard case .sent(let chatId, _, _, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(settings.chatProfileFilter, "all")
        let shown = F.apply(store.conversations, F.resolve(settings.chatProfileFilter,
                                                         chips: F.chips(store.conversations, profiles: [])))
        XCTAssertTrue(shown.contains { $0.chatId == chatId }, "돌아오면 새 대화가 보인다")
    }

    func testNewChatInSelectedProfileKeepsChip() async {
        let (_, store, settings) = make("p:media")
        await store.send(text: "자막", in: nil, profile: "media")
        XCTAssertEqual(settings.chatProfileFilter, "p:media")
    }

    /// 자동 연결로 다른 프로필의 기존 대화에 들어가도 사용자가 방금 시작한 대화다.
    func testAutoRouteIntoOtherProfileResetsToAll() async {
        let (api, store, settings) = make("p:media")
        var trade = conv("c_trade"); trade.profile = "trade"
        api.conversationsList = [trade]
        await store.refresh()
        let msg = ChatMessage(id: "m_r", chatId: "c_trade", role: .user, content: "배포 로그", status: .final,
                              createdAt: "2026-11-14T09:00:00.000000+09:00", updatedAt: "2026-11-14T09:00:00.000000+09:00",
                              clientMsgId: "x")
        api.routeNext = PostMessageResponse(chatId: "c_trade", message: msg, routed: "existing",
                                            candidate: RouteCandidate(chatId: "c_trade", title: "t", confidence: 0.9))
        await store.send(text: "배포 로그", in: nil)
        XCTAssertEqual(settings.chatProfileFilter, "all", "응답에 프로필이 없으면 목록의 프로필로 판단")
    }

    func testFollowupUsesListedProfile() async {
        let (api, store, settings) = make("default")
        var follow = conv("c_follow"); follow.profile = "lab"
        api.conversationsList = [follow]
        await store.refresh()
        store.noteUserStarted("c_follow")
        XCTAssertEqual(settings.chatProfileFilter, "all")
    }

    /// 기존 대화에 보내기, 남이 만든 대화(크론 보고가 WS로 온 새 대화)는 칩을 바꾸지 않는다.
    func testExistingChatAndBackgroundConversationsKeepChip() async {
        let (api, store, settings) = make("p:media")
        var trade = conv("c_trade"); trade.profile = "trade"
        api.conversationsList = [trade]
        await store.refresh()
        await store.send(text: "이어서", in: "c_trade")
        XCTAssertEqual(settings.chatProfileFilter, "p:media")
        var cron = conv("c_cron"); cron.profile = "trade"
        api.conversationsList.insert(cron, at: 0)
        store.apply(.messageCreated(ChatMessage(id: "m_cron", chatId: "c_cron", role: .assistant, content: "보고",
                                                status: .final, createdAt: "2026-11-14T10:00:00.000000+09:00",
                                                updatedAt: "2026-11-14T10:00:00.000000+09:00", clientMsgId: nil)))
        await store.refresh()
        XCTAssertTrue(store.conversations.contains { $0.chatId == "c_cron" })
        XCTAssertEqual(settings.chatProfileFilter, "p:media", "남이 만든 대화는 그대로")
    }

    /// 실패하거나 질문(ask)만 받은 보내기는 대화를 만들지 않아 칩을 바꾸지 않는다. 질문에 답해 보내면 바꾼다.
    func testFailedOrAskedSendKeepsChipUntilAnswered() async {
        let (api, store, settings) = make("p:media")
        api.sendError = .unreachable
        await store.send(text: "x", in: nil, profile: "trade")
        XCTAssertEqual(settings.chatProfileFilter, "p:media")
        api.sendError = nil
        api.profileRouteNext = PostMessageResponse(chatId: nil, message: nil, routed: "new", profile: nil,
                                                   profileRoute: "asked", profileCandidates: ["trade", "default"])
        let asked = await store.send(text: "배포 실패", in: nil)
        guard case .askProfile(_, let localId) = asked else { return XCTFail("\(asked)") }
        XCTAssertEqual(settings.chatProfileFilter, "p:media")
        await store.confirmProfile(localId, profile: "trade")
        XCTAssertEqual(settings.chatProfileFilter, "all")
    }
}

private final class InMemoryKeychainForFilterTests: TokenStoring {
    private var store: [String: String] = [:]
    func get(_ account: String) -> String? { store[account] }
    func set(_ value: String, for account: String) throws { store[account] = value }
}

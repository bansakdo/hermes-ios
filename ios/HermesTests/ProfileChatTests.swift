import XCTest
@testable import Hermes

/// 프로필 목록 항목(M13 필드 포함). appChat이 nil이면 옛 서버의 항목이다.
private func profile(_ name: String, display: String = "", desc: String = "", isDefault: Bool = false,
                     served: Bool = true, parked: Bool = false, standalone: Bool = false,
                     appChat: ProfileAppChat? = ProfileAppChat(enabled: true, autoRoute: false),
                     icon: ProfileIcon? = nil) -> ProfileSummary {
    ProfileSummary(name: name, displayName: display, description: desc, isDefault: isDefault, model: nil, provider: nil,
                   standalone: standalone, parked: parked, served: served, skillCount: 0, cronCount: 0, alias: nil,
                   appChat: appChat, icon: icon)
}

private let defaultProfile = profile("default", desc: "공용 비서", isDefault: true)
private let ops = profile("work-dev", display: "업무 개발", desc: "업무 자동화 봇 개발")
private let coin = profile("research-dev", display: "리서치 개발", desc: "리서치 봇 개발")

private func userMessage(_ id: String, chat: String, clientMsgId: String) -> ChatMessage {
    ChatMessage(id: id, chatId: chat, role: .user, content: "봇 배포 안 돌려", status: .final,
                createdAt: "2026-11-19T10:42:00.000000+09:00", updatedAt: "2026-11-19T10:42:00.000000+09:00",
                clientMsgId: clientMsgId)
}

@MainActor
final class ProfileChatStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        api.profilesList = [defaultProfile, ops, coin]
        store = ChatStore(api: api)
    }

    // MARK: - 새 대화 프로필

    func testExplicitProfileIsSentAndPinsNewChat() async {
        let outcome = await store.send(text: "배포 확인", in: nil, profile: "work-dev")
        XCTAssertEqual(api.sendProfiles, ["work-dev"])
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil, profileAuto: nil))
        XCTAssertEqual(store.conversation("c_new")?.profile, "work-dev")
    }

    func testAutoSelectionSendsNoProfile() async {
        _ = await store.send(text: "안녕", in: nil)
        XCTAssertEqual(api.sendProfiles, [nil])
    }

    func testExistingChatNeverSendsProfile() async {
        _ = await store.send(text: "이어서", in: "c_1", profile: "work-dev")
        XCTAssertEqual(api.sendProfiles, [nil])
    }

    func testAutoRoutedProfileIsReportedForThePill() async throws {
        api.profileRouteNext = PostMessageResponse(chatId: "c_ops", message: userMessage("m_9", chat: "c_ops", clientMsgId: "k"),
                                                   routed: "new", profile: "work-dev", profileRoute: "auto",
                                                   profileCandidates: [])
        let outcome = await store.send(text: "봇 배포 안 돌려", in: nil)
        XCTAssertEqual(outcome, .sent(chatId: "c_ops", messageId: "m_9", autoRouted: nil, profileAuto: "work-dev"))
        XCTAssertNil(store.messages[ChatStore.draftChatId])
    }

    func testChosenRouteIsNotReportedAsAuto() async {
        api.profileRouteNext = PostMessageResponse(chatId: "c_ops", message: userMessage("m_9", chat: "c_ops", clientMsgId: "k"),
                                                   routed: "new", profile: "work-dev", profileRoute: "chosen")
        let outcome = await store.send(text: "봇", in: nil)
        XCTAssertEqual(outcome, .sent(chatId: "c_ops", messageId: "m_9", autoRouted: nil, profileAuto: nil))
    }

    private func askProfile() async throws -> String {
        api.profileRouteNext = PostMessageResponse(chatId: nil, message: nil, routed: "new", profile: nil, profileRoute: "asked",
                                                   profileCandidates: ["work-dev", "research-dev", "default"])
        _ = await store.send(text: "배포가 자꾸 실패하는 원인 봐줘", in: nil)
        return try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
    }

    func testAskedKeepsDraftLockedAndRecordsCandidates() async throws {
        api.profileRouteNext = PostMessageResponse(chatId: nil, message: nil, routed: "new", profile: nil, profileRoute: "asked",
                                                   profileCandidates: ["work-dev", "research-dev", "default"])
        let outcome = await store.send(text: "배포가 자꾸 실패하는 원인 봐줘", in: nil)
        let draft = try XCTUnwrap(store.messages[ChatStore.draftChatId])
        XCTAssertEqual(draft.count, 1)
        XCTAssertTrue(draft[0].isLocal)
        XCTAssertEqual(draft[0].status, .final)
        XCTAssertEqual(outcome, .askProfile(["work-dev", "research-dev", "default"], localId: draft[0].id))
        XCTAssertEqual(store.pendingProfileAsks, [draft[0].id: ["work-dev", "research-dev", "default"]])
        XCTAssertTrue(store.pendingAsks.isEmpty)
    }

    func testAskedWithUnknownCandidateReloadsProfiles() async throws {
        XCTAssertEqual(api.profilesCalls, 0)
        _ = try await askProfile()
        XCTAssertEqual(api.profilesCalls, 1, "목록에 없는 후보의 이름·아이콘을 보이려고 새로 받는다")
        XCTAssertEqual(store.profile(named: "research-dev")?.displayName, "리서치 개발")
    }

    func testConfirmProfileResendsSameClientMsgIdWithChoice() async throws {
        let localId = try await askProfile()
        let outcome = await store.confirmProfile(localId, profile: "research-dev")
        XCTAssertEqual(api.sendCalls.last?.clientMsgId, localId)
        XCTAssertNil(api.sendCalls.last?.chatId)
        XCTAssertEqual(api.sendProfiles.last, "research-dev")
        XCTAssertTrue(store.pendingProfileAsks.isEmpty)
        XCTAssertNil(store.messages[ChatStore.draftChatId])
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil, profileAuto: nil))
        XCTAssertEqual(store.conversation("c_new")?.profile, "research-dev")
    }

    func testConfirmDefaultSendsDefault() async throws {
        let localId = try await askProfile()
        _ = await store.confirmProfile(localId, profile: "default")
        XCTAssertEqual(api.sendProfiles.last, "default")
        XCTAssertNil(store.conversation("c_new")?.profile)
    }

    func testFailedConfirmLeavesRetryableMessageThatKeepsTheChoice() async throws {
        let localId = try await askProfile()
        api.sendError = .unreachable
        let outcome = await store.confirmProfile(localId, profile: "research-dev")
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(store.pendingProfileAsks.isEmpty)
        XCTAssertEqual(store.messages[ChatStore.draftChatId]?.first?.status, .failed)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles.last, "research-dev", "다시 보내도 고른 프로필로 간다")
    }

    func testRetryOfFailedNewChatKeepsChosenProfile() async throws {
        api.sendError = .unreachable
        _ = await store.send(text: "배포", in: nil, profile: "work-dev")
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "work-dev"])
        XCTAssertEqual(api.sendCalls.map(\.clientMsgId), [localId, localId])
    }

    func testRejectedChosenProfileIsReportedAndNeverBecomesAuto() async throws {
        await store.loadProfiles()
        api.sendError = .badRequest("profile not available")
        api.profilesList = [defaultProfile, profile("work-dev", appChat: ProfileAppChat(enabled: false, autoRoute: false)), coin]
        let outcome = await store.send(text: "배포", in: nil, profile: "work-dev")
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.lastMutationError, ProfileChat.chosenRejected)
        XCTAssertEqual(api.profilesCalls, 2, "고를 수 있는 목록을 다시 받는다")
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        _ = await store.retry(localId)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "work-dev", "work-dev"], "다시 보내도 고른 프로필")
        XCTAssertEqual(api.sendCalls.map(\.clientMsgId), [localId, localId, localId])
        XCTAssertNil(store.messages[ChatStore.draftChatId]?.first, "초안이 새 대화 화면에 남지 않는다")
    }

    private func failedDraft(_ error: APIError, text: String = "배포") async throws -> String {
        api.sendError = error
        _ = await store.send(text: text, in: nil, profile: "work-dev")
        api.sendError = nil
        return try XCTUnwrap(store.messages[ChatStore.draftChatId]?.last?.id)
    }

    func testRetryAfterARejectionFollowsWhatTheUserChoosesNext() async throws {
        for next in ["research-dev", "default", nil] {
            let localId = try await failedDraft(.badRequest("profile not available"))
            store.rechooseProfile(NewChatChoice(profile: next))
            _ = await store.retry(localId)
            XCTAssertEqual(api.sendProfiles.suffix(2), ["work-dev", next])
        }
    }

    /// 새로 연 화면의 칩은 `자동`이다: 거기서 모델만 바꿔도 남은 메시지의 프로필은 그대로다.
    func testChangingOnlyTheModelNeverChangesTheProfileOfARejectedMessage() async throws {
        let localId = try await failedDraft(.badRequest("profile not available"))
        store.rechooseModel(NewChatChoice(settings: ChatSettings(model: nil, reasoning: "high")))
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "work-dev"])
    }

    func testChoosingAProfileLeavesMessagesThatFailedForOtherReasons() async throws {
        let offline = try await failedDraft(.unreachable)
        let rejected = try await failedDraft(.badRequest("profile not available"), text: "둘째")
        store.rechooseProfile(NewChatChoice(profile: "research-dev"))
        _ = await store.retry(offline)
        _ = await store.retry(rejected)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "work-dev", "work-dev", "research-dev"])
    }

    func testARechosenMessageStopsFollowingTheChipOnceItIsSentAgain() async throws {
        let localId = try await failedDraft(.badRequest("profile not available"))
        store.rechooseProfile(NewChatChoice(profile: "research-dev"))
        api.sendError = .unreachable
        _ = await store.retry(localId)
        store.rechooseProfile(NewChatChoice(profile: "default"))
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "research-dev", "research-dev"])
    }

    func testOtherFailuresKeepTheChosenProfile() async throws {
        api.sendError = .badRequest("text is required")
        _ = await store.send(text: "배포", in: nil, profile: "work-dev")
        XCTAssertEqual(api.profilesCalls, 0)
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendProfiles, ["work-dev", "work-dev"])
    }

    func testUndoOfProfileAutoRouteMovesToNewChat() async {
        let chatId = await store.undoRoute("m_9")
        XCTAssertEqual(chatId, "c_undo")
        XCTAssertEqual(api.undoCalls.map(\.clientMsgId), ["undo-m_9"])
    }

    // MARK: - 프로필 목록과 사용 가능 여부

    func testLoadProfilesKeepsListOnFailure() async {
        await store.loadProfiles()
        XCTAssertEqual(store.profiles.map(\.name), ["default", "work-dev", "research-dev"])
        XCTAssertTrue(store.profilesLoaded)
        api.profilesError = .unreachable
        await store.loadProfiles()
        XCTAssertEqual(store.profiles.count, 3)
    }

    func testOldServerShowsNoProfileUI() async {
        api.profilesList = [profile("default", isDefault: true, appChat: nil), profile("ops", appChat: nil)]
        await store.loadProfiles()
        XCTAssertFalse(store.profileChatSupported)
        api.profilesList = []
        api.profilesError = .notFound  // M12 이전 서버
        let fresh = ChatStore(api: api)
        await fresh.loadProfiles()
        XCTAssertFalse(fresh.profileChatSupported)
    }

    func testProfileAvailabilityFollowsServedState() async {
        var parkedChat = conv("c_parked"); parkedChat.profile = "parked-one"
        var goneChat = conv("c_gone"); goneChat.profile = "deleted-one"
        var opsChat = conv("c_ops"); opsChat.profile = "work-dev"
        api.conversationsList = [conv("c_1"), parkedChat, goneChat, opsChat]
        api.profilesList = [defaultProfile, ops, profile("parked-one", served: false, parked: true)]
        await store.refresh()
        // 목록을 받기 전에는 막지 않는다.
        XCTAssertEqual(store.profileAvailability("c_gone"), .available)
        await store.loadProfiles()
        XCTAssertEqual(store.profileAvailability("c_1"), .available)
        XCTAssertEqual(store.profileAvailability("c_ops"), .available)
        XCTAssertEqual(store.profileAvailability("c_parked"), .off)
        XCTAssertEqual(store.profileAvailability("c_gone"), .missing)
    }

    func testProfileUnavailableFailureReloadsProfiles() async throws {
        var failed = userMessage("m_1", chat: "c_1", clientMsgId: "k1")
        failed.dispatchState = "failed"
        failed.dispatchError = "profile_unavailable"
        store.apply(.messageUpdated(failed))
        for _ in 0..<50 where api.profilesCalls == 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(api.profilesCalls, 1)
    }
}

final class ProfileChatPresentationTests: XCTestCase {
    func testTitleLineShowsDefaultProfileToo() {
        XCTAssertEqual(ProfileChat.titleLineProfile(nil, supported: true, kind: nil), "default")
        XCTAssertEqual(ProfileChat.titleLineProfile("default", supported: true, kind: nil), "default")
        XCTAssertEqual(ProfileChat.titleLineProfile("research-dev", supported: true, kind: nil), "research-dev")
        XCTAssertNil(ProfileChat.titleLineProfile(nil, supported: false, kind: nil))
        XCTAssertNil(ProfileChat.titleLineProfile("research-dev", supported: true, kind: "group"))
    }

    func testSelectableListsDefaultFirstThenAllowedServedProfiles() {
        let list = [
            ops,
            profile("off-chat", appChat: ProfileAppChat(enabled: false, autoRoute: false)),
            profile("parked", served: false, parked: true),
            profile("standalone", served: false, standalone: true),
            profile("old", appChat: nil),
            defaultProfile,
            coin,
        ]
        XCTAssertEqual(ProfileChat.selectable(list).map(\.name), ["default", "work-dev", "research-dev"])
        XCTAssertEqual(ProfileChat.requestName(defaultProfile), "default")
        XCTAssertEqual(ProfileChat.requestName(ops), "work-dev")
    }

    @MainActor
    func testSearchMessageHitUsesItsOwnProfileThenKnownChats() {
        var known = conv("c_known"); known.profile = "research-dev"
        var titled = conv("c_titled"); titled.profile = "work-dev"
        let results = SearchResults(conversations: [titled], messages: [])
        func hit(_ chat: String, _ profile: String?) -> MessageHit {
            MessageHit(id: "m", chatId: chat, title: nil, snippet: "", createdAt: "", archived: false, profile: profile)
        }
        let lookup: (String) -> Conversation? = { $0 == "c_known" ? known : nil }
        // 앱이 모르는 대화도 서버가 보낸 프로필로 아이콘을 보인다.
        XCTAssertEqual(SearchResultsView.profile(of: hit("c_unloaded", "work-dev"), results: results, known: lookup),
                       "work-dev")
        // 프로필이 없는 결과(이전 서버·default 대화)는 아는 대화의 프로필로.
        XCTAssertEqual(SearchResultsView.profile(of: hit("c_known", nil), results: results, known: lookup), "research-dev")
        XCTAssertEqual(SearchResultsView.profile(of: hit("c_titled", nil), results: results, known: lookup), "work-dev")
        XCTAssertNil(SearchResultsView.profile(of: hit("c_unloaded", nil), results: results, known: lookup))
    }

    func testChipAndPillCopy() {
        let list = [defaultProfile, ops]
        XCTAssertEqual(ProfileChat.chipText(selection: nil, profiles: list), "자동")
        XCTAssertEqual(ProfileChat.chipText(selection: "default", profiles: list), "기본")
        XCTAssertEqual(ProfileChat.chipText(selection: "work-dev", profiles: list), "업무 개발")
        XCTAssertEqual(ProfileChat.autoRouteText("work-dev", profiles: list), "업무 개발 프로필로 연결")
        // 지워진 프로필은 영문 이름 그대로.
        XCTAssertEqual(ProfileChat.displayName("gone", profiles: list), "gone")
    }

    func testSheetCopyIsVerbatim() {
        XCTAssertEqual(ProfileChat.sheetTitle, "프로필")
        XCTAssertEqual(ProfileChat.autoTitle, "자동")
        XCTAssertEqual(ProfileChat.autoSubtitle, "첫 메시지 주제로 프로필을 고름")
        XCTAssertEqual(ProfileChat.sheetNote, "대화를 시작하면 바꿀 수 없음. 앱 대화가 허용된 프로필만 보임.")
        XCTAssertEqual(ProfileChat.undoTitle, "되돌리기")
        XCTAssertEqual(ProfileChat.askTitle, "어느 프로필로 보낼지 선택")
        XCTAssertEqual(ProfileChat.askDescription, "주제가 둘 이상에 걸쳐 있음")
    }

    /// 통화 버튼: 프로필을 쓸 수 있다고 확인된 때만. 모르면(대화·목록 아직 없음) 숨긴다. 새 대화는 고를 수 있는 선택일 때만.
    func testCallNeedsAKnownUsableProfile() {
        let list = [defaultProfile, ops, profile("parked", served: false, parked: true),
                    profile("noapp", appChat: ProfileAppChat(enabled: false, autoRoute: false))]
        XCTAssertTrue(ProfileChat.canCall(conversationKnown: true, profile: nil, profiles: [], loaded: false), "기본 프로필 대화는 바로")
        XCTAssertTrue(ProfileChat.canCall(conversationKnown: true, profile: "default", profiles: [], loaded: false))
        XCTAssertFalse(ProfileChat.canCall(conversationKnown: false, profile: nil, profiles: list, loaded: true), "대화를 모르면 숨김")
        XCTAssertFalse(ProfileChat.canCall(conversationKnown: true, profile: "parked", profiles: [], loaded: false),
                       "프로필 목록 전: 쓸 수 없는 프로필일 수 있어 숨김(보였다 사라지지 않게)")
        XCTAssertFalse(ProfileChat.canCall(conversationKnown: true, profile: "work-dev", profiles: [], loaded: false))
        XCTAssertTrue(ProfileChat.canCall(conversationKnown: true, profile: "work-dev", profiles: list, loaded: true))
        XCTAssertFalse(ProfileChat.canCall(conversationKnown: true, profile: "parked", profiles: list, loaded: true), "꺼짐")
        XCTAssertFalse(ProfileChat.canCall(conversationKnown: true, profile: "gone", profiles: list, loaded: true), "없음")
        // 새 대화
        XCTAssertTrue(ProfileChat.canCall(newChatSelection: nil, profiles: []), "`자동`은 늘")
        XCTAssertTrue(ProfileChat.canCall(newChatSelection: "default", profiles: list))
        XCTAssertTrue(ProfileChat.canCall(newChatSelection: "work-dev", profiles: list))
        XCTAssertFalse(ProfileChat.canCall(newChatSelection: "parked", profiles: list), "꺼진 프로필")
        XCTAssertFalse(ProfileChat.canCall(newChatSelection: "noapp", profiles: list), "앱 대화가 허용되지 않은 프로필")
        XCTAssertFalse(ProfileChat.canCall(newChatSelection: "work-dev", profiles: []), "목록을 모르면 숨김")
    }

    func testAvailabilityAndUnavailableCopy() {
        let list = [defaultProfile, ops, profile("parked", served: false, parked: true),
                    profile("unserved", served: false), profile("standalone", served: true, standalone: true)]
        XCTAssertEqual(ProfileChat.availability(of: nil, in: list, loaded: true), .available)
        XCTAssertEqual(ProfileChat.availability(of: "default", in: [], loaded: true), .available)
        XCTAssertEqual(ProfileChat.availability(of: "work-dev", in: list, loaded: true), .available)
        XCTAssertEqual(ProfileChat.availability(of: "parked", in: list, loaded: true), .off)
        XCTAssertEqual(ProfileChat.availability(of: "unserved", in: list, loaded: true), .off)
        XCTAssertEqual(ProfileChat.availability(of: "standalone", in: list, loaded: true), .off)
        XCTAssertEqual(ProfileChat.availability(of: "gone", in: list, loaded: true), .missing)
        XCTAssertEqual(ProfileChat.availability(of: "gone", in: list, loaded: false), .available)
        XCTAssertEqual(ProfileChat.unavailableText(.off), "프로필 사용 불가 · 꺼짐")
        XCTAssertEqual(ProfileChat.unavailableText(.missing), "프로필 사용 불가 · 없음")
        XCTAssertNil(ProfileChat.unavailableText(.available))
    }

    // MARK: - 아이콘

    func testAvatarPriorityPhotoThenEmojiThenInitials() {
        let photo = profile("p", display: "사진", icon: ProfileIcon(emoji: "📈", color: "#0E7C86", avatarEtag: "e1"))
        XCTAssertEqual(ProfileAvatarContent.make(name: "p", summary: photo),
                       .photo(name: "p", etag: "e1", fallback: .emoji("📈", background: "#0E7C86")))
        let emoji = profile("e", icon: ProfileIcon(emoji: "🎬", color: nil))
        XCTAssertEqual(ProfileAvatarContent.make(name: "e", summary: emoji), .emoji("🎬", background: nil))
        let colored = profile("work-dev", display: "업무 개발", icon: ProfileIcon(color: "#7A4FD0"))
        XCTAssertEqual(ProfileAvatarContent.make(name: "work-dev", summary: colored), .initials("업무", background: "#7A4FD0"))
        XCTAssertEqual(ProfileAvatarContent.make(name: "work-dev", summary: ops), .initials("업무", background: nil))
        // 표시 이름이 없으면 영문 이름 앞 2글자(대문자).
        XCTAssertEqual(ProfileAvatarContent.make(name: "ops", summary: profile("ops")), .initials("OP", background: nil))
        // 잘못된 색은 버린다.
        let bad = profile("x", display: "엑스", icon: ProfileIcon(color: "red"))
        XCTAssertEqual(ProfileAvatarContent.make(name: "x", summary: bad), .initials("엑스", background: nil))
    }

    func testDefaultProfileIsGrayBubbleUnlessItHasAnIcon() {
        XCTAssertEqual(ProfileAvatarContent.make(name: nil, summary: defaultProfile), .defaultBubble)
        XCTAssertEqual(ProfileAvatarContent.make(name: nil, summary: nil), .defaultBubble)
        let withEmoji = profile("default", isDefault: true, icon: ProfileIcon(emoji: "🤖"))
        XCTAssertEqual(ProfileAvatarContent.make(name: nil, summary: withEmoji), .emoji("🤖", background: nil))
    }

    func testDeletedProfileShowsInitialsOfItsName() {
        XCTAssertEqual(ProfileAvatarContent.make(name: "writing-notes", summary: nil), .initials("WR", background: nil))
    }

    func testInitialsTextColorPicksHigherContrast() {
        XCTAssertTrue(ProfileAvatarColor.prefersWhiteText("#000000"))
        XCTAssertFalse(ProfileAvatarColor.prefersWhiteText("#FFFFFF"))
        XCTAssertTrue(ProfileAvatarColor.prefersWhiteText("#0E7C86"))
        XCTAssertTrue(ProfileAvatarColor.prefersWhiteText("#7A4FD0"))
        XCTAssertFalse(ProfileAvatarColor.prefersWhiteText("#F5B357"))
        XCTAssertFalse(ProfileAvatarColor.prefersWhiteText("#FFE14D"))
        XCTAssertNil(ProfileAvatarColor.rgb("#12345"))
        XCTAssertNil(ProfileAvatarColor.rgb("0E7C86"))
        XCTAssertNil(ProfileAvatarColor.rgb("#GGGGGG"))
    }

    // MARK: - 디코딩(옛 서버 호환)

    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    func testConversationProfileIsOptional() throws {
        let old = #"{"chat_id":"c","title":null,"summary":null,"created_at":"a","last_active_at":"b","archived":0}"#
        XCTAssertNil(try decoder.decode(Conversation.self, from: Data(old.utf8)).profile)
        let new = #"{"chat_id":"c","title":null,"summary":null,"created_at":"a","last_active_at":"b","archived":0,"profile":"ops"}"#
        XCTAssertEqual(try decoder.decode(Conversation.self, from: Data(new.utf8)).profile, "ops")
    }

    func testProfileSummaryDecodesM13FieldsAndOldShape() throws {
        let base = #""name":"ops","display_name":"운영","description":"","is_default":false,"model":null,"provider":null,"standalone":false,"parked":false,"served":true,"skill_count":0,"cron_count":0,"alias":null"#
        let old = try decoder.decode(ProfileSummary.self, from: Data("{\(base)}".utf8))
        XCTAssertNil(old.appChat)
        XCTAssertNil(old.icon)
        let json = "{\(base),\"app_chat\":{\"enabled\":true,\"auto_route\":true},\"icon\":{\"emoji\":\"📈\",\"color\":\"#0E7C86\",\"avatar_etag\":\"abc\"},\"description_auto\":true}"
        let new = try decoder.decode(ProfileSummary.self, from: Data(json.utf8))
        XCTAssertEqual(new.appChat, ProfileAppChat(enabled: true, autoRoute: true))
        XCTAssertEqual(new.icon, ProfileIcon(emoji: "📈", color: "#0E7C86", avatarEtag: "abc"))
        XCTAssertEqual(new.descriptionAuto, true)
        let empty = try decoder.decode(ProfileSummary.self, from: Data("{\(base),\"icon\":{}}".utf8))
        XCTAssertEqual(empty.icon, ProfileIcon())
    }

    func testPostMessageResponseDecodesAskedAndOldShape() throws {
        let asked = #"{"chat_id":null,"message":null,"routed":"new","profile":null,"profile_route":"asked","profile_candidates":["ops","blog","default"]}"#
        let r = try decoder.decode(PostMessageResponse.self, from: Data(asked.utf8))
        XCTAssertEqual(r.profileRoute, "asked")
        XCTAssertEqual(r.profileCandidates, ["ops", "blog", "default"])
        let old = #"{"chat_id":null,"message":null,"routed":"ask","candidate":{"chat_id":"c_1","title":null,"confidence":0.6}}"#
        let o = try decoder.decode(PostMessageResponse.self, from: Data(old.utf8))
        XCTAssertNil(o.profileRoute)
        XCTAssertNil(o.candidate?.profile)
    }

    func testMessageDecodesDispatchError() throws {
        let json = #"{"id":"m","chat_id":"c","role":"user","content":"x","status":"final","created_at":"a","updated_at":"b","dispatch_state":"failed","dispatch_error":"profile_unavailable"}"#
        XCTAssertEqual(try decoder.decode(ChatMessage.self, from: Data(json.utf8)).dispatchError, "profile_unavailable")
    }
}

@MainActor
final class ProfileAvatarLoaderTests: XCTestCase {
    private var api: FakeAPI!
    private var loader: ProfileAvatarLoader!
    private let png: Data = {
        UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8)).pngData { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }()

    override func setUp() async throws {
        api = FakeAPI()
        loader = ProfileAvatarLoader(api: api)
    }

    func testFetchesOnceAndCachesByNameAndEtag() async {
        api.avatars["ops"] = ("e1", png)
        let first = await loader.image(name: "ops", etag: "e1")
        XCTAssertNotNil(first)
        XCTAssertNotNil(loader.cached(name: "ops", etag: "e1"))
        _ = await loader.image(name: "ops", etag: "e1")
        XCTAssertEqual(api.avatarCalls.count, 1)
        XCTAssertNil(api.avatarCalls.first?.etag, "처음에는 If-None-Match 없이 받는다")
        XCTAssertNil(loader.cached(name: "ops", etag: "e2"))
    }

    func testNewEtagRevalidatesWithPreviousEtag() async {
        api.avatars["ops"] = ("e1", png)
        _ = await loader.image(name: "ops", etag: "e1")
        // 목록이 새 etag를 알려 줬지만 서버 사진은 그대로(304): 받아 둔 사진을 쓴다.
        let same = await loader.image(name: "ops", etag: "e2")
        XCTAssertNotNil(same)
        XCTAssertEqual(api.avatarCalls.last?.etag, "e1")
        XCTAssertNotNil(loader.cached(name: "ops", etag: "e2"))
        // 사진이 정말 바뀌면 200으로 새 사진.
        api.avatars["ops"] = ("e3", png)
        let changed = await loader.image(name: "ops", etag: "e3")
        XCTAssertNotNil(changed)
        XCTAssertEqual(api.avatarCalls.last?.etag, "e2")
        XCTAssertEqual(api.avatarCalls.count, 3)
    }

    func testMissingAvatarIsRememberedForAWhile() async {
        var clock = Date(timeIntervalSince1970: 1_000)
        loader.now = { clock }
        let none = await loader.image(name: "gone", etag: "e1")
        XCTAssertNil(none)
        _ = await loader.image(name: "gone", etag: "e1")
        XCTAssertEqual(api.avatarCalls.count, 1)
        clock = clock.addingTimeInterval(ProfileAvatarLoader.failureTTL + 1)
        _ = await loader.image(name: "gone", etag: "e1")
        XCTAssertEqual(api.avatarCalls.count, 2)
    }
}

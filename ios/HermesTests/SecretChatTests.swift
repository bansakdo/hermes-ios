// 구현 목적: 시크릿 대화의 앱 쪽 규칙을 검증한다. 스토어: 시크릿으로 보내기(라우터·프로필 없이), 목록·검색 제외, 시크릿 프로필 없음,
// 떠날 때 삭제(답 중이면 멈춘 뒤), 실패 재시도, 앱 시작 전체 삭제. 경로: 새 대화 화면 전환은 첫 메시지 전까지, 떠나는 모든 길
// (뒤로·✕·탭 전환·다른 대화 열기·두 칸 다른 행·홈 알약)에서 삭제 알림이 한 번, 폭이 바뀌어도(한 칸 ⇄ 두 칸) 떠난 것으로 보지 않음.
import XCTest
@testable import Hermes

@MainActor
final class SecretChatStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        api.newChatId = "s_1"
        store = ChatStore(api: api)
    }

    private var sentNotices = 0

    private func sendSecret(_ text: String = "이사 준비") async -> SendOutcome {
        store.onMessageSent = { [unowned self] in self.sentNotices += 1 }
        return await store.send(text: text, in: nil, profile: "ops", secret: true)
    }

    func testSecretSendSkipsRouterAndProfileAndStaysOffTheList() async {
        await store.refresh()
        let before = api.conversationsPageCalls
        let outcome = await sendSecret()
        guard case let .sent(id, _, autoRouted, profileAuto) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(id, "s_1")
        XCTAssertNil(autoRouted)
        XCTAssertNil(profileAuto)
        XCTAssertEqual(api.sendSecrets, [true])
        XCTAssertEqual(api.sendCalls.first?.route, false, "시크릿은 기존 대화로 라우팅하지 않는다")
        XCTAssertEqual(api.sendProfiles, [nil], "프로필은 서버가 시크릿 프로필로 고정한다")
        XCTAssertTrue(store.isSecret("s_1"))
        XCTAssertFalse(store.conversations.contains { $0.chatId == "s_1" })
        XCTAssertEqual(api.conversationsPageCalls, before, "목록을 다시 받지 않는다")
        XCTAssertEqual(sentNotices, 0, "알림 권한을 묻는 계기로 쓰지 않는다")
        XCTAssertEqual(store.messages["s_1"]?.count, 1)
        // 시크릿 대화의 실시간 이벤트도 목록을 건드리지 않는다.
        store.apply(.messageCreated(msg("m_a", chat: "s_1", content: "답", at: "2026-11-14T09:01:00.000000+09:00")))
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(api.conversationsPageCalls, before)
        XCTAssertFalse(store.conversations.contains { $0.chatId == "s_1" })
    }

    func testNormalSendDoesNotSendSecret() async {
        _ = await store.send(text: "일반", in: nil)
        XCTAssertEqual(api.sendSecrets, [false])
        XCTAssertFalse(store.isSecret("s_1"))
    }

    func testListAndSearchDropSecretConversations() async {
        var secret = conv("s_9")
        secret.secret = true
        api.conversationsList = [conv("c_1"), secret]
        await store.refresh()
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1"])

        _ = await sendSecret()
        api.searchResults = SearchResults(
            conversations: [conv("c_1"), secret, conv("s_1")],
            messages: [MessageHit(id: "m1", chatId: "s_1", title: nil, snippet: "이사", createdAt: "a", archived: false),
                       MessageHit(id: "m2", chatId: "c_1", title: nil, snippet: "이사", createdAt: "a", archived: false)])
        let results = await store.search("이사")
        XCTAssertEqual(results?.conversations.map(\.chatId), ["c_1"])
        XCTAssertEqual(results?.messages.map(\.chatId), ["c_1"])
    }

    func testDecodesSecretFlag() throws {
        let json = #"{"chat_id":"s_1","created_at":"a","last_active_at":"a","archived":0,"secret":true}"#
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        XCTAssertTrue(try d.decode(Conversation.self, from: Data(json.utf8)).secret)
        let old = #"{"chat_id":"c_1","created_at":"a","last_active_at":"a","archived":0}"#
        XCTAssertFalse(try d.decode(Conversation.self, from: Data(old.utf8)).secret, "옛 서버는 일반 대화")
    }

    func testSecretProfileMissingReturnsTextAndDropsTheBubble() async {
        api.secretProfileMissing = true
        let photo = DraftAttachment(kind: "image", name: "a.jpg", data: Data("x".utf8), mime: "image/jpeg")
        let outcome = await store.send(text: "비밀 질문", attachments: [photo], in: nil, secret: true)
        guard case let .secretUnavailable(text, attachments) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(text, "비밀 질문")
        XCTAssertEqual(attachments.map(\.name), ["a.jpg"])
        XCTAssertEqual(attachments.first?.state, .pending, "다시 보낼 때 새로 올린다")
        XCTAssertNil(store.messages[ChatStore.draftChatId], "낙관적 메시지를 지운다")
        XCTAssertEqual(store.lastMutationError, "시크릿 프로필 없음")
    }

    func testPurgeStopsAnsweringThenDeletesAndForgetsLocally() async {
        _ = await sendSecret()
        store.apply(.typing(chatId: "s_1"))
        XCTAssertTrue(store.isAnswering("s_1"))
        let ok = await store.purgeSecret("s_1")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.callOrder.suffix(2), ["stop:s_1", "delete:s_1"], "답 중이면 멈춘 뒤 지운다")
        XCTAssertNil(store.messages["s_1"])
        XCTAssertEqual(store.secretNotice, .deleted)
        XCTAssertEqual(store.secretNotice?.text, "시크릿 대화 삭제됨")
        // 늦게 온 이벤트가 되살리지 않는다.
        store.apply(.messageCreated(msg("m_late", chat: "s_1", content: "늦은 답", at: "2026-11-14T09:02:00.000000+09:00")))
        XCTAssertNil(store.messages["s_1"])
        // 두 번 불려도 한 번만 지운다.
        _ = await store.purgeSecret("s_1")
        XCTAssertEqual(api.deleteCalls, ["s_1"])
    }

    /// 답 중인지 이 기기가 모를 수 있다(이벤트를 놓침): 늘 먼저 멈춘 뒤 지운다.
    func testPurgeAlwaysStopsFirst() async {
        _ = await sendSecret()
        XCTAssertFalse(store.isAnswering("s_1"))
        _ = await store.purgeSecret("s_1")
        XCTAssertEqual(api.callOrder.suffix(2), ["stop:s_1", "delete:s_1"])
    }

    /// 지운 대화는 다시 열거나 resync해도 메모리에 되살아나지 않는다.
    func testPurgedChatIsNotReloaded() async {
        _ = await sendSecret()
        api.serverMessages.append(msg("m_a", chat: "s_1", content: "답", at: "2026-11-14T09:01:00.000000+09:00"))
        _ = await store.purgeSecret("s_1")
        let calls = api.messageCalls.count
        let opened = await store.open("s_1")
        XCTAssertFalse(opened)
        await store.resync()
        XCTAssertEqual(api.messageCalls.count, calls, "지운 대화의 메시지를 받지 않는다")
        XCTAssertNil(store.messages["s_1"])
    }

    func testFailureNoticeText() {
        XCTAssertEqual(SecretNotice.deleteFailed.text, "시크릿 대화 삭제 실패 · 다음 접속 때 다시 시도")
    }

    /// 앱 API 세션은 URL 캐시를 쓰지 않는다(대화·첨부 응답이 캐시 파일에 남지 않게).
    func testAPISessionHasNoURLCache() {
        XCTAssertNil(APIClient.noStoreSession.configuration.urlCache)
        XCTAssertEqual(APIClient.noStoreSession.configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testPurgeIgnoresNormalConversations() async {
        _ = await store.purgeSecret("c_1")
        XCTAssertEqual(api.deleteCalls, [], "시크릿이 아닌 대화는 지우지 않는다")
    }

    func testFailedPurgeRetriesOnActivation() async {
        _ = await sendSecret()
        api.mutationError = .unreachable
        let ok = await store.purgeSecret("s_1")
        XCTAssertFalse(ok)
        XCTAssertNil(store.messages["s_1"], "이 기기에서는 바로 지운다")
        XCTAssertEqual(store.secretNotice, .deleteFailed)
        api.mutationError = nil
        await store.retrySecretCleanup()
        XCTAssertEqual(api.deleteCalls, ["s_1", "s_1"])
        await store.retrySecretCleanup()
        XCTAssertEqual(api.deleteCalls, ["s_1", "s_1"], "성공한 뒤에는 다시 보내지 않는다")
    }

    func testColdStartSweepRunsBeforeTheFirstSecretSend() async {
        let gate = Gate()
        api.secretSweepGate = { await gate.wait() }
        store.beginSecretSweep()
        let sending = Task { await self.sendSecret("첫 질문") }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(api.sendCalls.count, 0, "전체 삭제가 끝나기 전에는 만들지 않는다")
        await gate.open()
        _ = await sending.value
        XCTAssertEqual(api.callOrder, ["sweep", "send:첫 질문"])
    }

    func testFailedSweepRetriesOnlyWithoutALiveSecret() async {
        api.secretSweepError = .unreachable
        store.beginSecretSweep()
        _ = await sendSecret()
        api.secretSweepError = nil
        await store.retrySecretCleanup()
        XCTAssertEqual(api.secretSweepCalls, 1, "열린 시크릿 대화가 있으면 전체 삭제를 미룬다")
        _ = await store.purgeSecret("s_1")
        await store.retrySecretCleanup()
        XCTAssertEqual(api.secretSweepCalls, 2)
        await store.retrySecretCleanup()
        XCTAssertEqual(api.secretSweepCalls, 2, "성공한 뒤에는 다시 하지 않는다")
    }

    func testRetryOfAFailedSecretDraftStaysSecretAndDiscardDropsIt() async {
        api.sendError = .unreachable
        _ = await sendSecret()
        let local = try? XCTUnwrap(store.messages[ChatStore.draftChatId]?.first)
        XCTAssertEqual(local?.status, .failed)
        api.sendError = nil
        let outcome = await store.retry(local!.id)
        guard case .sent("s_1", _, _, _) = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(api.sendSecrets, [true, true])
        XCTAssertEqual(api.sendCalls.last?.route, false)

        // 실패한 채로 화면을 떠나면 새 대화 자리에 남지 않는다.
        api.newChatId = "s_2"
        api.sendError = .unreachable
        _ = await sendSecret("다른 질문")
        XCTAssertNotNil(store.messages[ChatStore.draftChatId])
        store.discardSecretDraft()
        XCTAssertNil(store.messages[ChatStore.draftChatId])
    }
}

/// 테스트에서 비동기 응답을 붙잡아 두었다가 여는 문.
actor Gate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

@MainActor
final class SecretChatNavigationTests: XCTestCase {
    private var nav: AppNavigation!
    private var left: [String?] = []

    override func setUp() async throws {
        nav = AppNavigation(tab: .chat)
        nav.switchTabLater = { $0() }
        nav.cleanUpLater = { $0() }
        left = []
        nav.onSecretLeave = { [unowned self] in self.left.append($0) }
    }

    /// 한 칸: 새 대화 화면을 시크릿으로 켜고 첫 메시지가 대화를 만든다(경로 칸 바꾸기는 폭이 바뀔 때까지 미뤄진다).
    private func startOneColumn(_ id: String = "s_1") {
        nav.chatPath = [.new]
        nav.setSecretNewChat(true, route: .new)
        let token = nav.secretScreen?.id
        nav.secretStarted(id, token: token)
        nav.screenChatChanged(from: nil, to: id, backGoesHome: false)
    }

    func testToggleOnlyOnTheTopNewChatAndOffAgain() {
        nav.setSecretNewChat(true, route: .new)
        XCTAssertNil(nav.secretScreen, "경로에 없는 화면은 켜지 않는다")
        nav.chatPath = [.chat("c_1")]
        nav.setSecretNewChat(true, route: .new)
        XCTAssertNil(nav.secretScreen)
        nav.chatPath = [.chat("c_1"), .new]
        nav.setSecretNewChat(true, route: .new)
        XCTAssertTrue(nav.isSecretNewChat(.new))
        XCTAssertFalse(nav.isSecretNewChat(.fromHome(.new)))
        nav.setSecretNewChat(false, route: .new)
        XCTAssertFalse(nav.isSecretNewChat(.new))
        XCTAssertEqual(left, [], "끄기는 떠남이 아니다")
    }

    /// 시크릿 초안도 보는 동안은 메모리에 남아(폭이 바뀌어 화면을 새로 만들어도 이어 쓴다) 떠나면 함께 버린다.
    func testSecretDraftsLiveInMemoryUntilLeaving() {
        nav.chatPath = [.chat("c_1"), .new]
        nav.setSecretNewChat(true, route: .new)
        nav.saveComposerDraft(ComposerDraft(text: "적던 글"), for: .newChat(fromHome: false))
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        nav.screenChatChanged(from: nil, to: "s_1", backGoesHome: false)
        nav.saveComposerDraft(ComposerDraft(text: "이어 쓰는 글"), for: .chat("s_1"))
        nav.isSplit = true
        XCTAssertEqual(nav.composerDraft(for: .chat("s_1"))?.text, "이어 쓰는 글", "폭이 바뀌어도 남는다")
        nav.selectTab(.home)
        XCTAssertEqual(left, ["s_1"])
        XCTAssertNil(nav.composerDraft(for: .chat("s_1")))
        XCTAssertNil(nav.composerDraft(for: .newChat(fromHome: false)))
    }

    /// 두 칸·Duo: 시크릿 대화 중 `새 대화`(같은 `.new` 값의 다른 화면)를 고르면 떠난 것이다.
    func testSplitNewChatAfterSecretChatLeaves() {
        nav.isSplit = true
        nav.selectInSplit(.new)
        nav.setSecretNewChat(true, route: .new)
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        XCTAssertEqual(left, [], "첫 메시지가 대화를 만든 직후(경로 바꾸기 전)는 그대로")
        nav.screenChatChanged(from: nil, to: "s_1", backGoesHome: false)
        XCTAssertEqual(nav.chatPath, [.chat("s_1")])
        nav.selectInSplit(.new)
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.chatPath, [.new])
        XCTAssertFalse(nav.isSecretNewChat(.new), "새 대화 화면은 일반으로 열린다")
    }

    /// 한 칸: 경로 바꾸기가 미뤄진 동안 새 대화 칸은 그 시크릿 대화다(떠남이 아니다).
    func testDeferredRetargetKeepsTheSecretShown() {
        startOneColumn()
        nav.chatPath = nav.chatPath  // 같은 경로로 다시 써도(관찰 갱신) 그대로
        XCTAssertEqual(left, [])
        XCTAssertEqual(nav.secretScreen?.chatId, "s_1")
    }

    func testBackLeavesOnceWithTheChat() {
        startOneColumn()
        XCTAssertEqual(left, [], "보는 동안은 그대로")
        nav.chatPath = []
        XCTAssertEqual(left, ["s_1"])
        nav.chatPath = [.chat("c_1")]
        XCTAssertEqual(left, ["s_1"], "한 번만")
        XCTAssertNil(nav.secretScreen)
    }

    func testWidthChangeIsNotLeaving() {
        startOneColumn()
        nav.isSplit = true  // 미뤄 둔 칸 바꾸기를 반영한다
        XCTAssertEqual(nav.chatPath, [.chat("s_1")])
        nav.isSplit = false
        XCTAssertEqual(left, [])
        XCTAssertEqual(nav.secretScreen?.chatId, "s_1")
    }

    func testTabSwitchLeavesAndRemovesTheScreen() {
        nav.chatPath = [.chat("c_1")]
        nav.chatPath.append(.new)
        nav.setSecretNewChat(true, route: .new)
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        nav.selectTab(.inbox)
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.chatPath, [.chat("c_1")], "돌아왔을 때 지운 대화 화면이 남지 않는다")
    }

    func testOpeningAnotherChatLeaves() {
        startOneColumn()
        nav.openChat("c_2")  // 알림·편지함·딥링크
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.chatPath, [.chat("c_2")])
    }

    func testPushingAnotherChatOnTopLeavesAndDropsTheSecretBelow() {
        startOneColumn()
        nav.chatPath.append(.chat("c_2"))
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.chatPath, [.chat("c_2")])
    }

    func testHomePillOnTopLeaves() {
        startOneColumn()
        nav.openNewChat(dictate: false)
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.chatPath, [.fromHome(.new)])
    }

    func testSplitSelectingAnotherRowLeaves() {
        nav.isSplit = true
        nav.selectInSplit(.new)
        nav.setSecretNewChat(true, route: .new)
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        nav.screenChatChanged(from: nil, to: "s_1", backGoesHome: false)
        XCTAssertEqual(nav.chatPath, [.chat("s_1")])
        XCTAssertEqual(left, [])
        nav.selectInSplit(.chat("c_2"))
        XCTAssertEqual(left, ["s_1"])
    }

    func testCloseButtonInSplitLeaves() {
        nav.isSplit = true
        nav.selectInSplit(.new)
        nav.setSecretNewChat(true, route: .new)
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        nav.screenChatChanged(from: nil, to: "s_1", backGoesHome: false)
        nav.chatPath.removeLast()  // ✕
        XCTAssertEqual(left, ["s_1"])
    }

    func testHomeOpenedSecretLeavesByBackToHome() {
        nav = AppNavigation(tab: .home)
        nav.switchTabLater = { $0() }
        nav.cleanUpLater = { $0() }
        nav.onSecretLeave = { [unowned self] in self.left.append($0) }
        nav.openNewChat(dictate: false)
        nav.setSecretNewChat(true, route: .fromHome(.new))
        nav.secretStarted("s_1", token: nav.secretScreen?.id)
        nav.backToHome()  // ✕
        XCTAssertEqual(left, ["s_1"])
        XCTAssertEqual(nav.tab, .home)
    }

    func testLeavingWhileTheFirstMessageIsInFlightDeletesWhenItArrives() {
        nav.chatPath = [.new]
        nav.setSecretNewChat(true, route: .new)
        let token = nav.secretScreen?.id
        nav.chatPath = []  // 보내는 중에 뒤로
        XCTAssertEqual(left, [nil], "새 대화 자리의 시크릿 메시지를 버린다")
        nav.secretStarted("s_1", token: token)
        XCTAssertEqual(left, [nil, "s_1"], "늦게 만들어진 대화도 바로 지운다")
    }

    func testLateResultOfAnOldScreenDoesNotAttachToANewSecretScreen() {
        nav.chatPath = [.new]
        nav.setSecretNewChat(true, route: .new)
        let oldToken = nav.secretScreen?.id
        nav.chatPath = []
        nav.chatPath = [.new]
        nav.setSecretNewChat(true, route: .new)
        nav.secretStarted("s_old", token: oldToken)
        XCTAssertEqual(left, [nil, "s_old"])
        XCTAssertTrue(nav.isSecretNewChat(.new), "새로 켠 화면은 그대로")
    }
}

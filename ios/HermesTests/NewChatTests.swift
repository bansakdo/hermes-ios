import XCTest
@testable import Hermes

private func conv(_ id: String, active: String, archived: Int = 0) -> Conversation {
    Conversation(chatId: id, title: "대화 \(id)", summary: nil, createdAt: "2026-11-01T00:00:00.000000+09:00",
                 lastActiveAt: active, archived: archived, lastMessage: "마지막 \(id)")
}

@MainActor
final class NewChatTests: XCTestCase {
    // MARK: 이어서 하기 목록

    func testRecentsOrderedByActivityAndLimited() {
        let list = [conv("a", active: "2026-11-17T08:00:00.000000+09:00"),
                    conv("b", active: "2026-11-17T10:00:00.000000+09:00"),
                    conv("c", active: "2026-11-17T09:00:00.000000+09:00"),
                    conv("d", active: "2026-11-17T11:00:00.000000+09:00")]
        XCTAssertEqual(NewChatRecents.pick(list).map(\.chatId), ["d", "b", "c"], "최근 활동 순 3개")
        XCTAssertEqual(NewChatRecents.limit, 3)
        XCTAssertEqual(NewChatRecents.pick(list, limit: 2).map(\.chatId), ["d", "b"])
        XCTAssertEqual(NewChatRecents.pick(list, limit: 0), [])
        XCTAssertEqual(NewChatRecents.pick([]), [])
    }

    func testRecentsExcludeDraftCurrentAndArchived() {
        let list = [conv(ChatStore.draftChatId, active: "2026-11-17T12:00:00.000000+09:00"),
                    conv("here", active: "2026-11-17T11:00:00.000000+09:00"),
                    conv("old", active: "2026-11-17T10:00:00.000000+09:00", archived: 1),
                    conv("x", active: "2026-11-17T09:00:00.000000+09:00"),
                    conv("y", active: "2026-11-17T08:00:00.000000+09:00")]
        XCTAssertEqual(NewChatRecents.pick(list, excluding: "here").map(\.chatId), ["x", "y"],
                       "새 대화 자리(draft)·이 화면의 대화·보관한 대화는 빼고")
        XCTAssertEqual(NewChatRecents.pick(list).map(\.chatId), ["here", "x", "y"])
    }

    // MARK: 홈 알약 → 새 대화 화면

    func testHomePillOpensNewChatScreenInChatTab() {
        let nav = AppNavigation(tab: .home)
        let epoch = nav.chatEpoch
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.fromHome(.new)], "채팅 탭 `새 대화`와 같은 화면(뒤로 가면 홈)")
        XCTAssertNil(nav.pendingSend, "보내기는 사용자가 한다")
        XCTAssertEqual(nav.chatEpoch, epoch, "채팅 탭 스택을 새로 만들지 않는다")
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .focus, "알약은 키보드")
    }

    /// 열려 있던 대화(적던 답장·첨부 포함)는 그대로 두고 위에 쌓는다: 뒤로 가면 홈이고, 채팅 탭에는 그 대화가 남는다.
    func testHomePillKeepsOpenConversationBelow() {
        let nav = AppNavigation(tab: .home)
        nav.switchTabLater = { $0() }  // 탭 옮기기를 바로
        nav.chatPath = [.chat("a")]
        let epoch = nav.chatEpoch
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.new)])
        XCTAssertEqual(nav.chatEpoch, epoch, "세대가 그대로라 아래 대화 화면의 상태(@State 초안)가 남는다")
        nav.backToHome()
        XCTAssertEqual(nav.tab, .home)
        XCTAssertEqual(nav.chatPath, [.chat("a")], "아래 깔린 대화는 그대로")
        XCTAssertEqual(nav.chatEpoch, epoch)
        // 이어서 하기로 쌓인 초안 화면도 그대로.
        nav.chatPath = [.new, .chat("b")]
        nav.openNewChat(dictate: true)
        XCTAssertEqual(nav.chatPath, [.new, .chat("b"), .fromHome(.new)])
        nav.backToHome()
        XCTAssertEqual(nav.chatPath, [.new, .chat("b")])
    }

    func testHomePillReusesPristineNewChatScreen() {
        let nav = AppNavigation(tab: .home)
        nav.chatPath = [.fromHome(.new)]
        nav.newChatPristine = true
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.chatPath, [.fromHome(.new)], "비어 있는 새 대화 화면을 다시 쓴다")
        XCTAssertEqual(nav.tab, .chat)
        // 채팅 탭에서 연 빈 화면도 다시 쓰되, 이제 홈에서 연 화면이다(뒤로 가면 홈).
        nav.chatPath = [.chat("a"), .new]
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.new)])
        // 글이 있거나 이미 대화가 된 새 대화 화면이면 하나 더 쌓는다.
        nav.chatPath = [.fromHome(.new)]
        nav.newChatPristine = false
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.chatPath, [.fromHome(.new), .fromHome(.new)])
    }

    func testHomeMicStartsDictationOnce() {
        let nav = AppNavigation(tab: .home)
        nav.openNewChat(dictate: true)
        XCTAssertEqual(nav.chatPath, [.fromHome(.new)])
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .dictate)
        XCTAssertEqual(nav.enterNewChat(firstAppear: false, asking: false), .none, "다시 보일 때 또 시작하지 않는다")
        // 마이크 뒤에 알약을 누르면 받아쓰기 요청이 남지 않는다.
        nav.openNewChat(dictate: true)
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.enterNewChat(firstAppear: false, asking: false), .focus)
    }

    /// 새 대화 자리에 질문이 걸린(또는 실패한) 메시지가 있어도 요청은 그 화면에서 꺼내 비운다: 다음 새 대화 화면이 혼자 받아쓰기를 시작하지 않는다.
    func testMicRequestDoesNotLeakPastAskingOrFailedScreen() {
        let nav = AppNavigation(tab: .home)
        nav.openNewChat(dictate: true)
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: true), .none, "질문 알림이 먼저")
        XCTAssertNil(nav.newChatRequest)
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .focus, "다음 화면은 키보드만")
        // 실패한 첫 메시지만 남은 화면(질문 없음): 사용자가 누른 마이크는 그 화면에서 쓰고 끝난다.
        nav.openNewChat(dictate: true)
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .dictate)
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .focus)
    }

    func testFocusOnlyOnFirstAppearWithoutRequest() {
        let nav = AppNavigation()
        XCTAssertEqual(nav.enterNewChat(firstAppear: true, asking: false), .focus)
        XCTAssertEqual(nav.enterNewChat(firstAppear: false, asking: false), .none, "다른 탭에서 돌아올 때마다 키보드가 튀지 않는다")
    }

    func testOtherNavigationDropsNewChatRequest() {
        let moves: [(AppNavigation) -> Void] = [
            { $0.requestSend(HomeSendRequest(text: "보내기", target: .auto)) },
            { $0.openChat("c_1") },
            { $0.openList(.chat) },
            { $0.openInboxItem("i_1") },
            { $0.openJob("j_1") },
        ]
        for move in moves {
            let nav = AppNavigation(tab: .home)
            nav.openNewChat(dictate: true)
            move(nav)
            XCTAssertNil(nav.newChatRequest)
        }
    }

    // MARK: 이어서 하기에서 대화 열기

    func testContinueWithoutDraftReplacesNewChatScreen() {
        let nav = AppNavigation()
        nav.chatPath = [.new]
        nav.continueConversation("c_7", keepingDraft: false)
        XCTAssertEqual(nav.chatPath, [.chat("c_7")], "뒤로 가면 목록")
    }

    func testContinueWithDraftKeepsNewChatScreenBelow() {
        let nav = AppNavigation()
        nav.chatPath = [.new]
        nav.continueConversation("c_7", keepingDraft: true)
        XCTAssertEqual(nav.chatPath, [.new, .chat("c_7")], "뒤로 가면 적던 글이 남은 새 대화 화면")
    }

    // MARK: 홈에서 연 화면의 뒤로

    func testOnlyHomeOpenedScreensGoBackHome() {
        XCTAssertTrue(ChatRoute.fromHome(.new).backGoesHome)
        XCTAssertTrue(ChatRoute.fromHome(.chat("c_1")).backGoesHome)
        XCTAssertFalse(ChatRoute.new.backGoesHome, "채팅 탭 `새 대화`는 지금처럼 목록으로")
        XCTAssertFalse(ChatRoute.chat("c_1").backGoesHome)
        XCTAssertTrue(ChatRoute.new.isNewChat)
        XCTAssertTrue(ChatRoute.fromHome(.new).isNewChat)
        XCTAssertFalse(ChatRoute.fromHome(.chat("c_1")).isNewChat)
        XCTAssertNotEqual(ChatRoute.fromHome(.new), ChatRoute.new, "화면 정체성(.id(route))이 다르다")
    }

    /// 첫 메시지를 보내 화면이 그 대화가 되어도(ChatView의 chatId만 바뀌고 경로 값은 그대로) 뒤로 가면 홈이다.
    func testBackFromHomeChatAfterFirstMessageGoesHome() {
        let nav = AppNavigation(tab: .home)
        nav.switchTabLater = { $0() }  // 탭 옮기기를 바로
        nav.openNewChat(dictate: false)
        nav.newChatPristine = false  // 보냈다
        XCTAssertEqual(nav.chatPath.last?.backGoesHome, true)
        nav.backToHome()
        XCTAssertEqual(nav.tab, .home)
        XCTAssertEqual(nav.chatPath, [], "채팅 탭에는 아무것도 열려 있지 않았다")
        XCTAssertFalse(nav.newChatPristine)
    }

    /// 홈에서 연 새 대화 화면이 `이어서 하기`로 바뀐 대화도 뒤로 가면 홈. 글을 남기고 위에 쌓은 대화는 보통의 뒤로(그 새 대화 화면).
    func testContinueFromHomeScreenKeepsHomeOrigin() {
        let nav = AppNavigation(tab: .home)
        nav.switchTabLater = { $0() }  // 탭 옮기기를 바로
        nav.chatPath = [.chat("a")]
        nav.openNewChat(dictate: false)
        nav.continueConversation("c_7", keepingDraft: false)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.chat("c_7"))])
        nav.backToHome()
        XCTAssertEqual(nav.chatPath, [.chat("a")])

        nav.openNewChat(dictate: false)
        nav.continueConversation("c_8", keepingDraft: true)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.new), .chat("c_8")])
        XCTAssertFalse(nav.chatPath.last!.backGoesHome, "위에 쌓은 대화는 새 대화 화면으로 돌아간다")
        nav.chatPath.removeLast()  // 그 대화의 보통 뒤로
        nav.backToHome()
        XCTAssertEqual(nav.tab, .home); XCTAssertEqual(nav.chatPath, [.chat("a")])
    }

    /// 미뤄 둔 탭 옮기기를 손으로 돌리는 내비게이션(실제 0.4초를 기다리지 않는다).
    private func steppedNav(_ tab: AppNavigation.Tab = .home) -> (AppNavigation, () -> Void) {
        let nav = AppNavigation(tab: tab)
        var pending: [@MainActor () -> Void] = []
        nav.switchTabLater = { pending.append($0) }
        return (nav, { let work = pending; pending = []; work.forEach { $0() } })
    }

    /// 화면 빼기는 바로, 탭 옮기기는 뒤로 전환이 끝난 뒤(채팅 탭이 보이는 동안 스택을 바꾼다).
    func testBackToHomePopsFirstThenSwitchesTab() {
        let (nav, runLater) = steppedNav()
        nav.openNewChat(dictate: false)
        nav.backToHome()
        XCTAssertEqual(nav.chatPath, [])
        XCTAssertEqual(nav.tab, .chat, "아직 채팅 탭")
        runLater()
        XCTAssertEqual(nav.tab, .home)
    }

    /// 시스템 뒤로 버튼·가장자리 밀기는 NavigationStack이 경로의 맨 위 한 칸을 뺀다: 홈에서 연 화면이면 홈으로.
    func testSystemBackOrSwipeFromHomeScreenGoesHome() {
        let (nav, runLater) = steppedNav()
        nav.chatPath = [.chat("a")]
        nav.openNewChat(dictate: false)
        nav.chatPath.removeLast()  // 뒤로 버튼이나 밀기
        XCTAssertEqual(nav.chatPath, [.chat("a")], "아래 깔린 대화는 그대로")
        XCTAssertEqual(nav.tab, .chat)
        runLater()
        XCTAssertEqual(nav.tab, .home)
        // 보낸 뒤 대화가 된 화면(경로 값은 그대로)·이어서 하기로 바뀐 화면도 같다.
        nav.openNewChat(dictate: false)
        nav.continueConversation("c_7", keepingDraft: false)
        nav.chatPath.removeLast()
        runLater()
        XCTAssertEqual(nav.tab, .home)
        XCTAssertEqual(nav.chatPath, [.chat("a")])
    }

    /// 채팅 탭에서 연 화면, 홈 화면 위에 쌓인 화면의 뒤로는 보통의 뒤로(탭 그대로).
    func testOrdinaryBackStaysInChatTab() {
        let (nav, runLater) = steppedNav(.chat)
        nav.chatPath = [.new]
        nav.chatPath.removeLast()
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        nav.openNewChat(dictate: false)
        nav.continueConversation("c_8", keepingDraft: true)
        nav.chatPath.removeLast()  // .chat(c_8) → 홈에서 연 새 대화 화면
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.fromHome(.new)])
    }

    /// 미뤄 둔 사이 다른 탭을 누르거나 다른 길로 옮기면 홈으로 끌려가지 않는다.
    func testPendingHomeReturnIsCancelledByOtherNavigation() {
        let moves: [(AppNavigation) -> Void] = [
            { $0.selectTab(.inbox) },
            { $0.openChat("c_1") },
            { $0.openList(.jobs) },
            { $0.openInboxItem("i_1") },
            { $0.openJob("j_1") },
            { $0.requestSend(HomeSendRequest(text: "키", target: .newConversation)) },
            { $0.openNewChat(dictate: false) },
            { $0.tab = .settings },  // 토큰 배너처럼 탭을 바로 바꾸는 곳
        ]
        for (i, move) in moves.enumerated() {
            let (nav, runLater) = steppedNav()
            nav.openNewChat(dictate: false)
            nav.chatPath.removeLast()
            let before = nav.tab
            move(nav)
            let expected = nav.tab
            runLater()
            XCTAssertEqual(nav.tab, expected, "move \(i) (탭 \(before) → \(expected))")
            XCTAssertNotEqual(nav.tab, .home, "move \(i)")
        }
    }

    /// 편지함 상세에서 `이어서 대화`·`대화로 이동`으로 채팅을 열면 편지함은 목록으로 돌아가 있다(사용자 요청 2026-11-25).
    func testChatOpenedFromInboxLeavesInboxAtList() {
        let nav = AppNavigation(tab: .home)
        nav.openInboxItem("i_1")
        XCTAssertEqual(nav.inboxPath, [.item("i_1")])
        nav.openChatFromInbox("c_1")
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.chat("c_1")])
        nav.selectTab(.inbox)
        XCTAssertEqual(nav.inboxPath, [])
    }

    /// 보고 있는 편지함 탭을 다시 누르면 목록으로 돌아간다.
    func testInboxTabReselectShowsList() {
        let nav = AppNavigation(tab: .home)
        nav.openInboxItem("i_1")
        nav.selectTab(.inbox)
        XCTAssertEqual(nav.inboxPath, [])
        // 다른 탭에서 편지함으로 옮길 때는 열어 둔 상세를 그대로 둔다(일반 탭 전환).
        nav.openInboxItem("i_2")
        nav.selectTab(.jobs)
        nav.selectTab(.inbox)
        XCTAssertEqual(nav.inboxPath, [.item("i_2")])
    }

    /// 채팅 탭을 다시 눌러 한 칸짜리 스택이 비면(맨 처음 화면으로) 뒤로와 모양이 같지만 홈으로 가지 않는다.
    func testChatTabReselectPopToRootStaysInChat() {
        let (nav, runLater) = steppedNav()
        var clock = Date(timeIntervalSince1970: 1000)
        nav.now = { clock }
        nav.openNewChat(dictate: false)
        nav.selectTab(.chat)  // 보고 있는 채팅 탭을 다시 누름
        nav.chatPath = []     // 시스템이 맨 처음 화면으로
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [])
        // 순서가 반대여도(경로가 먼저 비고 선택이 뒤에 와도) 탭 옮기기 때 다시 보므로 같다.
        nav.openNewChat(dictate: false)
        clock += 10
        nav.chatPath = []
        nav.selectTab(.chat)
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        // 오래전 다시 누르기는 상관없다.
        nav.openNewChat(dictate: false)
        clock += 10
        nav.chatPath.removeLast()
        runLater()
        XCTAssertEqual(nav.tab, .home)
    }

    /// 홈에서 연 화면이 이미 없으면(보관·삭제가 끝나기 전에 뒤로 갔음) 아무것도 하지 않는다: 아래 화면을 빼지 않는다.
    func testBackToHomeWithoutHomeScreenDoesNothing() {
        let (nav, runLater) = steppedNav(.chat)
        nav.chatPath = [.chat("a"), .chat("b")]
        nav.backToHome()
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .chat("b")])
        nav.chatPath = []
        nav.backToHome()
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [])
    }

    /// 코드가 경로를 통째로 바꾸는 것(목록 열기)은 홈 화면이 빠져도 뒤로가 아니다.
    func testProgrammaticPathChangesAreNotBack() {
        let (nav, runLater) = steppedNav()
        nav.openNewChat(dictate: false)
        nav.openList(.chat)
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [])
    }

    /// 다른 길로 채팅 탭을 열면(대화 열기·목록) 홈 표시가 남지 않는다.
    func testOtherNavigationClearsHomeOrigin() {
        let nav = AppNavigation(tab: .home)
        nav.openNewChat(dictate: false)
        nav.openChat("c_1")
        XCTAssertEqual(nav.chatPath, [.chat("c_1")])
        nav.openNewChat(dictate: false)
        nav.openList(.chat)
        XCTAssertEqual(nav.chatPath, [])
        nav.openNewChat(dictate: false)
        nav.requestSend(HomeSendRequest(text: "키", target: .newConversation))
        XCTAssertEqual(nav.chatPath, [.new], "설정에서 보내는 요청은 채팅 탭 새 대화")
    }
}

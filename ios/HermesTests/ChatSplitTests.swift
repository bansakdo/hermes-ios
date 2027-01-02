// 구현 목적: 넓은 화면 두 칸 채팅의 경로 변환(ChatSplitPath) 단위 테스트. 두 칸과 한 칸이 같은 chatPath를 쓰므로
// 경로 → (고른 화면, 오른쪽 스택) → 경로가 늘 같고, 두 칸에서 바꾼 위치가 한 칸이 되어도(폭 변경 왕복) 그대로인지 본다.
// 고르기(selectInSplit)는 뒤로가 아니라 홈으로 가지 않고, 오른쪽 칸의 뒤로는 한 칸 화면의 뒤로와 같게 홈으로 돌아가는지도 본다.
import XCTest
@testable import Hermes

@MainActor
final class ChatSplitTests: XCTestCase {
    private let samples: [[ChatRoute]] = [
        [],
        [.chat("a")],
        [.new],
        [.archived],
        [.fromHome(.new)],
        [.chat("a"), .fromHome(.chat("c_7"))],
        [.archived, .chat("old")],
        [.archived, .message(chatId: "old", messageId: "m_1")],
        [.new, .chat("b"), .fromHome(.new)],
    ]

    // MARK: 경로 ⇄ 두 칸

    func testSelectionIsTheFirstRouteAndDetailIsTheRest() {
        XCTAssertNil(ChatSplitPath.selection([]), "아무것도 안 고름 → 빈 상태")
        XCTAssertEqual(ChatSplitPath.detail([]), [])
        XCTAssertEqual(ChatSplitPath.selection([.chat("a")]), .chat("a"))
        XCTAssertEqual(ChatSplitPath.detail([.chat("a")]), [])
        XCTAssertEqual(ChatSplitPath.selection([.archived, .chat("old")]), .archived, "보관함도 오른쪽 칸에서 연다")
        XCTAssertEqual(ChatSplitPath.detail([.archived, .chat("old")]), [.chat("old")])
    }

    func testSplittingAndJoiningRoundTripsEveryPath() {
        for path in samples {
            let joined = ChatSplitPath.path(selection: ChatSplitPath.selection(path), detail: ChatSplitPath.detail(path))
            XCTAssertEqual(joined, path, "\(path)")
        }
    }

    func testNoSelectionDropsTheDetailStack() {
        XCTAssertEqual(ChatSplitPath.path(selection: nil, detail: [.chat("x")]), [], "빈 상태 위에 쌓인 화면은 없다")
        XCTAssertEqual(ChatSplitPath.replacingDetail([], with: [.chat("x")]), [])
    }

    /// 오른쪽 칸 스택의 변화(안에서 더 들어가기·뒤로·맨 처음으로)는 고른 화면을 건드리지 않는다.
    func testReplacingDetailKeepsTheSelection() {
        let path: [ChatRoute] = [.archived]
        let pushed = ChatSplitPath.replacingDetail(path, with: [.chat("old")])
        XCTAssertEqual(pushed, [.archived, .chat("old")])
        XCTAssertEqual(ChatSplitPath.replacingDetail(pushed, with: []), [.archived])
    }

    // MARK: 폭 변경 왕복(회전·분할 크기 변경·Duo 접기)

    /// 한 칸에서 연 위치 → 두 칸 → 한 칸: 경로가 그대로라 고른 대화와 그 안의 화면 위치가 남는다.
    func testCompactToRegularToCompactKeepsThePosition() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.archived, .chat("old")]  // 한 칸: 목록 > 보관함 > 보관 대화
        // 두 칸: 오른쪽 칸에 보관함, 그 위에 보관 대화.
        XCTAssertEqual(ChatSplitPath.selection(nav.chatPath), .archived)
        XCTAssertEqual(ChatSplitPath.detail(nav.chatPath), [.chat("old")])
        XCTAssertTrue(ChatSplitPath.isSelected(.archived, in: nav.chatPath))
        // 다시 한 칸: 같은 값을 쓰는 스택이라 그대로.
        XCTAssertEqual(nav.chatPath, [.archived, .chat("old")])
    }

    /// 두 칸에서 고르고 더 들어간 위치 → 한 칸: 목록 위에 그 대화(와 그 위 화면)가 열린 상태.
    func testRegularChangesShowUpInCompact() {
        let nav = AppNavigation(tab: .chat)
        nav.selectInSplit(.archived)
        nav.chatPath = ChatSplitPath.replacingDetail(nav.chatPath, with: [.chat("old")])  // 오른쪽 칸 NavigationStack이 쌓음
        XCTAssertEqual(nav.chatPath, [.archived, .chat("old")], "한 칸 스택: 목록 > 보관함 > 보관 대화")
        nav.selectInSplit(.chat("b"))
        XCTAssertEqual(nav.chatPath, [.chat("b")], "다른 행을 고르면 그 대화 하나")
        nav.chatPath = ChatSplitPath.replacingDetail(nav.chatPath, with: [])
        XCTAssertEqual(nav.chatPath, [.chat("b")])
    }

    /// chatPath로 대화를 여는 기존 길(홈·편지함·넘기기)은 두 칸에서 오른쪽 칸 선택이 된다.
    func testExistingOpenersSelectInTheDetail() {
        let nav = AppNavigation(tab: .home)
        nav.openChat("c_1")
        XCTAssertEqual(ChatSplitPath.selection(nav.chatPath), .chat("c_1"))
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("c_1"), in: nav.chatPath))
        nav.openChatFromInbox("c_2")
        XCTAssertEqual(ChatSplitPath.selection(nav.chatPath), .chat("c_2"))
        nav.replaceChat("c_2", with: "c_3")
        XCTAssertEqual(nav.chatPath, [.chat("c_3")], "넘기기 뒤 오른쪽 칸이 새 대화")
        nav.openList(.chat)
        XCTAssertNil(ChatSplitPath.selection(nav.chatPath), "`모두 보기`는 빈 상태")
    }

    // MARK: 목록 선택 표시(오른쪽 칸에 보이는 대화 기준)

    func testRowSelectionMatchesTheShownConversation() {
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("a"), in: [.chat("a")]))
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("b"), in: [.chat("a"), .chat("b")]), "보이는 것은 맨 위 칸")
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: [.chat("a"), .chat("b")]))
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("a"), in: [.message(chatId: "a", messageId: "m")]), "검색 이동도 같은 대화")
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("a"), in: [.fromHome(.chat("a"))]), "홈에서 연 대화도 같은 대화")
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: [.new]))
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: [.chat("a"), .fromHome(.new)]), "위에 새 대화 화면이 보이면 아무것도 안 고름")
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: []))
        XCTAssertTrue(ChatSplitPath.isSelected(.archived, in: [.archived]))
        XCTAssertTrue(ChatSplitPath.isSelected(.archived, in: [.archived, .chat("old")]), "보관함 쪽이면 보관함 행")
        XCTAssertFalse(ChatSplitPath.isSelected(.archived, in: [.chat("a")]))
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("old"), in: [.archived, .chat("old")]))
    }

    /// 홈 알약으로 위에 쌓은 뒤 `이어서 하기`로 b를 열면 목록은 b를 고른 것으로 보인다(아래 깔린 a가 아니라).
    func testSelectionFollowsAConversationStackedFromHome() {
        let path: [ChatRoute] = [.chat("a"), .fromHome(.chat("b"))]
        XCTAssertEqual(ChatSplitPath.shownChatId(path), "b")
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("b"), in: path))
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: path))
    }

    // MARK: 보관·삭제가 확인된 대화 빼기

    func testRemovingDropsOnlyThatConversationsScreens() {
        XCTAssertEqual(ChatSplitPath.removing("a", from: [.chat("a")]), [])
        XCTAssertEqual(ChatSplitPath.removing("a", from: [.chat("a"), .fromHome(.chat("b"))]), [.fromHome(.chat("b"))],
                       "아래 깔린 a만 빠지면 보고 있는 b는 그대로")
        XCTAssertEqual(ChatSplitPath.removing("b", from: [.chat("a"), .fromHome(.chat("b"))]), [.chat("a")],
                       "보이는 b가 빠지면 그 화면을 닫는다")
        XCTAssertEqual(ChatSplitPath.removing("old", from: [.archived, .chat("old")]), [.archived], "보관함으로 돌아간다")
        XCTAssertEqual(ChatSplitPath.removing("a", from: [.message(chatId: "a", messageId: "m")]), [])
        XCTAssertEqual(ChatSplitPath.removing("z", from: [.chat("a"), .new]), [.chat("a"), .new])
    }

    /// 확인된 보관·삭제: 두 칸에서만 오른쪽 칸 경로를 고친다(한 칸은 대화 화면이 성공 뒤 스스로 닫는다).
    func testConversationRemovedPrunesOnlyInSplit() {
        let (nav, runLater) = steppedNav(.chat)
        nav.chatPath = [.chat("a")]
        nav.conversationRemoved("a")
        XCTAssertEqual(nav.chatPath, [.chat("a")], "한 칸은 그대로(ChatView가 닫는다)")
        nav.isSplit = true
        nav.chatPath = [.chat("a"), .fromHome(.chat("b"))]
        nav.conversationRemoved("a")
        XCTAssertEqual(nav.chatPath, [.fromHome(.chat("b"))])
        nav.conversationRemoved("b")
        runLater()
        XCTAssertEqual(nav.chatPath, [])
        XCTAssertEqual(nav.tab, .chat, "닫기는 뒤로가 아니라 홈으로 가지 않는다")
    }

    // MARK: 새 대화가 대화가 됨(첫 메시지·통화·되돌리기)

    /// 두 칸: 오른쪽 칸 맨 아래의 새 대화 화면이 대화가 되면 경로 첫 칸이 그 대화가 된다(＋가 다시 먹고 행에 선택 바탕).
    /// 화면 정체성(splitRootID)은 그대로라 ChatView를 새로 만들지 않는다.
    func testNewChatBecomesTheSelectedConversationInSplit() {
        let nav = AppNavigation(tab: .chat)
        nav.isSplit = true
        nav.selectInSplit(.new)
        let root = nav.splitRootID
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: false)
        XCTAssertEqual(nav.chatPath, [.chat("c_9")])
        XCTAssertEqual(nav.splitRootID, root, "같은 화면을 이어 쓴다")
        XCTAssertTrue(ChatSplitPath.isSelected(.chat("c_9"), in: nav.chatPath))
        nav.selectInSplit(.new)
        XCTAssertEqual(nav.chatPath, [.new], "＋가 새 대화 화면을 연다")
        XCTAssertNotEqual(nav.splitRootID, root)
    }

    func testHomeNewChatKeepsItsHomeOriginWhenItBecomesAChat() {
        let nav = AppNavigation(tab: .home)
        nav.isSplit = true
        nav.openNewChat(dictate: false)
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: true)
        XCTAssertEqual(nav.chatPath, [.fromHome(.chat("c_9"))])
    }

    /// 되돌리기(자동 연결 → 새 대화 유지)로 화면의 대화가 바뀌어도 따라간다.
    func testRouteUndoRetargetsTheSelection() {
        let nav = AppNavigation(tab: .chat)
        nav.isSplit = true
        nav.selectInSplit(.chat("c_auto"))
        nav.screenChatChanged(from: "c_auto", to: "c_new", backGoesHome: false)
        XCTAssertEqual(nav.chatPath, [.chat("c_new")])
    }

    /// 대화 화면 경로(새 대화·대화·검색 이동·홈에서 연 것)는 모두 ChatScreen(같은 ChatView 분기)이라 `.new` → `.chat(id)`로
    /// 바뀌어도 화면 정체성이 같다(splitRootID 그대로 + 같은 분기). 보관함만 다른 분기.
    func testNewChatAndChatShareOneChatViewBranch() {
        XCTAssertEqual(ChatScreen(.new), ChatScreen(chatId: nil, focusMessageId: nil, backGoesHome: false))
        XCTAssertEqual(ChatScreen(.chat("x"))?.chatId, "x")
        XCTAssertEqual(ChatScreen(.fromHome(.new))?.backGoesHome, true)
        XCTAssertEqual(ChatScreen(.fromHome(.chat("x"))), ChatScreen(chatId: "x", focusMessageId: nil, backGoesHome: true))
        XCTAssertEqual(ChatScreen(.message(chatId: "a", messageId: "m"))?.focusMessageId, "m")
        XCTAssertNil(ChatScreen(.archived), "보관함은 다른 화면")

        let nav = AppNavigation(tab: .home)
        nav.isSplit = true
        nav.openNewChat(dictate: false)
        let before = (nav.splitRootID, ChatScreen(nav.chatPath[0]))
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: true)
        let after = (nav.splitRootID, ChatScreen(nav.chatPath[0]))
        XCTAssertEqual(before.0, after.0, "같은 정체성(splitRootID)")
        XCTAssertNotNil(before.1)
        XCTAssertNotNil(after.1, "바뀐 뒤에도 같은 ChatView 분기")
        XCTAssertEqual(before.1?.backGoesHome, after.1?.backGoesHome, "홈 표시도 같다")
    }

    /// 한 칸: 스택 칸 값을 바꾸면 화면이 다시 만들어져 튀므로 그대로 두고, 폭이 바뀔 때(어차피 새로 만든다) 바꾼다.
    func testCompactDefersTheChangeUntilTheLayoutFlips() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.new]
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: false)
        XCTAssertEqual(nav.chatPath, [.new], "한 칸은 경로 값 그대로")
        nav.isSplit = true
        XCTAssertEqual(nav.chatPath, [.chat("c_9")])
    }

    /// 기억해 둔 바꾸기는 그 화면이 경로에서 빠지면 버린다(같은 자리에 새로 연 새 대화 화면을 바꾸지 않는다).
    func testDeferredChangeIsDroppedWhenThatScreenLeaves() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.new]
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: false)
        nav.chatPath = []
        nav.chatPath = [.new]
        nav.isSplit = true
        XCTAssertEqual(nav.chatPath, [.new])
    }

    /// 두 칸이라도 오른쪽 칸 스택 위(맨 아래가 아닌 칸)의 새 대화 화면은 한 칸처럼 미룬다(스택 칸을 바꾸면 튄다).
    func testNewChatStackedInTheDetailIsDeferredToo() {
        let nav = AppNavigation(tab: .home)
        nav.isSplit = true
        nav.chatPath = [.chat("a")]
        nav.openNewChat(dictate: false)
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: true)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.new)])
        nav.isSplit = false
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.chat("c_9"))])
    }

    // MARK: 입력창 초안(폭이 바뀌어 화면을 새로 만들어도 남음)

    func testDraftSurvivesALayoutFlipAndLeavesWithItsScreen() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.chat("a")]
        nav.saveComposerDraft(ComposerDraft(text: "적던 글"), for: .chat("a"))
        nav.isSplit = true
        XCTAssertEqual(nav.composerDraft(for: .chat("a"))?.text, "적던 글", "두 칸으로 바뀌어도")
        nav.isSplit = false
        XCTAssertEqual(nav.composerDraft(for: .chat("a"))?.text, "적던 글", "다시 한 칸이어도")
        nav.chatPath = [.chat("a"), .chat("b")]
        XCTAssertEqual(nav.composerDraft(for: .chat("a"))?.text, "적던 글", "아래 깔려 있는 동안은 남는다")
        nav.chatPath = []
        XCTAssertNil(nav.composerDraft(for: .chat("a")), "화면을 떠나면 지금처럼 버린다")
    }

    func testNewChatDraftSurvivesAFlipAndIsDroppedWhenItsScreenLeaves() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.new]
        nav.saveComposerDraft(ComposerDraft(text: "새 글"), for: .newChat(fromHome: false))
        nav.isSplit = true
        XCTAssertEqual(nav.composerDraft(for: .newChat(fromHome: false))?.text, "새 글")
        nav.selectInSplit(.chat("a"))
        XCTAssertNil(nav.composerDraft(for: .newChat(fromHome: false)), "다음 ＋가 옛 글을 물려받지 않는다")
    }

    /// 글 없이 프로필만 골랐어도 폭이 바뀐 뒤 그대로다(말없이 `자동`이 되지 않는다).
    func testChosenProfileAndModelSurviveAFlipWithoutAnyText() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.new]
        let key = ComposerDraftKey.newChat(fromHome: false)
        let choice = NewChatChoice(profile: "alpha", settings: ChatSettings(model: nil, reasoning: "high"))
        nav.saveComposerDraft(ComposerDraft(text: "", choice: choice), for: key)
        nav.isSplit = true
        XCTAssertEqual(nav.composerDraft(for: key)?.choice, choice)
        nav.isSplit = false
        XCTAssertEqual(nav.composerDraft(for: key)?.choice, choice)
        nav.chatPath = []
        XCTAssertNil(nav.composerDraft(for: key), "다음 새 대화는 `자동`부터")
    }

    func testChoosingAnotherProfileDropsTheModel() {
        let high = ChatSettings(model: nil, reasoning: "high")
        var choice = NewChatChoice(profile: "alpha", settings: high)
        choice.choose(profile: "alpha")
        XCTAssertEqual(choice, NewChatChoice(profile: "alpha", settings: high))
        choice.choose(profile: "beta")
        XCTAssertEqual(choice, NewChatChoice(profile: "beta"))
    }

    func testEmptyDraftIsForgotten() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.chat("a")]
        nav.saveComposerDraft(ComposerDraft(text: "x"), for: .chat("a"))
        nav.saveComposerDraft(ComposerDraft(text: ""), for: .chat("a"))
        XCTAssertNil(nav.composerDraft(for: .chat("a")))
    }

    /// 한 칸에서 대화가 된 새 대화 화면(경로는 아직 `.new`)의 초안은 그 대화 키로 남는다.
    func testDraftOfAStartedNewChatSurvivesTheFlip() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.new]
        nav.screenChatChanged(from: nil, to: "c_9", backGoesHome: false)
        nav.saveComposerDraft(ComposerDraft(text: "이어 쓰기"), for: .chat("c_9"))
        nav.chatPath = [.new]  // 다른 변화가 와도
        XCTAssertEqual(nav.composerDraft(for: .chat("c_9"))?.text, "이어 쓰기")
        nav.isSplit = true
        XCTAssertEqual(nav.chatPath, [.chat("c_9")])
        XCTAssertEqual(nav.composerDraft(for: .chat("c_9"))?.text, "이어 쓰기")
    }

    // MARK: AppNavigation(고르기·뒤로와 홈)

    private func steppedNav(_ tab: AppNavigation.Tab = .chat) -> (AppNavigation, () -> Void) {
        let nav = AppNavigation(tab: tab)
        var pending: [@MainActor () -> Void] = []
        nav.switchTabLater = { pending.append($0) }
        return (nav, { let work = pending; pending = []; work.forEach { $0() } })
    }

    /// 홈에서 연 화면이 열린 채로 왼쪽 칸에서 아래 대화를 골라도 뒤로가 아니라서 홈으로 가지 않는다.
    func testSelectingInSplitIsNotABackToHome() {
        let (nav, runLater) = steppedNav(.home)
        nav.chatPath = [.chat("a")]
        nav.openNewChat(dictate: false)
        XCTAssertEqual(nav.chatPath, [.chat("a"), .fromHome(.new)])
        nav.selectInSplit(.chat("a"))  // 경로 모양은 뒤로와 같다([.chat(a)])
        runLater()
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.chat("a")])
        XCTAssertNil(nav.newChatRequest, "홈의 새 대화 요청은 버린다")
    }

    /// 오른쪽 칸 스택의 뒤로(버튼·밀기)는 chatPath에 다시 써서 한 칸 화면과 같이 홈으로 돌아간다.
    func testDetailBackFromHomeScreenStillGoesHome() {
        let (nav, runLater) = steppedNav(.home)
        nav.chatPath = [.chat("a")]
        nav.openNewChat(dictate: false)
        nav.chatPath = ChatSplitPath.replacingDetail(nav.chatPath, with: [])  // 오른쪽 칸의 뒤로
        XCTAssertEqual(nav.chatPath, [.chat("a")])
        runLater()
        XCTAssertEqual(nav.tab, .home)
    }

    /// `새 대화`(＋·빈 상태 버튼)는 오른쪽 칸을 새 대화 화면 하나로 바꾼다.
    func testNewChatReplacesTheDetail() {
        let nav = AppNavigation(tab: .chat)
        nav.chatPath = [.chat("a"), .chat("b")]
        nav.selectInSplit(.new)
        XCTAssertEqual(nav.chatPath, [.new])
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("a"), in: nav.chatPath), "새 대화는 목록 행을 고르지 않는다")
    }
}

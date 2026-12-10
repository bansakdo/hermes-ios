// 구현 목적: 홈 알약이 연 새 대화 화면의 뒤로가 홈 탭으로 가는지(보낸 뒤에도), 채팅 탭에서 연 새 대화는 지금처럼 목록으로 가는지,
// 다른 프로필 칩을 고른 채 새 대화를 시작하면 채팅 목록이 `전체`로 돌아오는지 확인하는 테스트.
// 가짜 서버(127.0.0.1)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER(없으면 건너뜀)이고 new-chat 가짜 서버와 같은 대화
// (`NAS 마운트 끊김` 기본, `11월 자막 정리` writing-notes, `아침 배포…`이면 work-dev로 자동 연결)가 있어야 한다.
import XCTest

final class BackToHomeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] != nil else {
            throw XCTSkip("가짜 서버 환경 변수가 없어 건너뜀")
        }
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"]
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["홈"].waitForExistence(timeout: 15))
        resetChatFilter()
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func chip(_ key: String) -> XCUIElement { el("conversations.profileChip.\(key)") }

    private func openChatList() {
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 10))
    }

    /// 앞 테스트가 남긴 칩 선택을 `전체`로 되돌린다(설정은 앱 실행 사이에 남는다).
    private func resetChatFilter() {
        openChatList()
        XCTAssertTrue(chip("all").waitForExistence(timeout: 15))
        if !chip("all").isSelected { chip("all").tap() }
        app.tabBars.buttons["홈"].tap()
    }

    private func openNewChatFromHome() {
        app.tabBars.buttons["홈"].tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        XCTAssertTrue(app.navigationBars["새 대화"].waitForExistence(timeout: 10))
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
    }

    /// 시스템 뒤로 버튼(그 제목 내비게이션 바의 맨 앞 버튼).
    private func tapBack(_ title: String) { app.navigationBars[title].buttons.element(boundBy: 0).tap() }

    /// 화면 왼쪽 가장자리에서 밀어 뒤로 간다.
    private func swipeBack() {
        let start = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.45))
        start.press(forDuration: 0.05, thenDragTo: app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.45)),
                    withVelocity: .fast, thenHoldForDuration: 0)
    }

    private func assertOnHome(_ message: String) {
        XCTAssertTrue(el("home.greeting").waitForExistence(timeout: 5), message)
        XCTAssertTrue(app.tabBars.buttons["홈"].isSelected, message)
    }

    private func conversationRow(_ title: String) -> XCUIElement {
        app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    func test1HomePillBackGoesHomeAndKeepsChatTabStack() {
        // 채팅 탭에 대화를 열어 둔다.
        openChatList()
        let row = conversationRow("NAS 마운트 끊김")
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.navigationBars["NAS 마운트 끊김"].waitForExistence(timeout: 10))
        // 홈 알약 → 새 대화 → 뒤로 = 홈.
        openNewChatFromHome()
        XCTAssertFalse(app.buttons["chat.backHome"].exists, "따로 만든 뒤로 버튼은 없다(시스템 뒤로·밀기)")
        tapBack("새 대화")
        assertOnHome("뒤로 → 홈 탭")
        // 채팅 탭에는 열어 둔 대화가 그대로 있다(새 대화 화면은 빠졌다).
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.navigationBars["NAS 마운트 끊김"].waitForExistence(timeout: 5), "아래 깔린 대화는 그대로")
        XCTAssertFalse(app.navigationBars["새 대화"].exists)
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 5))
    }

    func test2BackGoesHomeAfterFirstMessage() {
        openNewChatFromHome()
        el("composer.input").typeText("NAS 백업 일정 정리해 줘")
        app.buttons["composer.send"].tap()
        // 첫 메시지가 가면 이 화면이 그 대화가 된다(제목이 바뀐다).
        XCTAssertTrue(app.navigationBars["NAS 백업 일정 정리해 줘"].waitForExistence(timeout: 15), "화면이 그 대화가 됨")
        tapBack("NAS 백업 일정 정리해 줘")
        assertOnHome("보낸 뒤에도 뒤로 → 홈 탭")
        openChatList()
        XCTAssertTrue(conversationRow("NAS 백업 일정 정리해 줘").waitForExistence(timeout: 10), "채팅 탭은 목록")
    }

    func test3ChatTabNewChatKeepsListBack() {
        openChatList()
        app.navigationBars["채팅"].buttons["새 대화"].tap()
        XCTAssertTrue(app.navigationBars["새 대화"].waitForExistence(timeout: 10))
        tapBack("새 대화")
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 5), "뒤로 → 채팅 목록")
    }

    /// 다른 프로필 칩을 고른 채 홈에서 새 대화를 시작해 자동 연결이 다른 프로필로 가면, 목록이 `전체`로 돌아와 그 대화가 보인다.
    func test4NewChatInOtherProfileResetsChipToAll() {
        openChatList()
        chip("p:writing-notes").tap()
        XCTAssertTrue(chip("p:writing-notes").isSelected)
        XCTAssertFalse(conversationRow("NAS 마운트 끊김").exists, "기본 대화는 숨는다")
        openNewChatFromHome()
        el("composer.input").typeText("아침 배포가 안 나가")
        app.buttons["composer.send"].tap()
        XCTAssertTrue(app.navigationBars["아침 배포 누락"].waitForExistence(timeout: 15))
        tapBack("아침 배포 누락")
        assertOnHome("뒤로 → 홈 탭")
        openChatList()
        XCTAssertTrue(chip("all").waitForExistence(timeout: 10))
        XCTAssertTrue(chip("all").isSelected, "칩이 `전체`로 돌아옴")
        XCTAssertTrue(conversationRow("아침 배포 누락").waitForExistence(timeout: 10), "새 대화가 보인다")
    }

    /// 가장자리 밀기로 뒤로 가도 홈 탭(시스템 밀기 동작이 살아 있다).
    func test5EdgeSwipeBackGoesHome() {
        openNewChatFromHome()
        el("composer.input").typeText("밀어서 뒤로")
        swipeBack()
        assertOnHome("밀기 → 홈 탭")
        openChatList()
        XCTAssertFalse(app.navigationBars["새 대화"].exists, "새 대화 화면은 빠졌다")
    }

    /// 홈에서 연 화면 한 칸만 있는 채팅 탭을 다시 누르면(맨 처음 화면으로) 목록에 남는다(홈으로 가지 않는다).
    func test6ChatTabReselectStaysInChatList() {
        openNewChatFromHome()
        // 보내서 대화가 된 화면(스택은 여전히 홈에서 연 한 칸). 키보드가 탭 막대를 덮고 있으니 말풍선을 끌어 내린 뒤 누른다.
        el("composer.input").typeText("다시 누르기 확인")
        app.buttons["composer.send"].tap()
        XCTAssertTrue(app.navigationBars["다시 누르기 확인"].waitForExistence(timeout: 15))
        let bubble = el("message.user")
        XCTAssertTrue(bubble.waitForExistence(timeout: 5))
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 5), "다시 누르기 → 채팅 목록")
        Thread.sleep(forTimeInterval: 1.0)
        XCTAssertTrue(app.navigationBars["채팅"].exists, "홈으로 끌려가지 않는다")
        XCTAssertTrue(app.tabBars.buttons["채팅"].isSelected)
    }
}

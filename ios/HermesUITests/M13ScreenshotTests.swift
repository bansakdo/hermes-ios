// 구현 목적: M13 대화별 프로필(새 대화 프로필 칩·고르기 시트·자동 연결 알약·애매할 때 시트·목록/홈/검색 아이콘·
// 프로필 사용 불가) 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 실제 게이트웨이가 아닌 가짜 서버(프로필 API·자동 연결 흉내)에서만 돈다.
// 가짜 서버 규칙: 글에 `아침 배포`이 있으면 업무 개발로 자동 연결, `배포 실패`이 있으면 묻는다(후보 2개 + 기본).
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M13ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private var server = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.server = server
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
    }

    private func launch() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func tap(_ id: String) {
        let e = el(id)
        XCTAssertTrue(e.waitForExistence(timeout: 10), id)
        e.tap()
    }

    private func openNewChat() {
        app.tabBars.buttons["채팅"].tap()
        let new = app.navigationBars.buttons["새 대화"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 10))
        new.tap()
        XCTAssertTrue(el("chat.profileChip").waitForExistence(timeout: 10))
    }

    private func type(_ text: String) {
        let input = el("composer.input")
        input.tap()
        input.typeText(text)
        Thread.sleep(forTimeInterval: 0.5)
    }

    private func openChat(_ title: String) {
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), title)
        row.tap()
    }

    func test1ListsHomeSearch() {
        launch()
        app.tabBars.buttons["홈"].tap()
        XCTAssertTrue(el("home.section.recent").waitForExistence(timeout: 15))
        shot("home-progress-icons", wait: 2)
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.staticTexts["배포 지연 로그 분석"].waitForExistence(timeout: 15))
        shot("chat-list-icons", wait: 2)
        let search = app.searchFields.firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 10))
        search.tap()
        search.typeText("정리")
        XCTAssertTrue(el("search.message").waitForExistence(timeout: 10))
        shot("search-icons", wait: 1.5)
    }

    func test2NewChatPickAndAutoRoute() {
        launch()
        openNewChat()
        type("업무 봇이 아침 배포를 안 돌려")
        shot("new-chat-chip")
        tap("chat.profileChip")
        XCTAssertTrue(el("profileSheet.auto").waitForExistence(timeout: 10))
        shot("profile-sheet", wait: 1.5)
        tap("profileSheet.row.work-dev")
        XCTAssertTrue(el("profileSheet.auto").waitForNonExistence(timeout: 5))
        shot("profile-chip-chosen")
        // 자동으로 되돌려 보내면 서버가 자동 연결한다.
        tap("chat.profileChip")
        tap("profileSheet.auto")
        XCTAssertTrue(el("profileSheet.auto").waitForNonExistence(timeout: 5))
        tap("composer.send")
        XCTAssertTrue(el("profileRoute.banner").waitForExistence(timeout: 10))
        XCTAssertTrue(el("chat.profileLine").waitForExistence(timeout: 10))
        shot("auto-route-pill", wait: 0.8)
    }

    func test3AskWhenAmbiguous() {
        launch()
        openNewChat()
        type("배포가 자꾸 실패하는 원인 봐줘")
        tap("composer.send")
        XCTAssertTrue(el("profileAsk.row.research-dev").waitForExistence(timeout: 10))
        shot("profile-ask-sheet", wait: 1.5)
        tap("profileAsk.row.research-dev")
        XCTAssertTrue(el("chat.profileLine").waitForExistence(timeout: 10))
        shot("ask-chosen")
    }

    func test4UnavailableProfiles() {
        launch()
        openChat("옛 봇 알림 정리")
        XCTAssertTrue(el("chat.profileUnavailable").waitForExistence(timeout: 10))
        shot("profile-unavailable-off")
        app.navigationBars.buttons.element(boundBy: 0).tap()
        openChat("레거시 운영 점검")
        XCTAssertTrue(el("chat.profileUnavailable").waitForExistence(timeout: 10))
        shot("profile-unavailable-missing")
    }
}

// 구현 목적: 홈 개편(확인 필요·답변 중·최근 대화 섹션과 아래 입력 알약) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(열린 승인 카드 1, 실패 작업 1, 실행 중 작업 1, 답변 중 대화 1)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class Home2ScreenshotTests: XCTestCase {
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
        XCTAssertTrue(app.tabBars.buttons["홈"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func test1HomeSections() {
        launch()
        app.tabBars.buttons["홈"].tap()
        XCTAssertTrue(el("home.section.attention").waitForExistence(timeout: 15))
        XCTAssertTrue(el("home.section.answering").exists)
        XCTAssertTrue(el("home.pill.answering").exists)
        XCTAssertTrue(app.buttons["home.ask"].exists)
        XCTAssertTrue(app.buttons["home.mic"].exists)
        XCTAssertEqual(app.buttons["home.mic"].label, "받아쓰기로 새 대화")
        XCTAssertFalse(app.buttons["home.composer"].exists, "위쪽 입력창은 없다")
        shot("home-top", wait: 2)
        app.swipeUp()
        XCTAssertTrue(el("home.section.recent").waitForExistence(timeout: 5))
        // 마지막 최근 대화 줄이 입력 알약 위에 온전히 보인다.
        let rows = app.buttons.matching(identifier: "home.recent.chat")
        XCTAssertGreaterThan(rows.count, 0)
        let last = rows.element(boundBy: rows.count - 1)
        XCTAssertTrue(last.isHittable)
        XCTAssertLessThanOrEqual(last.frame.maxY, app.buttons["home.ask"].frame.minY)
        shot("home-bottom", wait: 1)
    }

    func test2AskPillOpensNewChatWithKeyboard() {
        launch()
        app.tabBars.buttons["홈"].tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        // 따로 띄우던 시트 대신 채팅 탭의 새 대화 화면이 열린다.
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        XCTAssertTrue(app.navigationBars["새 대화"].exists)
        XCTAssertFalse(el("compose.input").exists, "옛 입력 시트는 없다")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "키보드가 바로 열린다")
        shot("new-chat-keyboard", wait: 1)
    }

    func test3RowsAndChipsNavigate() {
        launch()
        app.tabBars.buttons["홈"].tap()
        let failing = el("home.attention.failing")
        XCTAssertTrue(failing.waitForExistence(timeout: 15))
        failing.tap()
        XCTAssertTrue(app.tabBars.buttons["작업"].isSelected)
        XCTAssertTrue(el("jobDetail.menu").waitForExistence(timeout: 10), "작업 상세가 열린다")
        app.tabBars.buttons["홈"].tap()
        el("home.attention.prompt").tap()
        XCTAssertTrue(app.tabBars.buttons["편지함"].isSelected)
        XCTAssertTrue(app.staticTexts["승인 요청: systemctl restart hermes-gateway"].waitForExistence(timeout: 10))
        app.tabBars.buttons["홈"].tap()
        el("home.pill.unread").tap()
        XCTAssertTrue(app.tabBars.buttons["편지함"].isSelected)
        XCTAssertTrue(app.navigationBars["편지함"].waitForExistence(timeout: 10), "편지함 목록으로")
    }

    /// 섹션 머리 링크(`편지함`·`모두 보기`)는 44pt 이상 누르는 영역이고, 카드와 겹치지 않으며, 누르면 목록으로 간다.
    func test4HeaderLinksAreFullTargets() {
        launch()
        app.tabBars.buttons["홈"].tap()
        let inbox = app.buttons["home.section.attention.more"]
        XCTAssertTrue(inbox.waitForExistence(timeout: 15))
        XCTAssertGreaterThanOrEqual(inbox.frame.height.rounded(), 44)
        let firstAttention = el("home.attention.prompt")
        XCTAssertLessThanOrEqual(inbox.frame.maxY, firstAttention.frame.minY, "링크 영역이 카드 첫 줄과 겹치지 않는다")
        inbox.tap()
        XCTAssertTrue(app.tabBars.buttons["편지함"].isSelected)
        XCTAssertTrue(app.navigationBars["편지함"].waitForExistence(timeout: 10))

        app.tabBars.buttons["홈"].tap()
        app.swipeUp()
        let all = app.buttons["home.section.recent.more"]
        XCTAssertTrue(all.waitForExistence(timeout: 5))
        XCTAssertGreaterThanOrEqual(all.frame.height.rounded(), 44)
        XCTAssertLessThanOrEqual(all.frame.maxY, app.buttons.matching(identifier: "home.recent.chat").firstMatch.frame.minY)
        // 아래쪽 가장자리를 눌러도 링크가 받는다(카드가 가로채지 않는다).
        all.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap()
        XCTAssertTrue(app.tabBars.buttons["채팅"].isSelected)
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 10), "채팅 목록으로")
    }
}

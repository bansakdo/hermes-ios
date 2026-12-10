// 구현 목적: 채팅 탭에 대화 B가 열려 있을 때 홈에서 대화 A를 눌러도 A가 보이는지(앞 대화가 남던 회귀) 확인하는 테스트.
// 가짜 서버(127.0.0.1)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER(없으면 건너뜀)이고, `NAS 마운트 끊김`과
// `배포 지연 로그 분석` 대화가 홈 최근 대화에 있어야 한다.
import XCTest

final class OpenChatFromHomeTests: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] != nil else {
            throw XCTSkip("가짜 서버 환경 변수가 없어 건너뜀")
        }
        continueAfterFailure = false
    }

    private func recentRow(_ title: String) -> XCUIElement {
        app.buttons.matching(identifier: "home.recent.chat")
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    func testHomeRecentOpensTappedChatWhileAnotherIsOpen() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"]
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        // 채팅 탭에서 B를 연다.
        app.tabBars.buttons["채팅"].tap()
        let b = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "NAS 마운트 끊김")).firstMatch
        XCTAssertTrue(b.waitForExistence(timeout: 15))
        b.tap()
        XCTAssertTrue(app.navigationBars["NAS 마운트 끊김"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["NAS 마운트가 자꾸 끊겨"].waitForExistence(timeout: 10))
        // 홈에서 A를 누른다.
        app.tabBars.buttons["홈"].tap()
        let a = recentRow("배포 지연 로그 분석")
        XCTAssertTrue(a.waitForExistence(timeout: 15))
        a.tap()
        XCTAssertTrue(app.navigationBars["배포 지연 로그 분석"].waitForExistence(timeout: 10), "제목이 A")
        XCTAssertTrue(app.staticTexts["배포 지연 로그 봐 줘"].waitForExistence(timeout: 10), "A의 메시지")
        XCTAssertFalse(app.staticTexts["NAS 마운트가 자꾸 끊겨"].exists, "B의 메시지가 남지 않는다")
        // 뒤로 가면 채팅 목록.
        app.navigationBars["배포 지연 로그 분석"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 5))
    }
}

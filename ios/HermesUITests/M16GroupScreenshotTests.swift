// 구현 목적: M16 그룹 대화 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀): 채팅 목록 그룹 행·그룹 대화(작성자·ask 줄·승인 대기 줄·계획 카드)·
// 고치기 입력·그룹 정보(잠김/열림)·새 그룹 시트(검증 문구 포함). 실제 게이트웨이가 아닌 가짜 서버에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX.
import XCTest

final class M16GroupScreenshotTests: XCTestCase {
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

    func testGroupScreens() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.staticTexts["업무 점검"].firstMatch.waitForExistence(timeout: 10))
        shot("list", wait: 1.5)

        // 그룹 대화
        app.staticTexts["업무 점검"].firstMatch.tap()
        XCTAssertTrue(el("groupPlan.approve").waitForExistence(timeout: 10))
        shot("chat-bottom", wait: 1.5)
        app.swipeDown()
        shot("chat-top", wait: 1.0)
        app.swipeUp()
        // 고치기: 입력창이 수정 의견을 받는다
        tap("groupPlan.revise")
        XCTAssertTrue(el("groupPlan.reviseCancel").waitForExistence(timeout: 5))
        shot("chat-revise", wait: 1.0)
        tap("groupPlan.reviseCancel")

        // 그룹 정보(요청이 도는 중: 진행자·멤버 잠김)
        tap("chat.title")
        XCTAssertTrue(el("group.locked").waitForExistence(timeout: 5))
        shot("info-locked", wait: 1.0)
        tap("group.close")
        app.navigationBars.buttons.firstMatch.tap()

        // 쉬는 그룹의 정보(바꿀 수 있음)
        XCTAssertTrue(app.staticTexts["릴리스 점검"].firstMatch.waitForExistence(timeout: 10))
        app.staticTexts["릴리스 점검"].firstMatch.tap()
        tap("chat.title")
        XCTAssertTrue(el("group.title").waitForExistence(timeout: 5))
        shot("info-idle", wait: 1.0)
        tap("group.close")
        app.navigationBars.buttons.firstMatch.tap()

        // 새 그룹 시트: 진행자만 고르면 멤버 안내
        app.navigationBars.buttons["새 대화"].tap()
        tap("chat.newGroup")
        let title = el("group.title")
        XCTAssertTrue(title.waitForExistence(timeout: 5))
        title.tap()
        title.typeText("배포 점검")
        tap("group.facilitator.default")
        XCTAssertTrue(el("group.message").waitForExistence(timeout: 5))
        app.swipeUp()
        shot("new-group-validation", wait: 1.0)
        tap("group.member.work-dev")
        tap("group.member.research-dev")
        shot("new-group-ready", wait: 1.0)
    }
}

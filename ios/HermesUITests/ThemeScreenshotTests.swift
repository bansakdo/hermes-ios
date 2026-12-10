// 구현 목적: 테마(L4/D3) 확인용 화면 캡처 전용 테스트. 실서버를 읽기만 하고 메시지는 보내지 않는다.
// 토큰은 HERMES_UITEST_TOKEN 환경 변수로만 받고, 저장 폴더는 HERMES_SHOT_DIR, 파일 접미사는 HERMES_SHOT_SUFFIX(light|dark).
// usage: TEST_RUNNER_HERMES_UITEST_TOKEN=<token> TEST_RUNNER_HERMES_SHOT_DIR=<dir> TEST_RUNNER_HERMES_SHOT_SUFFIX=light \
//          xcodebuild test -scheme Hermes -only-testing:HermesUITests/ThemeScreenshotTests -skipPackagePluginValidation -destination '...'
import XCTest

final class ThemeScreenshotTests: XCTestCase {
    func testCaptureScreens() throws {
        let env = ProcessInfo.processInfo.environment
        guard let token = env["HERMES_UITEST_TOKEN"], !token.isEmpty,
              let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = env["HERMES_SHOT_SERVER"] ?? "http://127.0.0.1:8643/app"
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()

        func shot(_ name: String) {
            Thread.sleep(forTimeInterval: 2.5)
            let data = XCUIScreen.main.screenshot().pngRepresentation
            XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
        }

        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        shot("home")

        app.tabBars.buttons["채팅"].tap()
        shot("chats")

        // 도구 줄이 있는 대화를 우선 고르고, 없으면 첫 대화를 연다.
        let titles = app.staticTexts.matching(identifier: "conversation.title")
        XCTAssertTrue(titles.firstMatch.waitForExistence(timeout: 15))
        var opened = false
        for i in 0..<min(titles.count, 8) {
            titles.element(boundBy: i).tap()
            Thread.sleep(forTimeInterval: 2.5)
            // 끝난 턴의 도구는 묶음(turn.activity)으로 접혀 있다.
            if app.descendants(matching: .any).matching(identifier: "message.tool").count > 0
                || app.buttons.matching(identifier: "turn.activity").firstMatch.exists {
                opened = true; break
            }
            app.navigationBars.buttons.element(boundBy: 0).tap()
            XCTAssertTrue(titles.firstMatch.waitForExistence(timeout: 10))
        }
        if !opened { titles.firstMatch.tap() }
        shot("conversation")
        app.navigationBars.buttons.element(boundBy: 0).tap()

        app.tabBars.buttons["편지함"].tap()
        shot("inbox")
        app.tabBars.buttons["작업"].tap()
        shot("jobs")
        app.tabBars.buttons["설정"].tap()
        shot("settings")
    }
}

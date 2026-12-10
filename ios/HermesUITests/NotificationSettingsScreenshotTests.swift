// 구현 목적: 설정 › 알림 캡처 전용 테스트(HERMES_SHOT_DIR이 없으면 건너뜀). 서버는 닿지 않는 주소(127.0.0.1:9)로 둬 실제 서버에 붙지 않는다.
// 처음 열 때 뜨는 알림 권한 창에서 `허용 안 함`(첫 단추)을 눌러 권한 꺼짐 안내까지 보이게 한다.
// usage: TEST_RUNNER_HERMES_SHOT_DIR=<폴더> TEST_RUNNER_HERMES_SHOT_SUFFIX=<기기-light> xcodebuild test -only-testing:HermesUITests/NotificationSettingsScreenshotTests
import XCTest

final class NotificationSettingsScreenshotTests: XCTestCase {
    private var dir = ""
    private var suffix = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["HERMES_SHOT_DIR"] else { throw XCTSkip("캡처 환경 변수가 없어 건너뜀") }
        self.dir = dir
        self.suffix = env["HERMES_SHOT_SUFFIX"] ?? "light"
        continueAfterFailure = false
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    func testNotificationSettingsScreen() {
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = "http://127.0.0.1:9/app"
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        let settingsTab = app.buttons.matching(NSPredicate(format: "label == %@", "설정")).firstMatch
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 15))
        settingsTab.tap()
        let entry = app.descendants(matching: .any)["settings.notifications"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        shot("settings-entry")
        entry.tap()

        // 처음 열면 권한 창이 뜬다(이미 정했으면 뜨지 않는다).
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let alert = springboard.alerts.firstMatch
        if alert.waitForExistence(timeout: 5) {
            shot("permission-alert", wait: 0.5)
            alert.buttons.element(boundBy: 0).tap()
        }
        XCTAssertTrue(app.descendants(matching: .any)["notifications.replies"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(app.descendants(matching: .any)["notifications.openSettings"].firstMatch.waitForExistence(timeout: 5))
        shot("notifications-denied")

        app.descendants(matching: .any)["notifications.jobs"].firstMatch.tap()
        let failures = app.descendants(matching: .any)["notifications.jobs.failures"].firstMatch
        XCTAssertTrue(failures.waitForExistence(timeout: 5))
        failures.tap()
        shot("jobs-picker")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.staticTexts["실패만"].waitForExistence(timeout: 5))
        shot("notifications-failures")
    }
}

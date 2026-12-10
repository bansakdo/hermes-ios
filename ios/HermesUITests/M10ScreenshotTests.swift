// 구현 목적: M10 SSH 터미널 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 터미널 화면은 `-terminalDemo` 데모 모드라 서버가 필요 없다.
// 도구 카드 메뉴만 샌드박스 서버(TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN)가 필요하다. 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M10ScreenshotTests: XCTestCase {
    private var dir = ""
    private var suffix = ""
    private var server: String?
    private var token: String?

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.dir = dir
        self.suffix = suffix
        server = env["HERMES_UITEST_SERVER"]
        token = env["HERMES_UITEST_TOKEN"]
        continueAfterFailure = false
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    /// 터미널 데모로 띄운다. state: connected|trust|changed 등, extra: 추가 런치 인자.
    private func launchTerminal(state: String = "connected", extra: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-terminalDemo", "-terminalDemoState", state, "-terminalDemoScheme", suffix,
                               "-terminal.user", "me", "-terminal.host", "my-mac"] + extra
        app.launch()
        XCTAssertTrue(app.buttons["terminal.close"].waitForExistence(timeout: 15))
        return app
    }

    /// 설정 탭 › 터미널(사용자 채움). 서버 없이 뜬다.
    private func launchSettings() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-terminal.user", "me", "-terminal.host", "my-mac"]
        if let server, let token { app.launchEnvironment["HERMES_UITEST_SERVER"] = server; app.launchEnvironment["HERMES_UITEST_TOKEN"] = token }
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        return app
    }

    private func openTerminalSettings(_ app: XCUIApplication) {
        let row = app.descendants(matching: .any)["settings.terminalSettings"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10), app.debugDescription)
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.settings.user"].waitForExistence(timeout: 10))
    }

    func testSettings() {
        let app = launchSettings()
        openTerminalSettings(app)
        shot("settings")
    }

    func testKey() {
        let app = launchSettings()
        openTerminalSettings(app)
        app.buttons["terminal.settings.key"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.key.copy"].waitForExistence(timeout: 10))
        shot("key")
    }

    func testTrust() {
        let app = launchTerminal(state: "trust")
        XCTAssertTrue(app.buttons["terminal.trust"].waitForExistence(timeout: 10))
        shot("trust")
    }

    func testTerminalKeyboardUp() {
        let app = launchTerminal()
        XCTAssertTrue(app.buttons["terminal.key.hide"].waitForExistence(timeout: 10))
        shot("terminal-keyboard-up", wait: 1.5)
    }

    func testTerminalKeyboardDown() {
        let app = launchTerminal()
        let hide = app.buttons["terminal.key.hide"]
        XCTAssertTrue(hide.waitForExistence(timeout: 10))
        hide.tap()
        XCTAssertTrue(app.buttons["terminal.keyboard"].waitForExistence(timeout: 5))
        shot("terminal-keyboard-down")
    }

    func testQuickCommands() {
        let app = launchTerminal()
        app.buttons["terminal.key.hide"].tap()
        let quick = app.buttons["terminal.quick"]
        XCTAssertTrue(quick.waitForExistence(timeout: 5))
        quick.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.quick.sheet"].waitForExistence(timeout: 5))
        shot("quick-commands")
    }

    func testReconnectPill() {
        let app = launchTerminal(extra: ["-terminalDemoNotice"])
        XCTAssertTrue(app.staticTexts["hermes 세션에 다시 연결됨"].waitForExistence(timeout: 5))
        shot("reconnect-pill", wait: 0.3)
    }

    func testHostKeyChanged() {
        let app = launchTerminal(state: "changed")
        XCTAssertTrue(app.buttons["terminal.hostkey.close"].waitForExistence(timeout: 5))
        shot("hostkey-changed")
    }

    func testMoreMenu() {
        let app = launchTerminal()
        app.buttons["terminal.more"].tap()
        XCTAssertTrue(app.buttons["텍스트 선택"].waitForExistence(timeout: 5))
        shot("more-menu", wait: 0.8)
    }

    func testToolCardMenu() throws {
        guard let server, let token, !token.isEmpty else { throw XCTSkip("샌드박스 서버 환경 변수가 없어 건너뜀") }
        let app = XCUIApplication()
        app.launchArguments = ["-terminal.user", "me"]
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", "M9 답변 표시")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        // M11: 끝난 턴의 도구 카드는 묶음으로 접혀 있다. 펼친다.
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        if group.waitForExistence(timeout: 3), group.value as? String == "접힘" { group.tap() }
        let tools = app.descendants(matching: .any).matching(identifier: "message.tool")
        var n = 0
        while !tools.firstMatch.exists && n < 12 { app.swipeDown(velocity: .fast); n += 1 }
        let terminalCard = tools.matching(NSPredicate(format: "label CONTAINS %@", "명령 실행")).firstMatch
        XCTAssertTrue(terminalCard.waitForExistence(timeout: 5), tools.debugDescription)
        terminalCard.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["터미널에서 열기"].waitForExistence(timeout: 5))
        shot("tool-card-menu", wait: 0.8)
    }
}

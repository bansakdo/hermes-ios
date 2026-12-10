// 구현 목적: 시크릿 대화 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 새 대화 화면의 `시크릿` 전환 → 시크릿 대화 화면 → ✕로 나온 뒤
// `시크릿 대화 삭제됨`, 그리고 시크릿 프로필이 없을 때 일반으로 되돌아가는 모습. 실제 게이트웨이가 아닌 가짜 서버에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class SecretChatScreenshotTests: XCTestCase {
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

    private func openNewChat() {
        app.tabBars.buttons["채팅"].tap()
        let new = app.buttons["새 대화"].firstMatch
        XCTAssertTrue(new.waitForExistence(timeout: 15))
        new.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        // 시뮬레이터 키보드 첫 안내(밀어서 입력)를 닫는다.
        let tip = app.buttons["Continue"].firstMatch
        if tip.waitForExistence(timeout: 2) { tip.tap() }
    }

    func test1SecretToggleChatAndLeave() {
        launch()
        openNewChat()
        let toggle = el("chat.secretToggle")
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "시크릿 대화로 전환")
        XCTAssertTrue(el("newchat.secretHint").waitForExistence(timeout: 5))
        shot("secret-1-newchat")

        toggle.tap()
        XCTAssertEqual(el("chat.secretToggle").label, "일반 대화로 전환")
        XCTAssertTrue(el("chat.secretNotice").waitForExistence(timeout: 5))
        XCTAssertTrue(el("chat.secretTitle").exists)
        XCTAssertFalse(app.buttons["composer.voiceCall"].exists, "시크릿은 통화 버튼이 없다")
        shot("secret-2-toggled")

        el("composer.input").tap()
        el("composer.input").typeText("이사 준비할 때 뭐부터 챙겨야 해?")
        app.buttons["composer.send"].tap()
        XCTAssertTrue(el("chat.secretEnd").waitForExistence(timeout: 10), "보낸 뒤에는 ✕")
        XCTAssertFalse(el("chat.secretToggle").exists, "보낸 뒤에는 전환이 사라진다")
        XCTAssertEqual(el("chat.secretEnd").label, "시크릿 대화 끝내기")
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "희망 범위")).firstMatch.waitForExistence(timeout: 10))
        shot("secret-3-chat")

        el("chat.secretEnd").tap()
        XCTAssertTrue(el("secretToast").waitForExistence(timeout: 10))
        shot("secret-4-after-leave", wait: 0.6)
        // 목록에 시크릿 대화가 없다.
        XCTAssertFalse(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "이사")).firstMatch.exists)
    }

    func test2SecretProfileMissingReturnsToNormal() {
        launch()
        openNewChat()
        el("chat.secretToggle").tap()
        el("composer.input").tap()
        el("composer.input").typeText("프로필없음 시험")
        app.buttons["composer.send"].tap()
        XCTAssertTrue(app.staticTexts["시크릿 프로필 없음"].waitForExistence(timeout: 10))
        XCTAssertEqual(el("chat.secretToggle").label, "시크릿 대화로 전환", "일반으로 되돌린다")
        XCTAssertEqual(el("composer.input").value as? String, "프로필없음 시험", "글을 입력창에 돌려준다")
        shot("secret-5-profile-missing", wait: 0.3)
    }
}

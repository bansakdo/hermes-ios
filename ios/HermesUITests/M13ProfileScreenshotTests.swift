// 구현 목적: M13 프로필 상세 추가(시안 6~8) 캡처 전용 테스트(환경 변수가 없으면 건너뜀): 목록·상세 아이콘, 앱 대화 토글,
// 설명 자동 생성(확인·진행·완료), 아이콘 편집(이모지·배경색·색상 코드·사진 탭). 실제 게이트웨이가 아닌 가짜 서버에서만 돈다.
// 가짜 서버 규칙: 메모장(side-notes)의 앱 대화를 바꾸면 restart_required, 설명 생성은 8초 뒤 끝나고 직접 쓴 설명이면 먼저 409.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M13ProfileScreenshotTests: XCTestCase {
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
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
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

    private func openProfiles() {
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        XCTAssertTrue(el("profiles.row.work-dev").waitForExistence(timeout: 10))
    }

    private func openDetail(_ name: String) {
        tap("profiles.row.\(name)")
        XCTAssertTrue(el("profile.model").waitForExistence(timeout: 10))
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    func test1ListAndDetail() {
        launch()
        openProfiles()
        shot("profile-list-icons", wait: 2)
        openDetail("work-dev")
        XCTAssertTrue(el("profile.appChat").waitForExistence(timeout: 10))
        shot("profile-detail-app-chat", wait: 1.5)
        app.swipeUp()
        XCTAssertTrue(el("profile.describe").waitForExistence(timeout: 5))
        shot("profile-detail-describe")
    }

    func test2IconEditorEmoji() {
        launch()
        openProfiles()
        openDetail("work-dev")
        tap("profile.changeIcon")
        XCTAssertTrue(el("profileIcon.save").waitForExistence(timeout: 10))
        shot("icon-editor-emoji", wait: 1.5)
        tap("profileIcon.emoji.🚀")
        tap("profileIcon.color.#5C7CFA")
        shot("icon-editor-picked")
        let hex = el("profileIcon.hex")
        // 커서를 칸 끝에 두고 지운다(가운데를 누르면 커서가 중간에 선다).
        hex.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        hex.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "#12G")
        XCTAssertTrue(el("profileIcon.hexInvalid").waitForExistence(timeout: 5))
        shot("icon-editor-hex-invalid")
        hex.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 8) + "#3D5BA9")
        XCTAssertTrue(el("profileIcon.hexInvalid").waitForNonExistence(timeout: 5))
        tap("profileIcon.save")
        XCTAssertTrue(el("profileIcon.save").waitForNonExistence(timeout: 10))
        XCTAssertTrue(el("profile.notice").waitForExistence(timeout: 5))
        shot("icon-saved", wait: 0.8)
        back()
        XCTAssertTrue(el("profiles.row.work-dev").waitForExistence(timeout: 10))
        shot("profile-list-icon-updated")
    }

    func test3IconEditorPhoto() {
        launch()
        openProfiles()
        openDetail("research-dev")
        tap("profile.changeIcon")
        XCTAssertTrue(el("profileIcon.removePhoto").waitForExistence(timeout: 10))
        shot("icon-editor-photo", wait: 2)
        tap("profileIcon.removePhoto")
        shot("icon-editor-photo-removed")
        tap("profileIcon.cancel")  // 바꾼 것이 있으면 버릴지 묻는다
        XCTAssertTrue(app.buttons["버리기"].waitForExistence(timeout: 5))
        shot("icon-editor-discard", wait: 0.8)
        app.buttons["버리기"].tap()
        XCTAssertTrue(el("profileIcon.cancel").waitForNonExistence(timeout: 5))
    }

    func test4Describe() {
        launch()
        openProfiles()
        openDetail("work-dev")
        app.swipeUp()
        tap("profile.describe")
        let overwrite = el("profile.describe.overwrite")
        XCTAssertTrue(overwrite.waitForExistence(timeout: 10))
        shot("describe-confirm")
        overwrite.tap()
        XCTAssertTrue(el("profile.describe.progress").waitForExistence(timeout: 5))
        shot("describe-progress", wait: 1.5)
        XCTAssertTrue(el("profile.describe.progress").waitForNonExistence(timeout: 20))
        shot("describe-done", wait: 0.5)
        app.swipeDown()
        XCTAssertTrue(el("profile.notice").waitForExistence(timeout: 5))
        shot("describe-done-notice", wait: 0.5)
    }

    func test5AppChat() {
        launch()
        openProfiles()
        openDetail("side-notes")
        let toggle = app.switches["profile.appChat"].firstMatch
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        XCTAssertTrue(el("profile.appChat.restart").waitForExistence(timeout: 10))
        shot("app-chat-restart", wait: 0.8)
        back()
        app.swipeUp()
        openDetail("writing-dev")
        XCTAssertTrue(el("profile.appChat.guidance").waitForExistence(timeout: 10))
        shot("app-chat-standalone")
    }
}

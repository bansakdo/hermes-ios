// 구현 목적: M7 멈추기·대기열·첨부·사진 편집 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 샌드박스 서버(실DB 복사본)에서만 돌린다.
// 서버·토큰은 TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark),
// 업로드 실패 재현용 플래그 파일 폴더는 HERMES_SANDBOX_DIR(그 안의 fail_upload 파일이 있으면 샌드박스가 업로드를 500으로 돌려준다).
import XCTest

final class M7ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private var sandbox = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let token = env["HERMES_UITEST_TOKEN"], !token.isEmpty,
              let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.dir = dir
        self.suffix = suffix
        sandbox = env["HERMES_SANDBOX_DIR"] ?? ""
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
    }

    private func launch(draft: String? = nil) {
        if let draft { app.launchEnvironment["HERMES_UITEST_DRAFT"] = draft }
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
    }

    private func open(_ title: String) {
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "\(title) 대화가 없다")
        row.tap()
        XCTAssertTrue(app.buttons["chat.title"].waitForExistence(timeout: 10))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private var composerInput: XCUIElement { app.descendants(matching: .any).matching(identifier: "composer.input").firstMatch }

    // MARK: - 멈추기·대기열

    func testStopButton() {
        launch()
        open("M7 정지 버튼")
        XCTAssertTrue(app.buttons["composer.stop"].waitForExistence(timeout: 10))
        shot("stop-button")
    }

    func testStopped() {
        launch()
        open("M7 멈춘 뒤")
        let stop = app.buttons["composer.stop"]
        XCTAssertTrue(stop.waitForExistence(timeout: 10))
        stop.tap()
        XCTAssertTrue(app.staticTexts["답변 중단됨"].waitForExistence(timeout: 10))
        shot("stopped")
    }

    func testQueued() {
        launch()
        open("M7 대기")
        XCTAssertTrue(app.staticTexts["대기 중 · 답변 후 전송"].waitForExistence(timeout: 10))
        shot("queued")
    }

    // MARK: - 첨부

    func testAttachMenu() {
        launch()
        open("M7 미리보기")
        app.buttons["composer.attach"].tap()
        XCTAssertTrue(app.buttons["사진 보관함"].waitForExistence(timeout: 5))
        shot("attach-menu", wait: 1.0)
    }

    func testPreviewRow() {
        launch(draft: "photos:2,file")
        open("M7 미리보기")
        XCTAssertTrue(app.buttons["composer.attachment.photo"].firstMatch.waitForExistence(timeout: 10))
        shot("preview-row")
    }

    func testMarkup() {
        launch(draft: "photos:2,file")
        open("M7 미리보기")
        let photo = app.buttons["composer.attachment.photo"].firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 10))
        photo.tap()
        shot("markup", wait: 3.0)
    }

    func testSentAttachments() {
        launch()
        open("M7 보낸 첨부")
        XCTAssertTrue(app.images["message.photo"].firstMatch.waitForExistence(timeout: 10)
                      || app.buttons["message.photo"].firstMatch.waitForExistence(timeout: 5)
                      || app.descendants(matching: .any).matching(identifier: "message.photo").firstMatch.exists)
        shot("sent-attachments", wait: 2.5)
    }

    func testUploadFailed() throws {
        try XCTSkipIf(sandbox.isEmpty, "HERMES_SANDBOX_DIR 없음")
        let flag = URL(fileURLWithPath: sandbox).appendingPathComponent("fail_upload")
        FileManager.default.createFile(atPath: flag.path, contents: Data())
        defer { try? FileManager.default.removeItem(at: flag) }
        launch(draft: "photos:1,file")
        open("M7 업로드 실패")
        XCTAssertTrue(app.buttons["composer.attachment.photo"].firstMatch.waitForExistence(timeout: 10))
        let send = app.buttons["composer.send"]
        XCTAssertTrue(send.isEnabled)
        send.tap()
        XCTAssertTrue(app.staticTexts["전송 실패 · 다시 보내기"].waitForExistence(timeout: 20)
                      || app.buttons["전송 실패 · 다시 보내기"].waitForExistence(timeout: 5))
        shot("upload-failed", wait: 1.5)
    }
}

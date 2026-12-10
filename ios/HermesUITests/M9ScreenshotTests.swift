// 구현 목적: M9 답변 표시(도구 카드·변경 내역·생각 과정·마크다운·메시지 메뉴·읽기 막대·목록 미리보기) 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 샌드박스 서버(실DB 복사본)에서만 돈다.
// 서버·토큰은 TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M9ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let token = env["HERMES_UITEST_TOKEN"], !token.isEmpty,
              let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func openChat() {
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", "M9 답변 표시")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["message.assistant"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.0)
        // M11: 끝난 턴의 도구·생각 과정은 묶음으로 접힌다. 카드를 찍으려고 펼친다.
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        if group.exists, group.value as? String == "접힘" { group.tap() }
    }

    /// 화면에 보일 때까지 위로(아래로 끌어) 올린다.
    private func scrollUp(to element: XCUIElement, max: Int = 12) {
        var n = 0
        while !onScreen(element) && n < max { app.swipeDown(velocity: .fast); n += 1 }
    }

    private func scrollDown(to element: XCUIElement, max: Int = 12) {
        var n = 0
        while !onScreen(element) && n < max { app.swipeUp(velocity: .fast); n += 1 }
    }

    private func onScreen(_ e: XCUIElement) -> Bool {
        guard e.exists else { return false }
        let f = e.frame
        return f.minY > 120 && f.maxY < app.windows.firstMatch.frame.height - 250
    }

    private var toolRows: XCUIElementQuery { app.descendants(matching: .any).matching(identifier: "message.tool") }

    func testToolCards() {
        openChat()
        scrollUp(to: toolRows.firstMatch)
        // 마지막 카드가 가운데쯤 오게 조금 더 올린다.
        app.swipeDown(velocity: .slow)
        shot("tool-cards")
    }

    func testToolExpanded() {
        openChat()
        scrollUp(to: toolRows.firstMatch)
        app.swipeDown(velocity: .slow)
        let t = toolRows.element(boundBy: 0)
        XCTAssertTrue(t.waitForExistence(timeout: 5), toolRows.debugDescription)
        t.tap()
        shot("tool-expanded")
    }

    func testDiff() {
        openChat()
        scrollUp(to: toolRows.firstMatch)
        let p = toolRows.element(boundBy: 3)
        XCTAssertTrue(p.waitForExistence(timeout: 5))
        p.tap()
        Thread.sleep(forTimeInterval: 0.6)
        // 카드 윗부분이 위쪽 가장자리 근처에 오도록 조금만 끌어 올린다.
        let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
        let to = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.50))
        from.press(forDuration: 0.1, thenDragTo: to)
        shot("diff")
    }

    func testReasoning() {
        openChat()
        let toggle = app.buttons["message.reasoning.toggle"]
        scrollUp(to: toggle)
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        toggle.tap()
        shot("reasoning")
    }

    func testMarkdownTopAndCodeTable() {
        openChat()
        let toggle = app.buttons["message.reasoning.toggle"]
        scrollUp(to: toggle)
        shot("markdown")
        app.swipeUp(velocity: .slow)
        app.swipeUp(velocity: .slow)
        shot("code-table")
    }

    func testMessageMenu() {
        openChat()
        let a = app.descendants(matching: .any)["message.assistant"]
        a.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["소리 내어 읽기"].waitForExistence(timeout: 5))
        shot("message-menu", wait: 0.8)
    }

    func testReadAloudBar() {
        openChat()
        let a = app.descendants(matching: .any)["message.assistant"]
        a.press(forDuration: 1.2)
        let read = app.buttons["소리 내어 읽기"]
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        read.tap()
        XCTAssertTrue(app.descendants(matching: .any)["readAloud.bar"].waitForExistence(timeout: 5))
        shot("read-aloud-bar", wait: 0.8)
    }

    func testChatListPreviews() {
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.staticTexts["M9 미리보기 · 코드"].waitForExistence(timeout: 15))
        shot("chat-list-previews")
    }
}

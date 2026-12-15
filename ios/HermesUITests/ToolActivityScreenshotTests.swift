// 구현 목적: 대화 속 도구 활동 줄 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 도는 도구의 알약 줄, 도구 사이 `생각 중`,
// 중간 답 앞의 요약 줄 + 도는 줄, 끝난 답의 요약(회색), 실패·승인 대기가 있는 요약(warn), 펼친 목록, 목록 한 줄을 펼친 카드를 찍는다.
// 실제 게이트웨이가 아닌 가짜 서버에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR,
// 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class ToolActivityScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("activity-\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func open(_ title: String) {
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), title)
        row.tap()
    }

    func test1LiveTool() {
        open("도구 실행 중")
        let line = el("tool.activity")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertEqual(line.label, "config.yaml 읽는 중, 도구 3개")
        XCTAssertFalse(el("message.tool").exists, "도구 카드는 쌓이지 않는다")
        XCTAssertFalse(el("chat.typing").exists, "활동 줄은 하나")
        shot("1-live")
        line.tap()
        XCTAssertTrue(el("message.tool").waitForExistence(timeout: 5), "줄을 누르면 지금까지의 도구 목록")
        shot("1b-live-expanded")
    }

    func test2Thinking() {
        open("도구 사이 생각 중")
        let line = el("tool.activity")
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        XCTAssertTrue(line.label.hasPrefix("생각 중, 도구 2개"), line.label)
        shot("2-thinking")
    }

    func test3InterimThenLive() {
        open("중간 답 뒤 도구")
        XCTAssertTrue(el("tool.summary").waitForExistence(timeout: 10))
        XCTAssertEqual(el("tool.summary").label, "도구 2개")
        XCTAssertTrue(el("tool.activity").label.hasPrefix("명령 실행 중 · hermes mcp list"), el("tool.activity").label)
        shot("3-interim-live")
    }

    func test4Done() {
        open("끝난 답 도구 요약")
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        XCTAssertTrue(group.label.hasPrefix("도구 4개"), group.label)
        XCTAssertFalse(el("tool.activity").exists)
        shot("4-done")
    }

    func test5FailedExpandedAndRow() {
        open("실패 있는 도구 요약")
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 10))
        XCTAssertTrue(group.label.hasPrefix("도구 5개 · 실패 1 · 승인 대기 1"), group.label)
        shot("5-failed")
        group.tap()
        let rows = app.descendants(matching: .any).matching(identifier: "message.tool")
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(rows.count, 5)
        shot("6-expanded")
        let terminal = rows.matching(NSPredicate(format: "label CONTAINS %@", "명령 실행")).firstMatch
        terminal.tap()
        let card = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@ AND value == %@",
                                                                        "message.tool", "명령 실행", "펼침")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 5), "목록 한 줄을 누르면 카드가 펼쳐진다")
        shot("7-row-expanded")
        card.tap()  // 다시 한 줄로
        let row = rows.matching(NSPredicate(format: "label CONTAINS %@ AND value == %@", "명령 실행", "접힘")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.press(forDuration: 1.2)
        XCTAssertTrue(app.buttons["명령 복사"].waitForExistence(timeout: 5), "목록 한 줄에도 터미널 메뉴")
        shot("8-row-menu", wait: 0.8)
    }

    func test6StuckRunningToolInAnOlderTurn() {
        open("멈춘 턴의 도구")
        let summary = el("tool.summary")
        XCTAssertTrue(summary.waitForExistence(timeout: 10))
        XCTAssertEqual(summary.label, "도구 2개, 중단 1")
        XCTAssertFalse(el("tool.activity").exists, "앞 턴에 남은 running은 도는 줄이 아니다")
        summary.tap()
        shot("9-stuck")
    }
}

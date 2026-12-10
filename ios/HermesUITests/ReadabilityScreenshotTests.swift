// 구현 목적: 답변 가독성(턴 간격·줄 높이·흐린 도구 줄·출처 칩) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(시안 대화 `리포트 서버 따로 띄우기`)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class ReadabilityScreenshotTests: XCTestCase {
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

    func testChatReadability() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "리포트 서버 따로 띄우기")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()

        let sources = app.buttons.matching(identifier: "answer.source")
        XCTAssertTrue(sources.firstMatch.waitForExistence(timeout: 10))
        XCTAssertEqual(sources.count, 2)
        XCTAssertEqual(sources.element(boundBy: 0).label, "출처 1, github.com · repo")
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        XCTAssertTrue(group.exists)
        XCTAssertEqual(group.value as? String, "접힘")
        // 위첨자 번호는 읽지 않는다.
        let answer = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'message.assistant' AND label BEGINSWITH '네, 알겠습니다'")).firstMatch
        XCTAssertTrue(answer.exists)
        XCTAssertFalse(answer.label.contains("github.com"))
        shot("chat-answer-sources", wait: 1.5)

        // 앞 답변·새 질문·도구 줄이 함께 보이게 위로 조금 올린다.
        app.descendants(matching: .any)["chat.scroll"].firstMatch.swipeDown(velocity: .slow)  // 대화 목록(UICollectionView)
        shot("chat-turn-spacing", wait: 1.5)

        // 펼친 모습은 예전 그대로(상자 안 도구 카드).
        group.tap()
        XCTAssertEqual(group.value as? String, "펼침")
        shot("chat-tools-expanded", wait: 1.0)
    }
}

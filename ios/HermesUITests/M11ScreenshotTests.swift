// 구현 목적: M11 입력창·홈 입력 줄·새 대화 화면·표·사진 썸네일·도구 묶음 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 샌드박스 서버(실DB 복사본)에서만 돈다.
// 서버·토큰은 TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
// 샌드박스에는 대화 "M11 입력창"(끝난 대화), "M11 답변 중"(답변 중 표시)이 미리 들어 있어야 한다.
import XCTest

final class M11ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private var server = ""
    private var token = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let token = env["HERMES_UITEST_TOKEN"], !token.isEmpty,
              let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.server = server
        self.token = token
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
    }

    private func launch(draft: String? = nil) {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        if let draft { app.launchEnvironment["HERMES_UITEST_DRAFT"] = draft }
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func openChat(_ title: String) {
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), title)
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer.input"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.0)
    }

    private var input: XCUIElement { app.descendants(matching: .any)["composer.input"].firstMatch }

    private func type(_ text: String) {
        input.tap()
        input.typeText(text)
        Thread.sleep(forTimeInterval: 0.5)
    }

    /// new-chat부터 글이 있으면 오른쪽 원이 보내기 하나가 아니라 마이크 · 보내기 두 개다(composer-text).
    /// 답변 중 빈 입력창도 멈추기 하나가 아니라 마이크 · 멈추기다(composer-answering).
    func testComposerEmptyAndText() {
        launch()
        openChat("M11 입력창")
        shot("composer-empty")
        type("내일 오전 회의 자료 정리해줘")
        shot("composer-text")
    }

    func testComposerAnswering() {
        launch()
        openChat("M11 답변 중")
        shot("composer-answering")
        type("끝나면 메일로도 보내줘")
        shot("composer-answering-text")
    }

    /// 홈 입력 알약은 따로 시트를 띄우지 않고 채팅 탭의 새 대화 화면을 연다(new-chat).
    func testHomeAndNewChat() {
        launch()
        app.tabBars.buttons["홈"].tap()
        XCTAssertTrue(app.buttons["home.ask"].waitForExistence(timeout: 10))
        shot("home")
        app.buttons["home.ask"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["composer.input"].waitForExistence(timeout: 10))
        shot("new-chat")
    }

    func testPhotoThumbnailEdited() {
        launch(draft: "photos:2,edited")
        openChat("M11 입력창")
        XCTAssertTrue(app.descendants(matching: .any)["attachment.edited"].firstMatch.waitForExistence(timeout: 10))
        shot("composer-photo-edited")
    }

    private let gptTitle = "Gpt 6.1 sol이랑 6.2 sol 가격 차이 비교해줘"

    private func scrollUp(to element: XCUIElement, max: Int = 25) {
        var n = 0
        while !(element.exists && element.isHittable) && n < max { app.swipeDown(velocity: .fast); n += 1 }
    }

    func testTable() {
        launch()
        openChat(gptTitle)
        let cell = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "캐시된 입력")).firstMatch
        scrollUp(to: cell)
        XCTAssertTrue(cell.exists)
        app.swipeUp(velocity: .slow)
        shot("table")
        let astra = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Astra 캐시 입력")).firstMatch
        scrollUp(to: astra)
        XCTAssertTrue(astra.exists)
        shot("table-astra")
    }

    /// 머리 행 첫 칸 바탕이 둥글게 그려지던 표(사용자 제보 11/19). 머리 행 바탕은 칸 경계까지 꽉 찬 사각형이어야 한다.
    func testTableHeaderRow() {
        launch()
        openChat("오늘은 무슨날이야?")
        let cell = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "현재 포함된 버전")).firstMatch
        scrollUp(to: cell)
        XCTAssertTrue(cell.exists)
        shot("table-header")
    }

    /// 최종 답변이 나오기 시작하면 도구가 접히고 그다음 답이 보인다(샌드박스 sandbox_fu.py가 "M11 접기"에서 턴을 흉내 낸다:
    /// 도구 1.0–1.6초, 중간 답 2.2초, 도구 4.0–5.0초, 최종 답 7.0–13.0초 스트리밍, 13.5초 입력 중 끝).
    func testLiveFold() {
        launch()
        openChat("M11 접기")
        type("접기 확인")
        app.descendants(matching: .any)["composer.send"].firstMatch.tap()
        let start = Date()
        func shot(_ name: String, at seconds: TimeInterval) {
            Thread.sleep(forTimeInterval: max(0, seconds - Date().timeIntervalSince(start)))
            self.shot(name, wait: 0)
        }
        shot("fold-1-tool", at: 1.3)
        shot("fold-2-interim", at: 3.2)
        shot("fold-3-reopened", at: 4.5)
        shot("fold-4-answer-start", at: 7.15)
        shot("fold-5-streaming", at: 9.0)
        shot("fold-6-final", at: 15.0)
        let group = app.buttons.matching(identifier: "turn.activity").matching(NSPredicate(format: "label BEGINSWITH %@", "도구 2개")).firstMatch
        XCTAssertTrue(group.exists)
        XCTAssertEqual(group.value as? String, "접힘")
        XCTAssertFalse(app.descendants(matching: .any)["composer.stop"].exists)
    }

    func testToolGroup() {
        launch()
        openChat(gptTitle)
        // 도구가 가장 많은 묶음(14개)을 찍는다.
        let group = app.buttons.matching(identifier: "turn.activity").matching(NSPredicate(format: "label CONTAINS %@", "도구 14개")).firstMatch
        scrollUp(to: group)
        XCTAssertTrue(group.exists, app.debugDescription)
        XCTAssertEqual(group.value as? String, "접힘")
        shot("tool-group-collapsed")
        group.tap()
        shot("tool-group-expanded")
    }
}

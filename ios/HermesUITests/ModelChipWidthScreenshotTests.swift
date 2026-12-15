// 구현 목적: 새 대화 입력창 아래 줄의 프로필 칩 + 모델 칩, 기존 대화의 모델 칩이 화면 너비를 쓰는지 캡처하는 테스트
// (환경 변수가 없으면 건너뜀). 가짜 서버(TEST_RUNNER_HERMES_UITEST_SERVER)의 기본 모델 이름을 길게 두고 화면 크기별로 돌린다.
// 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(기기·화면 모드).
import XCTest

final class ModelChipWidthScreenshotTests: XCTestCase {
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
        XCTAssertTrue(tab("홈").waitForExistence(timeout: 15))
    }

    /// 탭 버튼. iPad는 탭 막대가 위쪽 막대로 바뀌어 tabBars에 없을 수 있어 버튼 전체에서 찾는다.
    private func tab(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// 새 대화: 자동(기본 프로필의 모델 목록) → 이름 있는 프로필. 두 칩이 입력창 안에서 겹치지 않는다.
    func test1NewChatChips() {
        launch()
        tab("홈").tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        let profile = el("chat.profileChip")
        let model = el("chat.newChatModelChip")
        XCTAssertTrue(model.waitForExistence(timeout: 10))
        shot("chip-auto")
        // 모델 칩은 프로필 칩 오른쪽(같은 줄)이나 그 아랫줄에 온다. 프로필 칩과 겹치지 않는다.
        XCTAssertTrue(profile.frame.maxX <= model.frame.minX + 1 || profile.frame.maxY <= model.frame.minY + 1,
                      "프로필 칩 \(profile.frame) · 모델 칩 \(model.frame)")
        profile.tap()
        let row = el("profileSheet.row.work")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        shot("chip-work")
        el("composer.input").typeText("안녕")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        shot("chip-work-text")
    }

    /// 기존 대화의 모델 칩(기본 프로필 목록).
    func test2ExistingChatChip() {
        launch()
        tab("채팅").tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        shot("chip-existing")
    }
}

// 구현 목적: 채팅 목록·보관함의 프로필 칩 줄 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(여러 프로필 대화 9개, 보관 3개)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class ChatProfileFilterScreenshotTests: XCTestCase {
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

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }
    private func chip(_ key: String, _ prefix: String = "conversations") -> XCUIElement { el("\(prefix).profileChip.\(key)") }

    private func launchToChats() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(chip("all").waitForExistence(timeout: 15))
    }

    func testProfileFilter() {
        launchToChats()
        XCTAssertTrue(chip("all").isSelected)
        XCTAssertEqual(chip("all").label, "전체 9개")
        XCTAssertEqual(chip("default").label, "기본 2개")
        XCTAssertEqual(chip("p:work-dev").label, "업무 개발 2개")
        XCTAssertEqual(chip("p:legacy-ops").label, "legacy-ops 1개")
        XCTAssertGreaterThanOrEqual(chip("all").frame.height.rounded(), 44)
        XCTAssertTrue(app.searchFields.firstMatch.exists)
        shot("chat-profile-filter-default", wait: 1.5)

        chip("p:work-dev").tap()
        XCTAssertTrue(chip("p:work-dev").isSelected)
        XCTAssertTrue(app.staticTexts["배포 지연 로그 분석"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["손절 규칙 점검"].exists)
        XCTAssertFalse(app.staticTexts["NAS 마운트 끊김"].exists)
        XCTAssertEqual(chip("all").label, "전체 9개")
        shot("chat-profile-filter-selected", wait: 1.0)

        // 기본 + 선택 모드: 전체 선택은 보이는 줄만.
        chip("default").tap()
        XCTAssertTrue(app.staticTexts["NAS 마운트 끊김"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["배포 지연 로그 분석"].exists)
        el("conversations.select").tap()
        el("conversations.selectAll").tap()
        XCTAssertTrue(app.navigationBars["2개 선택됨"].waitForExistence(timeout: 5))
        shot("chat-profile-filter-select-mode", wait: 1.0)
        el("conversations.selectDone").tap()

        // 마지막 선택은 다시 열어도 남는다.
        chip("p:writing-notes").tap()
        app.terminate()
        launchToChats()
        XCTAssertTrue(chip("p:writing-notes").isSelected)

        // 보관함: 자기 선택을 따로 기억한다.
        chip("all").tap()
        for _ in 0..<4 where !el("conversations.archived").isHittable { app.swipeUp() }
        el("conversations.archived").tap()
        XCTAssertTrue(chip("all", "archived").waitForExistence(timeout: 10))
        XCTAssertEqual(chip("all", "archived").label, "전체 3개")
        XCTAssertEqual(chip("default", "archived").label, "기본 1개")
        chip("all", "archived").tap()
        XCTAssertTrue(chip("all", "archived").isSelected)
        chip("p:research-dev", "archived").tap()
        XCTAssertTrue(app.staticTexts["옛 백테스트"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["지난달 NAS 점검"].exists)
        shot("chat-profile-filter-archived", wait: 1.0)
    }
}

// 구현 목적: M15 프로필 기억 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀): 두 섹션(하나는 꺼짐)·편집 시트·한도 근접/초과·승인 대기 시트.
// 실제 게이트웨이가 아닌 가짜 서버에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX.
import XCTest

final class M15MemoryScreenshotTests: XCTestCase {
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

    private func tap(_ id: String) {
        let e = el(id)
        XCTAssertTrue(e.waitForExistence(timeout: 10), id)
        e.tap()
    }

    func testMemoryScreens() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        tap("profiles.row.work-dev")
        XCTAssertTrue(el("profile.memory").waitForExistence(timeout: 10))
        shot("detail-memory-row")
        tap("profile.memory")
        XCTAssertTrue(el("memory.section.user").waitForExistence(timeout: 10))
        shot("memory-top", wait: 1.5)
        app.swipeUp()
        shot("memory-bottom")
        app.swipeDown()
        // 승인 대기 시트
        tap("memory.pending")
        XCTAssertTrue(el("memory.pending.close").waitForExistence(timeout: 5))
        shot("pending-sheet", wait: 1.5)
        tap("memory.pending.close")
        // 편집 시트(수정)
        tap("memory.entry.user.0")
        XCTAssertTrue(el("memory.editor.text").waitForExistence(timeout: 5))
        shot("editor-edit", wait: 1.5)
        app.buttons["memory.editor.cancel"].tap()
        // 추가 시트: 한도 근접 → 초과
        tap("memory.add.user")
        let text = el("memory.editor.text")
        XCTAssertTrue(text.waitForExistence(timeout: 5))
        text.tap()
        text.typeText(String(repeating: "가나다라마바사아자차", count: 120))
        shot("editor-near-limit", wait: 1.0)
        text.typeText(String(repeating: "카타파하", count: 40))
        shot("editor-over-limit", wait: 1.0)
        XCTAssertFalse(app.buttons["memory.editor.save"].isEnabled)
        app.buttons["memory.editor.cancel"].tap()
        // 삭제 확인(user: 범위 두 버튼)
        el("memory.entry.user.1").swipeLeft()
        shot("swipe-delete", wait: 1.0)
        app.buttons["삭제"].firstMatch.tap()
        shot("delete-confirm", wait: 1.0)
    }
}

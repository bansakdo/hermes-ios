// 구현 목적: M6 대화 관리 화면(고정·스와이프·메뉴·알림·검색·보관함·제목 편집) 캡처 전용 테스트. 상태를 바꾸는 동작은 누르지 않는다.
// 서버·토큰은 TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN 환경 변수로만 받고, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M6ScreenshotTests: XCTestCase {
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
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(rows.firstMatch.waitForExistence(timeout: 15))
    }

    private var rows: XCUIElementQuery { app.staticTexts.matching(identifier: "conversation.title") }

    private func shot(_ name: String, wait: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    func testList() { shot("list", wait: 2.5) }

    func testSwipeLeft() {
        rows.element(boundBy: 3).swipeLeft(velocity: .slow)
        shot("swipe-left")
    }

    func testSwipeRight() {
        rows.element(boundBy: 3).swipeRight(velocity: .slow)
        shot("swipe-right")
    }

    func testContextMenu() {
        rows.element(boundBy: 3).press(forDuration: 1.2)
        shot("context-menu")
    }

    func testRenameAlert() {
        rows.element(boundBy: 3).press(forDuration: 1.2)
        app.buttons["이름 바꾸기"].firstMatch.tap()
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 5))
        shot("rename-alert")
        app.alerts.buttons["취소"].tap()
    }

    func testDeleteConfirm() {
        rows.element(boundBy: 3).press(forDuration: 1.2)
        app.buttons["삭제"].firstMatch.tap()
        XCTAssertTrue(app.staticTexts["이 대화를 삭제할까요?"].waitForExistence(timeout: 5))
        shot("delete-confirm")
        let cancel = app.descendants(matching: .any).matching(NSPredicate(format: "label == '취소'")).firstMatch
        if cancel.exists { cancel.tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap() }
    }

    func testSearch() {
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == '대화 검색' OR placeholderValue == '대화 검색'")).firstMatch
        _ = field.waitForExistence(timeout: 5)
        shot("search-field")
        XCTAssertTrue(field.exists)
        field.tap()
        field.typeText("Hermes")
        _ = app.descendants(matching: .any).matching(identifier: "search.message").firstMatch.waitForExistence(timeout: 8)
        shot("search")
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "search.message").firstMatch.exists)
        app.descendants(matching: .any).matching(identifier: "search.message").firstMatch.tap()
        shot("search-jump", wait: 1.0)
    }

    func testArchive() {
        let archived = app.descendants(matching: .any).matching(identifier: "conversations.archived").firstMatch
        for _ in 0..<4 where !archived.isHittable { app.swipeUp() }
        archived.tap()
        XCTAssertTrue(app.navigationBars["보관함"].waitForExistence(timeout: 5))
        shot("archive", wait: 2.5)
    }

    func testTitleEdit() {
        rows.element(boundBy: 3).tap()
        let title = app.buttons["chat.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        shot("chat", wait: 2.0)
        title.tap()
        shot("title-edit", wait: 1.0)
    }

    func testMoreMenu() {
        rows.element(boundBy: 3).tap()
        let more = app.buttons["chat.moreMenu"]
        XCTAssertTrue(more.waitForExistence(timeout: 10))
        more.tap()
        shot("more-menu", wait: 1.0)
    }

    // MARK: - 다중 선택

    private func enterSelectMode() {
        let select = app.buttons["conversations.select"]
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        select.tap()
        XCTAssertTrue(app.buttons["conversations.selectDone"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.tabBars.firstMatch.exists || app.tabBars.buttons["채팅"].isHittable, "선택 중에는 탭 바가 숨겨져야 한다")
    }

    private func exitSelectMode() {
        app.buttons["conversations.selectDone"].tap()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 5), "완료 뒤 탭 바가 돌아와야 한다")
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == '대화 검색' OR placeholderValue == '대화 검색'")).firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 5), "완료 뒤 검색창이 돌아와야 한다")
    }

    func testSelectMode() {
        enterSelectMode()
        for i in 3..<6 { rows.element(boundBy: i).tap() }
        XCTAssertTrue(app.navigationBars.staticTexts["3개 선택됨"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["selection.delete"].isEnabled)
        shot("select-mode")
        exitSelectMode()
        shot("select-exit", wait: 1.0)
    }

    func testSelectPinLabel() {
        enterSelectMode()
        for i in 0..<3 { rows.element(boundBy: i).tap() }
        XCTAssertTrue(app.buttons["selection.pin"].label.contains("고정 해제"))
        shot("select-pin-label")
        app.buttons["conversations.selectDone"].tap()
    }

    func testBulkDeleteSheet() {
        enterSelectMode()
        for i in 3..<6 { rows.element(boundBy: i).tap() }
        app.buttons["selection.delete"].tap()
        XCTAssertTrue(app.staticTexts["대화 3개를 삭제할까요?"].waitForExistence(timeout: 5))
        shot("bulk-delete-sheet")
        app.buttons["conversation.deleteCancel"].tap()
        XCTAssertTrue(app.buttons["selection.delete"].waitForExistence(timeout: 5), "취소하면 선택 모드로 돌아와야 한다")
        app.buttons["conversations.selectDone"].tap()
    }
}

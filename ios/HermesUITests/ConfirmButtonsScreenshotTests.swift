// 구현 목적: ✓/✕ 확인·취소 아이콘 버튼 캡처 전용 테스트(환경 변수가 없으면 건너뜀): 채팅 제목 편집과 기억 편집 시트.
import XCTest

final class ConfirmButtonsScreenshotTests: XCTestCase {
    func testConfirmButtons() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        func shot(_ name: String) {
            Thread.sleep(forTimeInterval: 1.2)
            let data = XCUIScreen.main.screenshot().pngRepresentation
            try? data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png"))
        }
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        // iPhone Duo는 탭 바가 옆 레일이라 tabBars가 없다. 버튼 이름으로 찾는다.
        func tab(_ name: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch }
        XCTAssertTrue(tab("채팅").waitForExistence(timeout: 15))
        tab("채팅").tap()
        let row = app.descendants(matching: .any).matching(identifier: "conversation.row").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let title = app.buttons["chat.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        title.tap()
        XCTAssertTrue(app.buttons["chat.titleDone"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["chat.titleCancel"].exists)
        shot("title-edit")
        app.buttons["chat.titleCancel"].tap()
        XCTAssertTrue(app.buttons["chat.title"].waitForExistence(timeout: 5))
        tab("설정").tap()
        let profiles = app.descendants(matching: .any)["settings.profiles"].firstMatch
        XCTAssertTrue(profiles.waitForExistence(timeout: 10)); profiles.tap()
        let prof = app.descendants(matching: .any)["profiles.row.work-dev"].firstMatch
        XCTAssertTrue(prof.waitForExistence(timeout: 10)); prof.tap()
        let mem = app.descendants(matching: .any)["profile.memory"].firstMatch
        XCTAssertTrue(mem.waitForExistence(timeout: 10)); mem.tap()
        let entry = app.descendants(matching: .any)["memory.entry.user.0"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10)); entry.tap()
        XCTAssertTrue(app.descendants(matching: .any)["memory.editor.save"].firstMatch.waitForExistence(timeout: 5))
        shot("sheet-editor")
    }
}

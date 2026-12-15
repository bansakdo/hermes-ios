// 구현 목적: 메시지 길게 누르기 메뉴(복사·텍스트 선택)와 텍스트 선택 시트 확인·캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(`복사 테스트` 대화: 내 질문 하나 + 마크다운 답 하나)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class MessageCopyScreenshotTests: XCTestCase {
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
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "복사 테스트")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("copy-\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// 길게 누르기 메뉴의 항목(식별자는 SF Symbol 이름). 코드 블록의 `복사` 버튼(code.copy)과 섞이지 않게 아이콘으로 찾는다.
    private func menu(_ label: String, _ icon: String) -> XCUIElement {
        app.buttons.matching(NSPredicate(format: "identifier == %@ AND label == %@", icon, label)).firstMatch
    }

    func test1AssistantMenuAndSelectionSheet() {
        let answer = el("message.assistant")
        XCTAssertTrue(answer.waitForExistence(timeout: 10))
        answer.press(forDuration: 1.2)
        XCTAssertTrue(menu("복사", "doc.on.doc").waitForExistence(timeout: 5), "답 길게 누르기: 복사")
        XCTAssertTrue(menu("텍스트 선택", "selection.pin.in.out").exists, "답 길게 누르기: 텍스트 선택")
        XCTAssertTrue(menu("소리 내어 읽기", "speaker.wave.2").exists)
        XCTAssertTrue(menu("공유", "square.and.arrow.up").exists)
        shot("1-assistant-menu", wait: 0.8)
        menu("텍스트 선택", "selection.pin.in.out").tap()
        let text = el("message.selectableText")
        XCTAssertTrue(text.waitForExistence(timeout: 5), "텍스트 선택 시트")
        XCTAssertTrue(el("message.selectClose").exists)
        shot("3-assistant-sheet")
        el("message.selectClose").tap()
        XCTAssertTrue(text.waitForNonExistence(timeout: 5))
    }

    func test2UserMenuAndSelectionSheet() {
        let question = el("message.user")
        XCTAssertTrue(question.waitForExistence(timeout: 10))
        question.press(forDuration: 1.2)
        XCTAssertTrue(menu("복사", "doc.on.doc").waitForExistence(timeout: 5), "질문 길게 누르기: 복사")
        XCTAssertTrue(menu("텍스트 선택", "selection.pin.in.out").exists, "질문 길게 누르기: 텍스트 선택")
        XCTAssertFalse(menu("소리 내어 읽기", "speaker.wave.2").exists, "질문에는 읽기 없음")
        shot("2-user-menu", wait: 0.8)
        menu("텍스트 선택", "selection.pin.in.out").tap()
        let text = el("message.selectableText")
        XCTAssertTrue(text.waitForExistence(timeout: 5), "텍스트 선택 시트")
        shot("4-user-sheet")
    }

    func test3CopyShowsToast() {
        let question = el("message.user")
        XCTAssertTrue(question.waitForExistence(timeout: 10))
        question.press(forDuration: 1.2)
        XCTAssertTrue(menu("복사", "doc.on.doc").waitForExistence(timeout: 5))
        menu("복사", "doc.on.doc").tap()
        // 알림은 2초만 보인다: 메뉴가 닫히는 애니메이션을 기다린 뒤 한 번만 본다.
        let notice = app.staticTexts.matching(NSPredicate(format: "identifier == %@ AND label == %@", "chat.focusNotice", "복사됨"))
        XCTAssertGreaterThan(notice.count, 0, "복사 뒤 `복사됨` 알림")
    }
}

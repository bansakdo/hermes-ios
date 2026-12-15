// 구현 목적: 입력창에 사진 붙여넣기(길게 누르기 메뉴의 `붙여넣기`) 확인·캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR,
// 접미사는 HERMES_SHOT_SUFFIX(light|dark). 붙여넣기 내용은 테스트 쪽에서 시스템 붙여넣기 보드에 넣는다(시뮬레이터에서 앱과 같은 보드).
import UIKit
import UniformTypeIdentifiers
import XCTest

final class ComposerPasteScreenshotTests: XCTestCase {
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
        XCTAssertTrue(app.tabBars.buttons["홈"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("paste-\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func photo(_ color: UIColor) -> Data {
        UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).image { ctx in
            color.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            UIColor.white.setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 300, y: 150, width: 300, height: 300))
        }.pngData()!
    }

    private func openNewChat() -> XCUIElement {
        app.tabBars.buttons["홈"].tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        let input = el("composer.input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        return input
    }

    /// 입력칸을 눌러 편집 메뉴를 띄우고 `붙여넣기`를 누른다(사용자가 고른 붙여넣기라 허용 알림이 없다).
    private func paste(into input: XCUIElement) {
        if !app.keyboards.firstMatch.exists { input.tap() }
        let item = app.menuItems["붙여넣기"]
        for _ in 0..<3 where !item.exists {
            input.tap()
            if item.waitForExistence(timeout: 2) { break }
            input.press(forDuration: 1.0)
            if item.waitForExistence(timeout: 2) { break }
        }
        XCTAssertTrue(item.waitForExistence(timeout: 3), "이미지만 있어도 `붙여넣기`가 보인다")
        shot("0-menu", wait: 0.4)
        item.tap()
    }

    func test1PasteImageInNewChat() {
        let input = openNewChat()
        UIPasteboard.general.items = [[UTType.png.identifier: photo(.systemTeal)]]
        paste(into: input)
        let thumb = el("composer.attachment.photo")
        XCTAssertTrue(thumb.waitForExistence(timeout: 10), "붙여넣은 사진이 첨부 썸네일로")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "composer.attachment.photo").count, 1)
        shot("1-newchat-image")
    }

    func test2TextStillPastesAndImageWinsInMixedItem() {
        let input = openNewChat()
        UIPasteboard.general.string = "붙여넣은 글"
        paste(into: input)
        XCTAssertTrue(app.textViews["composer.input"].waitForExistence(timeout: 3) || input.exists)
        let typed = NSPredicate(format: "value CONTAINS %@", "붙여넣은 글")
        expectation(for: typed, evaluatedWith: el("composer.input"))
        waitForExpectations(timeout: 5)
        XCTAssertFalse(el("composer.attachment.photo").exists, "글만 있으면 첨부 없음")
        // 사파리 `이미지 복사`처럼 한 항목에 이미지와 웹 주소가 함께 있으면 이미지만 첨부(주소는 판단에 쓰지 않는다). 글 칸은 그대로.
        UIPasteboard.general.items = [[UTType.png.identifier: photo(.systemOrange),
                                       UTType.url.identifier: URL(string: "https://example.com/a.png")!]]
        paste(into: input)
        XCTAssertTrue(el("composer.attachment.photo").waitForExistence(timeout: 10))
        let value = el("composer.input").value as? String ?? ""
        XCTAssertFalse(value.contains("example.com"), "이미지 항목의 글 표현은 넣지 않는다")
        shot("2-text-and-image")
    }

    func test3PasteImageInExistingChat() {
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 5))
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").firstMatch
        if !row.waitForExistence(timeout: 15) { shot("debug-list", wait: 0) }
        XCTAssertTrue(row.exists, "대화 목록")
        row.tap()
        let input = el("composer.input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        UIPasteboard.general.items = [[UTType.png.identifier: photo(.systemPurple)], [UTType.png.identifier: photo(.systemPink)]]
        paste(into: input)
        let thumbs = app.descendants(matching: .any).matching(identifier: "composer.attachment.photo")
        let two = NSPredicate(format: "count == 2")
        expectation(for: two, evaluatedWith: thumbs)
        waitForExpectations(timeout: 10)
        shot("3-existing-two-images")
    }
}

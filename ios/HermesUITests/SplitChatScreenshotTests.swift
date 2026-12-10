// 구현 목적: 넓은 화면 두 칸 채팅(아이패드) 캡처와 한 칸 회귀(아이폰, Duo 바깥 화면) 확인 전용 테스트(환경 변수가 없으면 건너뜀).
// 가짜 서버(127.0.0.1)에서만 돈다: `앱 출시 일정 정리` 대화(긴 답 포함)와 대화 몇 개가 있다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 TEST_RUNNER_HERMES_SHOT_DIR, 파일 이름 앞부분은 TEST_RUNNER_HERMES_SHOT_PREFIX
// (ipad면 가로 빈 상태·가로 고름·세로를 찍고, duo면 바깥 화면 한 칸의 목록·대화, 그 밖에는 고른 화면 하나). 두 칸인지(빈 상태가 보이는지)는 split-<prefix>.txt에 남긴다.
import XCTest

final class SplitChatScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var prefix = ""
    private var server = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let prefix = env["HERMES_SHOT_PREFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.server = server
        self.dir = dir
        self.prefix = prefix
        continueAfterFailure = false
    }

    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        super.tearDown()
    }

    private func launch() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
    }

    private func shot(_ name: String, wait: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")))
    }

    private func note(_ text: String) {
        try? text.write(to: URL(fileURLWithPath: dir).appendingPathComponent("split-\(prefix).txt"), atomically: true, encoding: .utf8)
    }

    /// 탭 막대(아이폰 아래, 아이패드 위 떠 있는 막대, Duo 옆 레일)의 채팅 탭.
    private func openChatTab() {
        let tabBarButton = app.tabBars.buttons["채팅"].firstMatch
        if tabBarButton.waitForExistence(timeout: 15) {
            tabBarButton.tap()
        } else {
            let button = app.buttons["채팅"].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "채팅 탭")
            button.tap()
        }
    }

    private func row(_ title: String) -> XCUIElement {
        app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func testSplitChatScreens() {
        if prefix == "ipad" || prefix == "iphone" { XCUIDevice.shared.orientation = .landscapeLeft }  // 아이폰은 가로로 들고 실행
        launch()
        openChatTab()
        XCTAssertTrue(row("앱 출시 일정 정리").waitForExistence(timeout: 15))
        switch prefix {
        case "ipad": ipadScreens()
        case "duo": duoScreens()
        default: phoneScreens()
        }
    }

    /// 아이패드: 가로 빈 상태 → 고름 → 세로로 회전 → 창을 좁혀 한 칸(적던 글 유지).
    private func ipadScreens() {
        let split = el("chatSplit.empty").waitForExistence(timeout: 3)
        note(split ? "regular(두 칸)" : "compact(한 칸)")
        XCTAssertTrue(split, "아이패드 가로는 두 칸")
        shot("ipad-landscape-empty")
        row("앱 출시 일정 정리").tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        XCTAssertTrue(row("서버 점검").exists, "두 칸이면 대화를 열어도 목록이 보인다")
        shot("ipad-landscape-selected", wait: 2)
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertTrue(el("composer.input").exists, "회전 뒤에도 고른 대화 그대로")
        shot("ipad-portrait", wait: 1.5)
        narrowWindow()
    }

    /// iPhone Duo 시뮬레이터 = Duo 바깥(접은) 화면(466×678, 오른쪽 옆 레일): 보통 아이폰처럼 한 칸. 목록 → 대화(레일에 `<`와 ···) →
    /// 뒤로 → 목록. 두 칸(떠 있는 목록·`채팅 목록` 원)이 아니어야 한다. 안쪽 화면 배치는 ChatListResizeScreenshotTests가 본다.
    private func duoScreens() {
        let overlay = el("chatList.overlay").exists || el("chatSplit.empty").exists
        note(overlay ? "duo: 두 칸(예상 밖)" : "duo-outer: 한 칸")
        XCTAssertFalse(overlay, "바깥 화면은 한 칸")
        shot("duo-outer-list")
        row("앱 출시 일정 정리").tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(el("chat.listButton").exists, "한 칸에는 `채팅 목록` 원이 없다")
        let more = el("chat.moreMenu")
        let back = app.buttons["BackButton"].exists ? app.buttons["BackButton"].firstMatch : app.navigationBars.buttons.element(boundBy: 0)
        XCTAssertTrue(more.exists, "··· 메뉴")
        XCTAssertTrue(back.exists, "뒤로 버튼")
        try? "more=\(more.frame) back=\(back.frame) window=\(app.windows.firstMatch.frame)".write(
            to: URL(fileURLWithPath: dir).appendingPathComponent("duo-outer-frames.txt"), atomically: true, encoding: .utf8)
        shot("duo-outer-chat", wait: 1.5)
        back.tap()
        XCTAssertTrue(row("서버 점검").waitForExistence(timeout: 5), "뒤로 가면 목록")
        XCTAssertFalse(el("composer.input").exists, "목록 화면")
    }

    /// 보통 아이폰: 한 칸 그대로, 기기를 돌려도 세로. 가로로 들고 실행해도 세로로 뜬다(Info.plist 세로만).
    private func phoneScreens() {
        let launchFrame = app.windows.firstMatch.frame
        XCTAssertLessThan(launchFrame.width, launchFrame.height, "가로로 들고 실행해도 세로(\(launchFrame.size))")
        note(el("chatSplit.empty").exists || el("chatList.overlay").exists ? "두 칸(예상 밖)" : "compact(한 칸)")
        row("앱 출시 일정 정리").tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        shot(prefix, wait: 2)
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        let frame = app.windows.firstMatch.frame
        XCTAssertLessThan(frame.width, frame.height, "보통 아이폰은 세로만(\(frame.size))")
    }

    /// iPadOS 창 모드: 오른쪽 아래 크기 손잡이를 끌어 창을 좁힌다(화면 분할 좁은 쪽과 같은 compact 폭). 한 칸이 되면 목록 위에
    /// 고른 대화가 열린 상태여야 한다. 손잡이가 없으면(전체 화면 모드) 기록만 남긴다.
    private func narrowWindow() {
        // 적던 글이 폭 변경(두 칸 → 한 칸, 화면을 새로 만든다) 뒤에도 남는지 본다.
        let input = app.descendants(matching: .any)["composer.input"].firstMatch
        input.tap()
        input.typeText("초안 유지")
        // 키보드가 창 손잡이를 가리면 끌기가 홈 제스처가 된다: 아이패드 키보드의 `키보드 가리기` 키로 내린다.
        let hide = app.keyboards.buttons["키보드 가리기"].firstMatch
        if hide.exists { hide.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap() }
        Thread.sleep(forTimeInterval: 1)
        let window = app.windows.firstMatch
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(CGVector(dx: -6, dy: -6))
        let target = window.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0)).withOffset(CGVector(dx: 380, dy: 900))
        corner.press(forDuration: 0.6, thenDragTo: target)
        Thread.sleep(forTimeInterval: 2)
        let width = app.windows.firstMatch.frame.width
        let split = app.descendants(matching: .any)["chatSplit.empty"].firstMatch.exists || row("서버 점검").isHittable
        try? "narrow width=\(width) list-visible=\(split)".write(to: URL(fileURLWithPath: dir).appendingPathComponent("split-narrow.txt"),
                                                               atomically: true, encoding: .utf8)
        shot("ipad-split-narrow", wait: 1)
        let kept = app.descendants(matching: .any)["composer.input"].firstMatch
        XCTAssertTrue(kept.waitForExistence(timeout: 5))
        XCTAssertEqual(kept.value as? String, "초안 유지", "한 칸으로 바뀌어도 적던 글이 남는다")
        XCTAssertTrue((300..<600).contains(width), "창이 compact 폭으로 줄었다(\(width))")
        XCTAssertFalse(row("서버 점검").exists && row("서버 점검").isHittable, "한 칸: 목록 위에 대화가 열려 있다")
    }
}

// 구현 목적: 홈 입력 알약이 여는 새 대화 화면(이어서 하기 목록·키보드·마이크와 보내기)과 기존 대화 입력창 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(최근 대화 여러 개)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER,
// 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
// test4는 빈 입력창의 음성 통화 자리(M14부터 켜짐)를 보인다.
import XCTest

final class NewChatScreenshotTests: XCTestCase {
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

    private func launch(largeText: Bool = false) {
        app = XCUIApplication()
        // 접근성 큰 글씨 AX3(설정의 가장 큰 단계 쪽). 좁은 화면(375pt)에서 칩이 잘리는지 본다.
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] }
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["홈"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func openNewChatFromHome() {
        app.tabBars.buttons["홈"].tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
    }

    func test1HomePillOpensNewChatWithRecents() {
        launch()
        openNewChatFromHome()
        XCTAssertTrue(app.navigationBars["새 대화"].waitForExistence(timeout: 5), "제목 `새 대화`")
        XCTAssertTrue(app.navigationBars.buttons.firstMatch.exists, "뒤로 버튼")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "키보드가 바로 열린다")
        XCTAssertTrue(el("newchat.recents").waitForExistence(timeout: 10))
        XCTAssertTrue(el("newchat.hint").exists)
        XCTAssertEqual(el("newchat.hint").label, "새로 물어보거나 위 대화를 눌러 이어서 하기")
        let rows = app.buttons.matching(identifier: "newchat.recent")
        XCTAssertGreaterThanOrEqual(rows.count, 1)
        XCTAssertLessThanOrEqual(rows.count, 3)
        // 목록이 입력창 위에 온전히 보인다.
        XCTAssertLessThanOrEqual(rows.element(boundBy: rows.count - 1).frame.maxY, el("composer.input").frame.minY)
        XCTAssertTrue(app.buttons["composer.mic"].exists, "빈 입력창: 마이크")
        XCTAssertFalse(app.buttons["composer.send"].exists)
        XCTAssertTrue(app.buttons["composer.voiceCall"].exists, "빈 입력창: 보내기 자리에 음성 통화")
        shot("new-chat-empty")
        el("composer.input").typeText("한 명의 생존자를 찾는 이야기 추천해 줘")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composer.mic"].exists, "글이 있어도 마이크가 남는다")
        XCTAssertEqual(app.buttons["composer.mic"].label, "받아쓰기")
        XCTAssertEqual(app.buttons["composer.send"].label, "보내기")
        XCTAssertLessThan(app.buttons["composer.mic"].frame.maxX, app.buttons["composer.send"].frame.minX + 1, "마이크 · 보내기 순")
        XCTAssertFalse(app.buttons["composer.voiceCall"].exists, "글이 있으면 보내기")
        XCTAssertTrue(el("newchat.recents").exists, "보내기 전까지 목록이 남는다")
        shot("new-chat-text")
        // 홈에서 열었으니 뒤로 가면 홈 탭(채팅 탭에는 아무것도 남지 않는다).
        app.navigationBars["새 대화"].buttons.firstMatch.tap()
        XCTAssertTrue(el("home.greeting").waitForExistence(timeout: 5), "뒤로 → 홈")
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(app.navigationBars["채팅"].waitForExistence(timeout: 5), "채팅 탭은 목록")
    }

    /// 열어 둔 대화에 적던 답장은 홈 알약으로 새 대화를 열었다가 뒤로(홈) 간 뒤 채팅 탭에 가면 그대로 남는다(채팅 탭 스택을 버리지 않는다).
    func test6PillKeepsOpenConversationDraft() {
        launch()
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "NAS 마운트 끊김")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let input = el("composer.input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("적던 답장")
        // 키보드가 탭 막대를 덮고 있으니 내린 뒤 홈으로 간다.
        let bubble = el("message.user")
        XCTAssertTrue(bubble.exists)
        bubble.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)),
                   withVelocity: .slow, thenHoldForDuration: 0.1)
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5))
        openNewChatFromHome()
        XCTAssertTrue(app.navigationBars["새 대화"].waitForExistence(timeout: 5))
        app.navigationBars["새 대화"].buttons.firstMatch.tap()
        XCTAssertTrue(el("home.greeting").waitForExistence(timeout: 5), "뒤로 → 홈")
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(el("chat.title").waitForExistence(timeout: 5), "채팅 탭에는 열어 둔 대화")
        XCTAssertEqual(el("composer.input").value as? String, "적던 답장")
    }

    func test2RecentRowOpensConversationAndKeepsDraft() {
        launch()
        openNewChatFromHome()
        XCTAssertTrue(el("newchat.recents").waitForExistence(timeout: 10))
        el("composer.input").typeText("적던 글")
        app.buttons.matching(identifier: "newchat.recent").firstMatch.tap()
        XCTAssertTrue(el("chat.title").waitForExistence(timeout: 10), "그 대화가 열린다")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["새 대화"].waitForExistence(timeout: 5))
        XCTAssertEqual(el("composer.input").value as? String, "적던 글", "뒤로 가면 적던 글이 그대로")
    }

    func test3ExistingChatComposerWithText() {
        launch()
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "배포 지연 로그 분석")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let input = el("composer.input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        XCTAssertFalse(el("newchat.recents").exists, "기존 대화에는 목록이 없다")
        input.tap()
        input.typeText("아침 배포 로그도 같이 봐 줘")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composer.mic"].exists)
        shot("chat-composer-text")
    }

    func test4VoiceCallSlot() {
        launch()
        openNewChatFromHome()
        XCTAssertTrue(el("newchat.recents").waitForExistence(timeout: 10))
        let call = app.buttons["composer.voiceCall"]
        XCTAssertTrue(call.waitForExistence(timeout: 5), "빈 입력창: 마이크 · 음성 통화")
        XCTAssertEqual(call.label, "음성 통화")
        XCTAssertTrue(app.buttons["composer.mic"].exists)
        XCTAssertLessThan(app.buttons["composer.mic"].frame.maxX, call.frame.minX + 1)
        shot("new-chat-voice-call")
        el("composer.input").typeText("안녕")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5), "글이 생기면 그 자리는 보내기")
        XCTAssertFalse(call.exists)
    }

    /// 큰 글씨(AX3)에서 새 대화(긴 프로필 이름 + 글)와 답변 중 대화(모델 칩 + 글: 멈추기·마이크·보내기)의 아래 줄.
    func test5LargeTextComposer() {
        launch(largeText: true)
        openNewChatFromHome()
        el("composer.input").typeText("한 명의 생존자를 찾는 이야기 추천해 줘")
        el("chat.profileChip").tap()
        let row = el("profileSheet.row.research-dev")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composer.mic"].exists)
        shot("large-new-chat-text")
        app.navigationBars["새 대화"].buttons.firstMatch.tap()  // 홈에서 연 새 대화: 뒤로 → 홈, 채팅 탭은 목록
        XCTAssertTrue(app.descendants(matching: .any)["home.greeting"].waitForExistence(timeout: 5))
        app.tabBars.buttons["채팅"].tap()
        let chat = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "11월 자막 정리")).firstMatch
        XCTAssertTrue(chat.waitForExistence(timeout: 15))
        chat.tap()
        let input = el("composer.input")
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("끝나면 알려 줘")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        shot("large-chat-answering-text")
    }

    /// 긴 글(15줄): 글 칸이 예전 6줄 높이보다 커지고, 화면 밖으로 나가지 않으며, (목록 숨김은 캡처로 확인).
    func test7ComposerGrowsWithLongText() {
        launch()
        openNewChatFromHome()
        let input = el("composer.input")
        input.typeText("한 줄")
        let oneLine = input.frame.height
        input.typeText(String(repeating: "\n한 줄", count: 5))
        let sixLines = input.frame.height
        XCTAssertGreaterThan(sixLines, oneLine)
        input.typeText(String(repeating: "\n한 줄", count: 9))
        shot("new-chat-long-text")
        XCTAssertGreaterThan(input.frame.height, sixLines + 20, "6줄 높이를 넘어 자란다")
        let screen = app.windows.firstMatch.frame
        let nav = app.navigationBars["새 대화"].frame
        XCTAssertGreaterThanOrEqual(input.frame.minY, nav.maxY, "내비게이션 바 아래")
        XCTAssertLessThanOrEqual(app.buttons["composer.send"].frame.maxY, screen.maxY)
        XCTAssertTrue(app.buttons["composer.send"].isHittable)
        XCTAssertTrue(app.buttons["composer.mic"].exists)
    }
}


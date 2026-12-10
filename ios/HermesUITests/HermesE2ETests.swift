// 구현 목적: 맥에서 돌고 있는 실제 Hermes 플러그인을 상대로 앱을 끝까지 눌러 보는 종단 확인(M1 Task 8).
// 토큰은 테스트 실행 환경(TEST_RUNNER_HERMES_UITEST_TOKEN → HERMES_UITEST_TOKEN)에서만 읽고, 없으면 건너뛴다.
// usage: TEST_RUNNER_HERMES_UITEST_TOKEN=<token> xcodebuild test -scheme Hermes -only-testing:HermesUITests -skipPackagePluginValidation \
//          -destination 'platform=iOS Simulator,name=iPhone 18 Pro'
import XCTest

final class HermesE2ETests: XCTestCase {
    private static let goodServer = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] ?? "https://my-mac.example.ts.net/app"
    private static let badServer = "https://invalid.invalid/app"
    /// 모델이 느리거나 다른 제공자로 넘어가면 2분 가까이 걸린다.
    private static let replyTimeout: TimeInterval = 240

    private var token = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        guard let token = ProcessInfo.processInfo.environment["HERMES_UITEST_TOKEN"], !token.isEmpty else {
            throw XCTSkip("HERMES_UITEST_TOKEN 이 없어 실서버 UI 테스트를 건너뜀")
        }
        self.token = token
    }

    // MARK: - 시나리오

    /// a) 설정에서 "연결 확인"이 성공한다.
    func testA_settingsConnectionCheckSucceeds() {
        let app = launch(server: Self.goodServer)
        app.tabBars.buttons["설정"].tap()
        openServerConnection(app)
        // 주소는 기본으로 가려지고, 눈 아이콘을 누르면 전체가 보인다.
        let address = app.staticTexts["serverConnection.address"]
        XCTAssertTrue(address.waitForExistence(timeout: 10))
        XCTAssertNotEqual(address.label, Self.goodServer)
        app.buttons["serverConnection.reveal"].tap()
        XCTAssertEqual(address.label, Self.goodServer)

        app.buttons["serverConnection.check"].tap()
        let status = app.descendants(matching: .any)["serverConnection.status"]
        let connected = NSPredicate(format: "label CONTAINS %@", "연결됨")
        wait(for: [XCTNSPredicateExpectation(predicate: connected, object: status)], timeout: 30)
        attach(app, "a-settings-connected")
    }

    /// b) 새 대화에 답이 오고 대화 목록에 제목이 생긴다. 스트리밍은 같은 대화의 긴 답에서 화면으로 확인한다
    /// (한 문장·몇 문장 답은 서버에서 1초 안에 스트리밍이 끝나 UI 폴링으로는 잡히지 않는다).
    func testB_newConversationStreamsReplyAndGetsTitle() {
        let app = launch(server: Self.goodServer)
        openNewConversation(app)
        send("지금 몇 시야? 한 문장으로 답해", in: app)
        let assistants = app.descendants(matching: .any).matching(identifier: "message.assistant")
        let first = watchReply(assistants.firstMatch)
        attach(app, "b-chat-final")
        print("E2E short reply labels (\(first.count)): \(first)")

        send("가을 산책에 대한 수필을 1500자 정도로 써줘", in: app)  // 몇 초 동안 스트리밍되도록 길게
        // 긴 답이 첫 답을 화면 밖으로 밀면 LazyVStack이 첫 말풍선을 내리므로 순번 대신 글로 새 답을 고른다.
        let newReply = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == 'message.assistant' AND label != %@", first.last ?? "")).firstMatch
        let second = watchReply(newReply) { label in
            if label.hasSuffix("▍") { self.attach(app, "b-chat-streaming") }
        }
        attach(app, "b-chat-long-final")
        print("E2E streaming labels (\(second.count)): \(second.map { "\($0.count)ch\($0.hasSuffix("▍") ? "▍" : "")" })")
        let streamed = second.filter { $0.hasSuffix("▍") }
        XCTAssertFalse(streamed.isEmpty, "스트리밍 상태(▍)를 보지 못함")
        XCTAssertGreaterThanOrEqual(second.count, 2, "스트리밍 중 글이 바뀌는 것을 보지 못함")

        app.navigationBars.buttons.element(boundBy: 0).tap()
        let title = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label BEGINSWITH %@", "지금 몇 시야")).firstMatch
        XCTAssertTrue(title.waitForExistence(timeout: 20), "대화 목록에 제목이 없음")
        attach(app, "b-conversation-list")
    }

    /// c) 도구를 쓰는 요청이면 🔧 줄이 나오고 그 뒤에 답이 온다.
    func testC_toolRequestShowsToolRowThenAnswer() {
        let app = launch(server: Self.goodServer)
        openNewConversation(app)
        send("현재 디렉터리 파일 목록을 ls로 보여줘", in: app)

        // 도구 카드 머리는 버튼이다(옛 한 줄은 정적 글): 요소 종류와 무관하게 찾는다.
        // 답변 중에는 카드가 그대로 보이고, 답이 끝나면 턴 묶음(turn.activity)으로 접힌다: 접혔으면 펼쳐서 본다.
        // 라벨은 기다리는 조건 안에서 읽는다(읽기 전에 접혀 사라지는 경쟁을 피한다).
        let tool = app.descendants(matching: .any).matching(identifier: "message.tool").firstMatch
        let group = app.buttons.matching(identifier: "turn.activity").firstMatch
        var toolLabel: String?
        let appeared = NSPredicate { _, _ in
            if tool.exists { toolLabel = tool.label; return true }
            return group.exists
        }
        wait(for: [XCTNSPredicateExpectation(predicate: appeared, object: nil)], timeout: Self.replyTimeout)
        if toolLabel == nil, group.exists {
            group.tap()
            if tool.waitForExistence(timeout: 5) { toolLabel = tool.label }
        }
        XCTAssertNotNil(toolLabel, "🔧 도구 줄이 나오지 않음")
        XCTAssertTrue(toolLabel?.hasPrefix("🔧") == true, "도구 줄 형식이 다름: \(toolLabel ?? "")")
        attach(app, "c-tool-row")

        let answer = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'message.assistant' AND NOT (label ENDSWITH '▍')")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: Self.replyTimeout), "도구 뒤 답이 나오지 않음")
        attach(app, "c-tool-answer")
    }

    /// d) 잘못된 주소면 오프라인 배너·전송 실패가 보이고, 주소를 고친 뒤 "다시 보내기"가 성공한다.
    func testD_offlineThenRetryAfterFixingServer() {
        let app = launch(server: Self.badServer)
        app.tabBars.buttons["채팅"].tap()  // 오프라인 배너는 채팅 탭에 붙는다(첫 화면은 홈).
        let banner = app.descendants(matching: .any)["offlineBanner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 30), "오프라인 배너가 나오지 않음")
        attach(app, "d-offline-banner")

        openNewConversation(app)
        send("OK라고만 답해", in: app)
        let retry = app.buttons["message.retry"]
        XCTAssertTrue(retry.waitForExistence(timeout: 60), "전송 실패(다시 보내기)가 나오지 않음")
        attach(app, "d-send-failed")

        // 설정에서 주소를 고치고 저장한다. 키보드가 탭 막대를 가리므로 먼저 내린다.
        dismissKeyboard(app)
        app.tabBars.buttons["설정"].tap()
        openServerConnection(app)
        let change = app.buttons["serverConnection.change"]
        XCTAssertTrue(change.waitForExistence(timeout: 10))
        change.tap()
        let field = app.textFields["connectionEdit.url"]
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        // 커서를 글 끝에 두려고 오른쪽 끝을 누른 뒤 지운다.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        let current = (field.value as? String) ?? ""
        field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count + 5))
        field.typeText(Self.goodServer)
        XCTAssertEqual(field.value as? String, Self.goodServer)
        field.typeText("\n")  // 한 줄 입력칸은 Return으로 키보드가 내려간다.
        // 저장 전에 새 주소로 연결을 확인하고, 성공하면 시트가 닫힌다.
        app.buttons["connectionEdit.save"].tap()
        XCTAssertTrue(field.waitForNonExistence(timeout: 40), "연결 확인 후 시트가 닫히지 않음")

        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        retry.tap()
        XCTAssertTrue(retry.waitForNonExistence(timeout: 60), "다시 보내기 후에도 실패 상태가 남음")
        XCTAssertTrue(banner.waitForNonExistence(timeout: 60), "주소를 고친 뒤에도 오프라인 배너가 남음")
        let answer = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == 'message.assistant' AND NOT (label ENDSWITH '▍')")).firstMatch
        XCTAssertTrue(answer.waitForExistence(timeout: Self.replyTimeout), "다시 보낸 메시지의 답이 오지 않음")
        attach(app, "d-retry-succeeded")
    }

    // MARK: - 도우미

    /// 설정 첫 화면에서 서버 연결 화면으로 들어간다.
    private func openServerConnection(_ app: XCUIApplication) {
        let row = app.descendants(matching: .any)["settings.serverConnection"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
    }

    /// 답 말풍선이 나오면 끝(커서 ▍가 사라짐)까지 글이 바뀔 때마다 기록한다. 처음 보는 스트리밍 글은 onStreaming에 한 번 넘긴다.
    @discardableResult
    private func watchReply(_ bubble: XCUIElement, onStreaming: ((String) -> Void)? = nil) -> [String] {
        XCTAssertTrue(bubble.waitForExistence(timeout: Self.replyTimeout), "답 말풍선이 나오지 않음")
        var seen: [String] = []
        let deadline = Date().addingTimeInterval(Self.replyTimeout)
        while Date() < deadline {
            // 쿼리를 다시 푸는 사이 말풍선이 잠깐 안 보일 수 있다(스크롤 중 Lazy 재배치).
            guard bubble.exists else { Thread.sleep(forTimeInterval: 0.1); continue }
            let label = bubble.label
            if seen.last != label {
                if label.hasSuffix("▍"), !seen.contains(where: { $0.hasSuffix("▍") }) { onStreaming?(label) }
                seen.append(label)
            }
            if !label.isEmpty, !label.hasSuffix("▍") { break }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTAssertFalse(seen.last?.hasSuffix("▍") ?? true, "답이 완료되지 않음")
        return seen
    }

    private func launch(server: String) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()
        return app
    }

    private func openNewConversation(_ app: XCUIApplication) {
        app.tabBars.buttons["채팅"].tap()
        let button = app.navigationBars.buttons["새 대화"]
        XCTAssertTrue(button.waitForExistence(timeout: 10))
        button.tap()
        XCTAssertTrue(composer(app).waitForExistence(timeout: 10))
    }

    private func send(_ text: String, in app: XCUIApplication) {
        let input = composer(app)
        input.tap()
        input.typeText(text)
        app.buttons["composer.send"].tap()
        let mine = app.staticTexts.matching(identifier: "message.user")
            .matching(NSPredicate(format: "label == %@", text)).firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "보낸 말풍선이 보이지 않음")
    }

    private func dismissKeyboard(_ app: XCUIApplication) {
        guard app.keyboards.firstMatch.exists else { return }
        // 채팅 화면은 스크롤을 키보드 쪽으로 끌어 내리면 키보드가 내려간다(scrollDismissesKeyboard(.interactively)).
        let window = app.windows.firstMatch
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            .press(forDuration: 0.05, thenDragTo: window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.98)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "키보드가 내려가지 않음")
    }

    /// 여러 줄 TextField는 textField·textView 어느 쪽으로도 보일 수 있어 식별자로만 찾는다.
    private func composer(_ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "composer.input").firstMatch
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }
}

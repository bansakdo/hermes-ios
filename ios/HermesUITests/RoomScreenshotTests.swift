// 구현 목적: 단체방 화면 캡처(어둡게·밝게·Duo 안쪽). 밖의 서버나 환경 변수 없이 돈다: 테스트가 127.0.0.1에 가짜 서버를 띄우고
//          RoomFixtures의 응답을 돌려준다. 그림은 HERMES_SHOT_DIR이 있으면 그 폴더에, 없으면 테스트 결과의 첨부로 남는다.
// 실행: TEST_RUNNER_HERMES_SHOT_DIR=/절대/경로 xcodebuild test -only-testing:HermesUITests/RoomScreenshotTests …(큰 아이폰 시뮬레이터)
import CryptoKit
import Network
import XCTest

final class RoomScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var server: RoomFixtureServer!
    private var suffix = ""

    override func setUpWithError() throws {
        continueAfterFailure = false
        server = try RoomFixtureServer()
        XCUIDevice.shared.orientation = .portrait
    }

    override func tearDown() {
        app?.terminate()
        server?.stop()
        XCUIDevice.shared.orientation = .portrait
        XCUIDevice.shared.appearance = .light
    }

    private func launch(_ appearance: XCUIDevice.Appearance, arguments: [String] = [], attachments: String? = nil) {
        XCUIDevice.shared.appearance = appearance == .dark ? .light : .dark  // 이미 그 모드라고 여기면 무시하므로 한 번 뒤집는다
        XCUIDevice.shared.appearance = appearance
        Thread.sleep(forTimeInterval: 2)  // 시뮬레이터가 바뀐 모습을 앱에 알려 주기 전에 켜면 옛 모습으로 뜬다
        suffix = appearance == .dark ? "dark" : "light"
        app = XCUIApplication()
        app.launchArguments = arguments
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server.address
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fixture"
        if let attachments { app.launchEnvironment["HERMES_UITEST_DRAFT"] = attachments }
        app.launch()
        let tab = app.tabBars.buttons["채팅"].firstMatch
        if tab.waitForExistence(timeout: 15) { tab.tap() } else { app.buttons["채팅"].firstMatch.tap() }
        XCTAssertTrue(room("화면 개편").waitForExistence(timeout: 15), "단체방 행")
        XCTAssertEqual(isDark(XCUIScreen.main.screenshot().image), appearance == .dark, "화면 모드가 바뀌지 않음")
    }

    /// 왼쪽 가장자리 가운데(앱 바탕)의 밝기. 시뮬레이터가 모드 전환을 무시하면 어둡게 이름의 밝은 그림이 남는 것을 막는다.
    private func isDark(_ image: UIImage) -> Bool {
        var pixel: [UInt8] = [0, 0, 0, 0]
        let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        if let corner = image.cgImage?.cropping(to: CGRect(x: 4, y: image.size.height * image.scale / 2, width: 1, height: 1)) {
            context?.draw(corner, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        return pixel[0] < 128
    }

    private func shot(_ name: String, wait: TimeInterval = 1) {
        Thread.sleep(forTimeInterval: wait)
        let screenshot = XCUIScreen.main.screenshot()
        if let dir = ProcessInfo.processInfo.environment["HERMES_SHOT_DIR"] {
            let file = URL(fileURLWithPath: dir).appendingPathComponent("room-\(name)-\(suffix).png")
            XCTAssertNoThrow(try screenshot.pngRepresentation.write(to: file))
        } else {
            let attachment = XCTAttachment(screenshot: screenshot)
            attachment.name = "room-\(name)-\(suffix)"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func room(_ name: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "room.row").matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
    }

    private func tap(_ id: String) {
        XCTAssertTrue(el(id).waitForExistence(timeout: 10), id)
        el(id).tap()
    }

    private func open(_ name: String, card state: String) {
        for _ in 0..<4 where !(room(name).exists && room(name).isHittable) { app.swipeUp() }
        room(name).tap()
        XCTAssertTrue(el("room.card.\(state)").waitForExistence(timeout: 10), "\(name) 카드 \(state)")
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(el("room.row").waitForExistence(timeout: 10), "목록으로")
    }

    // MARK: - 한 칸

    func testDark() { walk(.dark) }
    func testLight() { walk(.light) }

    private func walk(_ appearance: XCUIDevice.Appearance) {
        launch(appearance)
        shot("list", wait: 1.5)

        open("화면 개편", card: "collecting")
        shot("collecting", wait: 1.5)
        back()

        open("배포 순서", card: "question")
        XCTAssertTrue(el("composer.input").exists)
        shot("question", wait: 1.5)
        back()

        open("주간 계획", card: "conclusion")
        XCTAssertFalse(el("room.opinion").exists, "토론은 처음에 접혀 있다")
        XCTAssertFalse(el("room.conclude").exists, "서버가 허락하지 않은 버튼은 없다")
        shot("conclusion", wait: 1.5)
        tap("room.discussion")
        XCTAssertTrue(el("room.opinion").waitForExistence(timeout: 5))
        shot("discussion", wait: 1.5)
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(el("room.card.conclusion").waitForExistence(timeout: 5))
        tap("room.info")
        XCTAssertTrue(el("roomInfo.name").waitForExistence(timeout: 5))
        XCTAssertEqual(el("roomInfo.autoConclusion").value as? String, "1", "기본은 켬")
        shot("info", wait: 1.5)
        app.buttons["닫기"].firstMatch.tap()
        back()

        open("일정 조율", card: "collecting")
        XCTAssertTrue(el("room.cancelSend").exists, "아직 안 간 답은 거둘 수 있다")
        shot("queued", wait: 1.5)
        back()

        open("기록 정리", card: "approval")
        XCTAssertTrue(el("room.approve").exists && el("room.deny").exists)
        shot("approval", wait: 1.5)
        back()

        open("자료 위치", card: "answer")
        shot("answer", wait: 1.5)
        back()

        open("화면 이름", card: "no_conclusion")
        XCTAssertTrue(el("room.conclude").exists && el("room.continue").exists)
        shot("no-conclusion", wait: 1.5)
        back()

        open("색 고르기", card: "no_conclusion")
        XCTAssertFalse(el("room.continue").exists)
        XCTAssertEqual(el("room.note").label, "추가 의견 없음")
        shot("nothing-more", wait: 1.5)
        back()

        open("점검 표", card: "uncertain")
        XCTAssertTrue(el("room.discard").exists)
        XCTAssertFalse(el("room.retryTask").exists, "실행됐는지 모르는 작업은 다시 시도할 수 없다")
        shot("uncertain", wait: 1.5)
        back()

        open("문구 검토", card: "concluding")
        shot("partial", wait: 1.5)
        back()

        open("알림 정리", card: "stopping")
        shot("stopping", wait: 1.5)
        back()

        open("첫 화면", card: "collecting")
        XCTAssertTrue(el("room.provisional").exists)
        shot("provisional", wait: 1.5)
        back()

        open("버튼 위치", card: "no_conclusion")
        XCTAssertTrue(el("room.conclude").exists)
        shot("not-called", wait: 1.5)
        back()

        open("배포 날짜", card: "question")
        XCTAssertEqual(app.descendants(matching: .any).matching(identifier: "room.firstSentence").count, 2, "질문과 결론이 함께 보인다")
        shot("question-after-conclusion", wait: 1.5)
        back()

        open("글자 크기", card: "no_conclusion")
        XCTAssertTrue(el("room.retryTask").exists && el("room.conclude").exists)
        XCTAssertFalse(el("room.discard").exists)
        shot("deferred", wait: 1.5)
        back()

        open("파일 이름", card: "answer")
        XCTAssertTrue(el("room.retryTask").exists, "답변 카드에서도 보류된 답을 다시 시도한다")
        XCTAssertFalse(el("room.conclude").exists)
        shot("answer-deferred", wait: 1.5)
        back()

        open("서버 점검", card: "collecting")
        XCTAssertTrue(el("room.stale").exists)
        shot("slow", wait: 1.5)
        back()

        pickProfiles()
    }

    /// 새 대화 → 프로필 칩 → 둘 고르기 → 만들면 방이 열린다.
    private func pickProfiles() {
        app.buttons["새 대화"].firstMatch.tap()
        tap("chat.profileChip")
        tap("profileSheet.row.default")
        tap("profileSheet.row.beta")
        XCTAssertTrue(el("roomPicker.lead").waitForExistence(timeout: 5), "둘부터 대장을 고른다")
        shot("new", wait: 1)
        tap("roomPicker.confirm")
        XCTAssertTrue(el("room.navTitle").waitForExistence(timeout: 10), "만든 방이 열린다")
        shot("empty", wait: 1.5)
    }

    func testPreviousConclusionDark() { previousConclusion(.dark) }
    func testPreviousConclusionLight() { previousConclusion(.light) }

    /// 결론 없음이 먼저 보이고, 앞 토론의 결론도 카드에 남는다.
    private func previousConclusion(_ appearance: XCUIDevice.Appearance) {
        server.deferredCards = [RoomFixtures.previousConclusion]
        launch(appearance)
        open("글자 크기", card: "no_conclusion")
        XCTAssertEqual(el("room.title").label, "결론 없음")
        XCTAssertTrue(el("room.previousConclusion").exists)
        XCTAssertLessThan(el("room.title").frame.minY, el("room.previousConclusion").frame.minY)
        shot("previous-conclusion", wait: 1.5)

        // 이어진 토론에서 한 명만 답했다: 답이 먼저이고 앞 결론과 토론 줄이 남는다.
        back()
        server.deferredCards = [RoomFixtures.answerAfterConclusion]
        open("글자 크기", card: "answer")
        XCTAssertTrue(el("room.previousConclusion").exists)
        XCTAssertLessThan(el("room.firstSentence").frame.minY, el("room.previousConclusion").frame.minY)
        XCTAssertTrue(el("room.discussion").exists)
        shot("answer-after-conclusion", wait: 1.5)
    }

    func testSendingDark() { sending(.dark) }
    func testSendingLight() { sending(.light) }

    /// 적는 동안 받을 곳이 보이고, 거절된 글은 다시 보낼 수 있고, 토론이 없어지면 그렇게 알린다.
    private func sending(_ appearance: XCUIDevice.Appearance) {
        server.deferredCards = [RoomFixtures.asking]
        launch(appearance)
        open("글자 크기", card: "question")
        XCTAssertFalse(el("room.destination").exists)
        tap("composer.input")
        app.typeText("ok")
        XCTAssertEqual(el("room.destination").label, "Beta에게 답하기")
        shot("destination", wait: 1.5)
        // 적는 사이 질문이 끝나고 새 질문을 받을 수 있게 됐어도 받을 곳은 그대로다.
        server.deferredCards = [RoomFixtures.asking, RoomFixtures.refusedReply]
        reread()
        XCTAssertTrue(el("room.card.no_conclusion").waitForExistence(timeout: 15))
        XCTAssertEqual(el("room.destination").label, "Beta에게 답하기")
        XCTAssertEqual(el("composer.input").value as? String, "ok")
        back()

        server.deferredCards = [RoomFixtures.refusedReply]
        open("글자 크기", card: "no_conclusion")
        XCTAssertTrue(el("room.resend").exists && el("room.cancelSend").exists)
        shot("refused", wait: 1.5)
        tap("room.resend")
        XCTAssertTrue(server.waitForMessage(timeout: 10), "새 번호로 보낸다")
        XCTAssertEqual(server.messages.first?["text"] as? String, "금요일까지는 꼭 내고 싶어요.")
        XCTAssertNotEqual(server.messages.first?["client_id"] as? String, "refused-1")
        XCTAssertEqual(server.messages.first?["card_id"] as? String, "t_none")

        tap("room.discussion")
        XCTAssertTrue(el("room.opinion").waitForExistence(timeout: 5))
        server.deferredCards = []
        reread()
        XCTAssertTrue(app.staticTexts["없어진 토론"].waitForExistence(timeout: 15))
        shot("gone-discussion", wait: 1.5)
    }

    /// 앱이 뒤로 갔다 오면 열린 방을 다시 읽는다.
    private func reread() {
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 2)
        app.activate()
    }

    func testAttachmentsDark() { attachments(.dark) }
    func testAttachmentsLight() { attachments(.light) }

    /// 첨부는 방으로 옮길 수 없어 만들기 전에 묻는다. 취소하면 그대로 남는다.
    private func attachments(_ appearance: XCUIDevice.Appearance) {
        launch(appearance, attachments: "file")
        app.buttons["새 대화"].firstMatch.tap()
        tap("chat.profileChip")
        tap("profileSheet.row.default")
        tap("profileSheet.row.beta")
        tap("roomPicker.confirm")
        XCTAssertTrue(app.alerts["첨부는 단체방으로 옮겨지지 않음"].waitForExistence(timeout: 5))
        shot("attachments", wait: 1)
        app.alerts.buttons["취소"].tap()
        XCTAssertTrue(el("roomPicker.confirm").exists)
        tap("roomPicker.confirm")
        XCTAssertTrue(app.alerts.buttons["첨부 없이 만들기"].waitForExistence(timeout: 5))
        app.alerts.buttons["첨부 없이 만들기"].tap()
        XCTAssertTrue(el("room.navTitle").waitForExistence(timeout: 10), "만든 방이 열린다")
    }

    /// 선택 모드에는 단체방도 `단체방` 칩도 없다.
    func testSelectingHidesRooms() {
        launch(.dark)
        XCTAssertTrue(el("conversations.profileChip.rooms").exists)
        tap("conversations.select")
        XCTAssertTrue(el("conversation.check").waitForExistence(timeout: 5))
        XCTAssertFalse(el("room.row").exists)
        XCTAssertFalse(el("conversations.profileChip.rooms").exists)
        shot("selecting")
        tap("conversations.selectDone")
        XCTAssertTrue(el("room.row").waitForExistence(timeout: 5))
        XCTAssertTrue(el("conversations.profileChip.rooms").exists)
    }

    /// 방을 만들 권한이 없으면 둘을 고를 수 없고 까닭이 보인다.
    func testCannotCreate() {
        server.canCreate = false
        launch(.dark)
        app.buttons["새 대화"].firstMatch.tap()
        tap("chat.profileChip")
        XCTAssertTrue(el("profileSheet.roomNote").waitForExistence(timeout: 5))
        XCTAssertFalse(el("roomPicker.confirm").exists)
        shot("cannot-create")
    }

    /// 옛 플러그인(404)에서는 단체방도 오류도 보이지 않는다.
    func testOldPlugin() {
        server.hasRooms = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server.address
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fixture"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
        app.tabBars.buttons["채팅"].tap()
        XCTAssertTrue(el("conversation.row").waitForExistence(timeout: 15))
        XCTAssertFalse(el("room.row").exists)
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "label BEGINSWITH '단체방'")).firstMatch.exists)
        suffix = "light"
        shot("old-plugin")
    }

    /// 큰 글자에서도 글이 잘리지 않고 버튼이 눌린다.
    func testLargeText() {
        launch(.dark, arguments: ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityL"])
        shot("large-list")
        open("주간 계획", card: "conclusion")
        shot("large-conclusion")
        back()
        open("기록 정리", card: "approval")
        XCTAssertTrue(el("room.approve").isHittable)
        shot("large-approval")
    }

    // MARK: - Duo 안쪽

    func testDuoDark() { duo(.dark) }
    func testDuoLight() { duo(.light) }

    private func duo(_ appearance: XCUIDevice.Appearance) {
        launch(appearance, arguments: ["-HermesForceDuoInner"])
        shot("duo-portrait-list", wait: 1.5)
        open("주간 계획", card: "conclusion")
        shot("duo-portrait", wait: 1.5)
        // 적던 글은 배치가 바뀌고 토론을 여닫아도 남는다.
        tap("composer.input")
        app.typeText("draft")
        tap("room.discussion")
        XCTAssertTrue(el("room.opinion").waitForExistence(timeout: 5))
        shot("duo-portrait-discussion", wait: 1.5)

        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        XCTAssertGreaterThan(app.windows.firstMatch.frame.width, app.windows.firstMatch.frame.height)
        XCTAssertTrue(el("room.panel").waitForExistence(timeout: 5), "가로는 결론 카드가 옆에 선다")
        XCTAssertTrue(el("room.opinion").exists, "토론은 그대로 열려 있다")
        shot("duo-landscape-discussion", wait: 1.5)
        tap("room.panelBack")
        XCTAssertTrue(el("room.card.conclusion").waitForExistence(timeout: 5))
        XCTAssertEqual(el("composer.input").value as? String, "draft", "적던 글")
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(app.keyboards.firstMatch.exists, "돌아와도 키보드가 카드를 가리지 않는다")
        shot("duo-landscape", wait: 1.5)

        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(el("room.card.conclusion").waitForExistence(timeout: 5), "세로로 돌아와도 같은 방")
        XCTAssertEqual(el("composer.input").value as? String, "draft", "적던 글")
    }
}

/// 127.0.0.1의 작은 HTTP·WebSocket 서버. 아는 주소에는 본보기를, 나머지에는 404를 돌려준다.
private final class RoomFixtureServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "room-fixture-server")
    private let lock = NSLock()
    private var _canCreate = true
    private var _hasRooms = true
    private var _deferredCards = [RoomFixtures.deferred]
    private var _messages: [RoomFixtures.JSON] = []
    private let entries = RoomFixtures.entries

    var canCreate: Bool {
        get { lock.withLock { _canCreate } }
        set { lock.withLock { _canCreate = newValue } }
    }
    /// `글자 크기` 방의 카드.
    var deferredCards: [RoomFixtures.JSON] {
        get { lock.withLock { _deferredCards } }
        set { lock.withLock { _deferredCards = newValue } }
    }
    /// 방으로 온 글.
    var messages: [RoomFixtures.JSON] { lock.withLock { _messages } }
    func waitForMessage(timeout: TimeInterval) -> Bool {
        let end = Date(timeIntervalSinceNow: timeout)
        while messages.isEmpty, Date() < end { Thread.sleep(forTimeInterval: 0.2) }
        return !messages.isEmpty
    }
    var hasRooms: Bool {
        get { lock.withLock { _hasRooms } }
        set { lock.withLock { _hasRooms = newValue } }
    }
    var address: String { "http://127.0.0.1:\(listener.port?.rawValue ?? 0)" }

    init() throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready, .failed: ready.signal()
            default: break
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            connection.start(queue: self.queue)
            self.read(connection, Data())
        }
        listener.start(queue: queue)
        guard ready.wait(timeout: .now() + 10) == .success, listener.port != nil else { throw URLError(.cannotConnectToHost) }
    }

    func stop() { listener.cancel() }

    private func read(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, done, error in
            guard let self, error == nil else { return connection.cancel() }
            let buffer = buffer + (data ?? Data())
            if let request = Request(buffer) { return self.answer(request, connection) }
            if done { return connection.cancel() }
            self.read(connection, buffer)
        }
    }

    private struct Request {
        var method = "", path = "", headers: [String: String] = [:], body = Data()

        /// 머리글과 본문이 다 와야 만들어진다.
        init?(_ data: Data) {
            guard let end = data.range(of: Data("\r\n\r\n".utf8)) else { return nil }
            var lines = String(decoding: data[..<end.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            let first = lines.removeFirst().split(separator: " ")
            guard first.count >= 2 else { return nil }
            method = String(first[0])
            path = String(first[1].prefix { $0 != "?" })
            for line in lines {
                guard let colon = line.firstIndex(of: ":") else { continue }
                headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            body = data[end.upperBound...]
            guard body.count >= Int(headers["content-length"] ?? "0") ?? 0 else { return nil }
        }
    }

    private func answer(_ request: Request, _ connection: NWConnection) {
        if let key = request.headers["sec-websocket-key"] {
            let digest = Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))
            let head = "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Accept: \(Data(digest).base64EncodedString())\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            return pong(connection, Data())
        }
        let (status, json) = response(request)
        let body = RoomFixtures.data(json)
        let head = "HTTP/1.1 \(status) Fixture\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }

    /// 연결을 유지한다: 앱의 ping(가려진 짧은 프레임)에 pong으로 답한다.
    private func pong(_ connection: NWConnection, _ buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4_096) { [weak self] data, _, done, error in
            guard let self, error == nil, !done else { return connection.cancel() }
            var bytes = [UInt8](buffer + (data ?? Data()))
            while bytes.count >= 6, bytes.count >= 6 + Int(bytes[1] & 0x7F) {
                let length = Int(bytes[1] & 0x7F)
                if bytes[0] & 0x0F == 0x9 {
                    let payload = (0..<length).map { bytes[6 + $0] ^ bytes[2 + $0 % 4] }
                    connection.send(content: Data([0x8A, UInt8(length)] + payload), completion: .contentProcessed { _ in })
                }
                bytes.removeFirst(6 + length)
            }
            self.pong(connection, Data(bytes))
        }
    }

    private func response(_ request: Request) -> (Int, Any) {
        let parts = request.path.split(separator: "/").map(String.init)
        let missing: (Int, Any) = (404, ["error": "not found"])
        switch (request.method, parts.first, parts.count) {
        case ("GET", "health", 1): return (200, ["status": "ok"])
        case ("GET", "conversations", 1): return (200, ["conversations": Self.conversations])
        case ("GET", "profiles", 1): return (200, ["profiles": Self.profiles])
        case ("GET", "inbox", 1): return (200, ["items": [RoomFixtures.JSON](), "unread": 0] as RoomFixtures.JSON)
        case (_, "rooms", _) where !hasRooms: return missing
        case ("GET", "rooms", 1): return (200, RoomFixtures.envelope(canCreate: canCreate, seatable: canCreate ? ["default", "beta", "delta"] : []))
        case ("POST", "rooms", 1): return (201, RoomFixtures.room("r_new", "Alpha, Beta", ago: 0))
        case ("GET", "rooms", 2) where parts[1] == "r_new":
            return (200, RoomFixtures.detail(.init(room: RoomFixtures.room("r_new", "Alpha, Beta", ago: 0), cards: [])))
        case ("GET", "rooms", 2):
            guard let entry = entries.first(where: { $0.room["room_id"] as? String == parts[1] }) else { return missing }
            return (200, RoomFixtures.detail(parts[1] == "r_deferred" ? .init(room: entry.room, cards: deferredCards) : entry))
        case ("POST", "rooms", 3) where parts[2] == "messages":
            let message = (try? JSONSerialization.jsonObject(with: request.body)) as? RoomFixtures.JSON ?? [:]
            lock.withLock { _messages.append(message) }
            return (202, RoomFixtures.pending(message["client_id"] as? String ?? "", message["text"] as? String ?? "", "waiting_turn", cancellable: true))
        case ("DELETE", "rooms", 4) where parts[2] == "messages":
            deferredCards = deferredCards.map { $0.merging(["pending": [RoomFixtures.JSON]()]) { $1 } }
            return (200, RoomFixtures.JSON())
        case ("POST", "rooms", 3) where parts[2] == "viewing": return (200, RoomFixtures.JSON())
        default: return missing
        }
    }

    private static let conversations: [RoomFixtures.JSON] = [
        ["chat_id": "c1", "title": "장보기 목록", "created_at": RoomFixtures.iso(9_000), "last_active_at": RoomFixtures.iso(200), "archived": 0],
        ["chat_id": "c2", "title": "여행 준비", "created_at": RoomFixtures.iso(9_000), "last_active_at": RoomFixtures.iso(1_000), "archived": 0, "profile": "beta"],
    ]
    private static let colors: [String: Any] = ["default": "#4A53A8", "beta": "#9C4F2C"]
    private static let profiles: [RoomFixtures.JSON] = [("default", "Alpha"), ("beta", "Beta"), ("delta", "Delta"), ("epsilon", "Epsilon")].map {
        ["name": $0.0, "display_name": $0.1, "description": "", "is_default": $0.0 == "default", "standalone": false, "parked": false, "served": true,
         "skill_count": 0, "cron_count": 0, "app_chat": ["enabled": true, "auto_route": false],
         "icon": ["emoji": RoomFixtures.null, "color": colors[$0.0] ?? RoomFixtures.null, "avatar_etag": RoomFixtures.null] as RoomFixtures.JSON]
    }
}

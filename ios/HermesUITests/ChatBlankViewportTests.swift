// 구현 목적: 대화 화면이 답변 중 스크롤·`맨 아래로` 뒤에 통째로 비는(말풍선이 하나도 안 그려지는) 회귀를 잡는 테스트.
// 가짜 서버(127.0.0.1)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER(없으면 건너뜀)이고, `아주 긴 작업 대화`(도구 묶음·
// 생각 과정·긴 마크다운 280행), `긴 작업 대화`(70행), 그리고 `섞어서`가 든 메시지에 도구와 중간 답이 번갈아 오는 답변(마지막 턴이
// 접혔다 펼쳤다 한다), `도구 많이`가 든 메시지에 도구 13개 뒤 `500번째 답변 끝.`으로 끝나는 긴 답이 잘게 흘러오는 답변이
// 있어야 한다. 창 테스트(test7–9)는 `느린 기록 페이지`(이전 페이지 4초 늦게), `끊기는 기록 페이지`(이전 페이지 첫 요청 실패),
// `천 줄 대화`(1000행, 질문은 정확히 `N번째 질문`), `아주 긴 작업 대화`의 `(검색표식)` 질문(첫 페이지 밖)을 쓰고, DEBUG 앱의
// `chat.windowInfo`(값 `n=<창 메시지 수>`)를 읽는다. 키보드·따라가기 테스트는 보이는 높이가 메시지 한 개보다 작은 iPhone Duo에서 재현된다. 빈 화면 판단은
// 스크린숏에서 내비 막대 아래~입력창 위 영역이 배경 한 색인지로 한다(빈 화면에서도 접근성 요소는 남아 있어 그것으로는 잡히지 않는다).
import XCTest

final class ChatBlankViewportTests: XCTestCase {
    private var app: XCUIApplication!
    private var server = ""

    override func setUpWithError() throws {
        guard let server = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] else {
            throw XCTSkip("가짜 서버 환경 변수가 없어 건너뜀")
        }
        self.server = server
        continueAfterFailure = false
    }

    /// window: 창 크기 규칙 덮어쓰기(`max,keep,page`, DEBUG 앱만 읽는다).
    private func launch(window: String? = nil) {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        if let window { app.launchEnvironment["HERMES_UITEST_WINDOW"] = window }
        // 접근성 검증 패스용: 글꼴 크기 범주(예: UICTContentSizeCategoryAccessibilityXXL)를 시험 실행 환경에서 넘긴다.
        if let size = ProcessInfo.processInfo.environment["HERMES_UITEST_CONTENT_SIZE"] {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", size]
        }
        app.launch()
        XCTAssertTrue(chatTab.waitForExistence(timeout: 15))
    }

    /// iPhone Duo는 탭 바가 옆 레일이라 tabBars가 없다. 버튼 이름으로 찾는다.
    private var chatTab: XCUIElement { app.buttons.matching(NSPredicate(format: "label == %@", "채팅")).firstMatch }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// 대화 목록(UICollectionView). 요소 종류에 기대지 않고 id로 찾는다.
    private var chatScroll: XCUIElement { el("chat.scroll") }

    private var scrollToBottom: XCUIElement { app.buttons["chat.scrollToBottom"] }

    private func open(_ title: String) {
        chatTab.tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "번째 답변 끝")).firstMatch
            .waitForExistence(timeout: 10))
    }

    /// 목록 아래쪽 대화도 연다: 줄이 보일 때까지 대화 목록을 올린다. last는 열면 보이는 마지막 답의 글.
    private func openFromList(_ title: String, showing last: String) {
        chatTab.tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
        for _ in 0..<10 where !(row.exists && row.isHittable) { app.swipeUp(velocity: .slow) }
        XCTAssertTrue(row.isHittable, "목록에 \(title)")
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", last)).firstMatch
            .waitForExistence(timeout: 10))
    }

    /// 대화를 빠르게 튕긴다(XCUI swipe는 약 1300pt/s라 한 번에 650pt쯤만 간다). older: 옛 메시지 쪽(손가락은 아래로).
    private func fling(older: Bool) {
        let from = chatScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: older ? 0.3 : 0.7))
        let to = chatScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: older ? 0.7 : 0.3))
        from.press(forDuration: 0.01, thenDragTo: to, withVelocity: XCUIGestureVelocity(6000), thenHoldForDuration: 0)
    }

    /// DEBUG 창 정보(`chat.windowInfo`, 값 `n=<개수>`): 지금 창에 든 메시지 수. 없으면 nil.
    private func windowCount() -> Int? {
        let info = el("chat.windowInfo")
        guard info.exists, let value = info.value as? String, value.hasPrefix("n=") else { return nil }
        return Int(value.dropFirst(2))
    }

    /// 보이는 질문(message.user) 중 말풍선 영역 가운데에 가장 가까운 것의 글과 위끝.
    private func middleQuestion() -> (label: String, minY: CGFloat)? {
        let area = messageArea()
        guard let root = try? chatScroll.snapshot() else { return nil }
        var best: (label: String, minY: CGFloat, d: CGFloat)?
        func walk(_ s: XCUIElementSnapshot) {
            if s.identifier == "message.user", s.frame.minY > area.minY + 30, s.frame.maxY < area.maxY - 30 {
                let d = abs(s.frame.midY - area.midY)
                if best == nil || d < best!.d { best = (s.label, s.frame.minY, d) }
            }
            s.children.forEach(walk)
        }
        walk(root)
        return best.map { ($0.label, $0.minY) }
    }

    /// 글이 정확히 label인 질문의 지금 위끝(없으면 nil).
    private func questionMinY(_ label: String) -> CGFloat? {
        let q = app.staticTexts.matching(identifier: "message.user").matching(NSPredicate(format: "label == %@", label)).firstMatch
        return snapshot(q)?.frame.minY
    }

    /// 창 메시지 수가 n0에서 바뀔 때까지 기다린다(바뀌면 true).
    private func waitWindowChange(from n0: Int, timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let n = windowCount(), n != n0 { return true }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return false
    }

    /// 보낸 뒤 키보드는 그대로 둔다: 키보드를 내리려 대화를 끌면 위로 스크롤돼 맨 아래를 따라가지 않는다.
    private func send(_ text: String) {
        let input = el("composer.input")
        input.tap()
        input.typeText(text)
        el("composer.send").tap()
    }

    /// `맨 아래로`가 있으면 그 자리를 누른다(확인과 누르기 사이에 사라져도 실패하지 않게 좌표로 누른다).
    private func tapScrollToBottomIfShown() {
        guard scrollToBottom.exists, let f = try? scrollToBottom.snapshot().frame, !f.isEmpty else { return }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: f.midY)).tap()
    }

    /// 대화를 손가락으로 조금(약 120pt) 끌어 올린 뒤 손을 뗀다.
    private func nudgeUp() {
        let start = chatScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = chatScroll.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.33))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.3)
    }

    /// 말풍선이 보여야 할 영역: 내비게이션 막대 아래부터 입력창 위까지(맨 아래로 버튼 자리는 뺀다).
    /// 가로는 입력창 오른끝까지: iPhone Duo의 옆 레일(시계·뒤로·더보기)이 빈 화면에서도 점으로 잡히지 않게.
    private func messageArea() -> CGRect {
        let top = app.navigationBars.firstMatch.frame.maxY
        let input = el("composer.input").frame
        let bottom = input.minY - 70
        let right = min(app.windows.firstMatch.frame.width, input.maxX + 16)
        return CGRect(x: 0, y: top, width: right, height: max(0, bottom - top))
    }

    /// 스크린숏 영역에서 배경색(가장 흔한 색)과 다른 점의 비율. 1/3 크기로 줄여 격자로 센다.
    private func inkRatio(_ area: CGRect, in shot: XCUIScreenshot) -> Double {
        guard let cg = shot.image.cgImage else { return 1 }
        let w = cg.width / 3, h = cg.height / 3
        let scale = CGFloat(w) / app.windows.firstMatch.frame.width
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return 1 }
        // 비트맵 메모리는 위쪽 줄부터라 화면 좌표의 y를 그대로 쓴다.
        let x0 = Int(area.minX * scale) + 2, x1 = Int(area.maxX * scale) - 2
        let y0 = Int(area.minY * scale) + 2, y1 = Int(area.maxY * scale) - 2
        guard x1 > x0, y1 > y0 else { return 1 }
        func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
            let i = (y * w + x) * 4
            return (Int(pixels[i]), Int(pixels[i + 1]), Int(pixels[i + 2]))
        }
        var counts: [Int: Int] = [:]  // 16단계로 묶은 색 → 개수
        for y in stride(from: y0, to: y1, by: 4) {
            for x in stride(from: x0, to: x1, by: 4) {
                let p = rgb(x, y)
                counts[(p.0 >> 4) << 8 | (p.1 >> 4) << 4 | p.2 >> 4, default: 0] += 1
            }
        }
        guard let mode = counts.max(by: { $0.value < $1.value })?.key else { return 1 }
        let base = (((mode >> 8) & 15) << 4 + 8, ((mode >> 4) & 15) << 4 + 8, (mode & 15) << 4 + 8)
        var total = 0, ink = 0
        for y in stride(from: y0, to: y1, by: 2) {
            for x in stride(from: x0, to: x1, by: 2) {
                let p = rgb(x, y)
                total += 1
                if abs(p.0 - base.0) + abs(p.1 - base.1) + abs(p.2 - base.2) > 40 { ink += 1 }
            }
        }
        return total == 0 ? 1 : Double(ink) / Double(total)
    }

    /// 한동안 짧은 간격(약 0.12초)으로 스크린숏을 보고, 말풍선 영역이 배경뿐이면 실패한다(스크린숏을 붙인다).
    private func watch(_ context: String, seconds: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        let end = Date().addingTimeInterval(seconds)
        let area = messageArea()
        var n = 0
        while Date() < end {
            let shot = XCUIScreen.main.screenshot()
            let ink = inkRatio(area, in: shot)
            if ink < 0.002 {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = "blank-\(context)#\(n)"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTFail("말풍선 영역이 비었다(\(context)#\(n)): ink=\(ink)", file: file, line: line)
                return
            }
            n += 1
        }
    }

    /// 답변 턴이 도구를 여럿 부르는 동안(펼친 턴) 맨 아래를 따라가다가 조금만 올려 둔 채 손을 뗀다.
    /// 펼친 턴의 화면 밖 행들은 높이를 짐작한 값이라 내용 높이가 부풀어 있고, 최종 답이 나오며 턴이 접히면 수천 pt 줄어든다.
    /// 그때 스크롤 위치가 내용 끝 너머에 남으면 화면이 통째로 빈다(고치기 전에는 손대기 전까지 남았다).
    func test1NudgedUpWhileTurnFolds() {
        launch()
        open("아주 긴 작업 대화")
        for (round, wait) in [9.5, 10.5, 11.5].enumerated() {
            tapScrollToBottomIfShown()
            send("섞어서 답해 줘")
            Thread.sleep(forTimeInterval: wait)  // 마지막 도구 묶음이 펼쳐져 있는 동안
            nudgeUp()
            watch("nudged-\(round)", seconds: 5)
            tapScrollToBottomIfShown()
            Thread.sleep(forTimeInterval: 6)  // 턴이 끝날 때까지
        }
    }

    /// 긴 대화에서 위로 멀리 튕겨 올린 뒤 `맨 아래로`: 가는 동안과 닿은 뒤에 말풍선이 보이고, 닿으면 버튼이 사라진다.
    func test2FarJumpToBottom() {
        launch()
        open("긴 작업 대화")
        watch("opened", seconds: 0.5)
        for round in 0..<3 {
            for _ in 0..<(4 + round * 3) { chatScroll.swipeDown(velocity: .fast) }
            watch("flung-up-\(round)", seconds: 1.5)
            XCTAssertTrue(scrollToBottom.waitForExistence(timeout: 3), "위에 있으니 보인다")
            scrollToBottom.tap()
            watch("jumped-\(round)", seconds: 2.5)
            XCTAssertTrue(scrollToBottom.waitForNonExistence(timeout: 3), "맨 아래면 없다")
        }
    }

    /// 화면의 보내기 버튼을 누르면 키보드가 내려간다.
    func test3SendButtonDismissesKeyboard() {
        launch()
        open("긴 작업 대화")
        send("도구 많이 해 줘")
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 3), "보낸 뒤 키보드가 내려간다")
    }

    /// 보내기 버튼으로 보낸 뒤 도구 여럿과 긴 답이 흘러오는 동안 화면이 비지 않고, 맨 아래를 따라가며 흘러오는 답이 보이고
    /// (멈춘 채 아래로 자라면 안 된다), 끝나면 답의 마지막 줄이 보인다. iPhone Duo에서 키보드가 남아 있으면 보이는 높이가
    /// 메시지 한 개보다 작아져(약 190pt) 게으른 목록이 짐작한 내용 높이가 크게 흔들리며 둘 다 깨졌다.
    func test4SentAnswerStaysVisibleAndFollowed() {
        launch()
        open("긴 작업 대화")
        send("도구 많이 해 줘")  // 도구 13개(약 5초) 뒤 긴 답이 약 10초 동안 흘러온다
        let input = el("composer.input")
        let area = messageArea()
        let answer = NSPredicate(format: "label CONTAINS %@ OR label CONTAINS %@", "단락", "500번째")
        /// 흘러오는 답의 아래끝(가장 새 글)이 입력창 위 보이는 곳에 있는지. 따라가지 않으면 아래끝이 화면 밖 아래로 자란다.
        func answerVisible() -> Bool {
            let frames = (try? chatScroll.snapshot()).map { root -> [CGRect] in
                var out: [CGRect] = []
                func walk(_ s: XCUIElementSnapshot) {
                    if s.elementType == .staticText, answer.evaluate(with: ["label": s.label]) { out.append(s.frame) }
                    s.children.forEach(walk)
                }
                walk(root)
                return out
            } ?? []
            return frames.contains { $0.maxY > area.minY + 20 && $0.maxY <= input.frame.minY }
        }
        let start = Date()
        var n = 0
        while Date().timeIntervalSince(start) < 15 {
            let shot = XCUIScreen.main.screenshot()
            let t = Date().timeIntervalSince(start)
            let blank = inkRatio(area, in: shot) < 0.002
            let lost = t > 8 && !answerVisible()  // 답이 흘러오는 중
            if blank || lost {
                let attachment = XCTAttachment(screenshot: shot)
                attachment.name = "\(blank ? "blank" : "not-following")#\(n)"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTFail(blank ? "말풍선 영역이 비었다(#\(n), \(t)초)" : "흘러오는 답이 화면에 없다(#\(n), \(t)초)")
                return
            }
            n += 1
        }
        let end = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "500번째 답변 끝")).firstMatch
        let deadline = Date().addingTimeInterval(10)
        // 답 본문은 접근성 요소 하나라(위끝은 화면 위로 멀리 나간다) 아래끝이 입력창 바로 위에 보이는지 본다.
        func endShown() -> Bool { end.exists && end.frame.maxY > area.minY + 20 && end.frame.maxY <= input.frame.minY }
        while Date() < deadline, !endShown() {
            Thread.sleep(forTimeInterval: 0.3)
        }
        let shot = XCUIScreen.main.screenshot()
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = "end"
        attachment.lifetime = .keepAlways
        add(attachment)
        XCTAssertTrue(endShown(),
                      "끝나면 답의 마지막 줄이 입력창 위에 보인다: \(end.exists ? "\(end.frame)" : "없음")")
        XCTAssertGreaterThan(inkRatio(area, in: shot), 0.002, "끝난 뒤 화면이 비지 않는다")
    }

    /// 흘러오는 중인 긴 답(`500번째 작업 결과`로 시작해 아직 `500번째 답변 끝.`이 없다). 답 본문은 접근성 요소 하나(message.assistant)라
    /// 아래끝이 가장 새 글이다. 같은 가짜 서버로 앞 테스트가 받은 끝난 답과 헷갈리지 않게 끝나지 않은 것만 찾는다.
    private var streamingAnswer: XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@ AND NOT (label CONTAINS %@)",
            "message.assistant", "500번째 작업 결과", "500번째 답변 끝")).firstMatch
    }

    /// 끝난 긴 답 중 가장 아래 것.
    private var finishedAnswer: XCUIElement {
        let all = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label CONTAINS %@",
                                                                       "message.assistant", "500번째 답변 끝"))
        return all.element(boundBy: max(0, all.count - 1))
    }

    /// 지금 보이는 가장 새 답: 흘러오는 중이면 그것, 아니면 끝난 답 중 가장 아래 것. 찾는 사이에 끝나 바뀌어도 실패하지 않게
    /// 스냅숏으로 읽는다(없으면 nil).
    private func newestAnswer() -> XCUIElementSnapshot? {
        snapshot(streamingAnswer) ?? snapshot(finishedAnswer)
    }

    /// 있으면 지금 값. 없는 요소의 snapshot()은 2초 넘게 다시 찾으므로 exists로 먼저 본다(그 사이 사라지면 nil).
    private func snapshot(_ element: XCUIElement) -> XCUIElementSnapshot? {
        element.exists ? try? element.snapshot() : nil
    }

    /// 가장 새 답의 아래끝(가장 새 글)이 입력창 위 보이는 곳에 있는지.
    private func newestShown() -> Bool {
        guard let f = newestAnswer()?.frame else { return false }
        let area = messageArea()
        return f.maxY > area.minY + 20 && f.maxY <= el("composer.input").frame.minY + 1
    }

    private func attach(_ shot: XCUIScreenshot, _ name: String) {
        let attachment = XCTAttachment(screenshot: shot)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// 화면 키보드를 내린다: 입력창 바로 위에서 키보드 안으로 끌어 내린다(대화 목록의 interactive 내리기).
    /// 손가락이 키보드에 닿기 전까지는 대화가 끌리므로, 사용자처럼 그 뒤 `맨 아래로`를 누른다.
    private func dismissKeyboardByDrag() {
        let input = el("composer.input").frame
        let window = app.windows.firstMatch.frame
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: input.midX, dy: input.minY - 24))
        let end = origin.withOffset(CGVector(dx: input.midX, dy: min(window.maxY - 20, input.maxY + 260)))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: XCUIGestureVelocity(800), thenHoldForDuration: 0.3)
    }

    /// 대화를 손가락으로 천천히 끌어 내린 뒤(내용은 위로 올라간다) 잠깐 멈췄다 뗀다(튕김 없음).
    private func dragDown(by distance: CGFloat) {
        let area = messageArea()
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = area.midX
        let y0 = max(area.minY + 30, area.midY - distance / 2)
        let start = origin.withOffset(CGVector(dx: x, dy: y0))
        let end = origin.withOffset(CGVector(dx: x, dy: y0 + distance))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    /// 대화를 손가락으로 천천히 끌어 올린 뒤(내용은 아래쪽, 더 새 메시지로 간다) 잠깐 멈췄다 뗀다(튕김 없음).
    private func dragUp(by distance: CGFloat) {
        let area = messageArea()
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let y0 = min(area.maxY - 30, area.midY + distance / 2)
        let start = origin.withOffset(CGVector(dx: area.midX, dy: y0))
        let end = origin.withOffset(CGVector(dx: area.midX, dy: y0 - distance))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
    }

    /// 답변 중 대기열에 넣을 말을 적으려 입력창을 다시 누르면(iPhone Duo에서 보이는 높이가 약 190pt로 메시지 한 개보다 작아진다)
    /// 화면이 비지 않고 맨 아래를 따라가며, 앱이 멈추지 않는다(답 글이 2초 넘게 자라지 않으면 실패). 키보드를 내렸다(끌어 내린 뒤
    /// `맨 아래로`) 답이 흘러오는 중에 다시 올려도 같다.
    func test5RefocusComposerDuringStreamingOnDuo() {
        launch()
        open("긴 작업 대화")
        send("도구 많이 해 줘")  // 보내기 버튼: 키보드가 내려간다. 도구 13개(약 5초) 뒤 긴 답이 약 10초 동안 흘러온다
        let input = el("composer.input")
        let answer = streamingAnswer
        let start = Date()
        var step = 0, n = 0
        var lastLength = 0, lastGrowth = Date(), finished = false, sawStreaming = false, refocused = Date.distantFuture
        while Date().timeIntervalSince(start) < 25, !finished {
            let t = Date().timeIntervalSince(start)
            switch step {
            case 0 where t >= 1.5: input.tap(); step = 1  // 도구 줄이 붙는 중
            case 1:  // 키보드가 올라온 뒤 곧바로 내린다(앱이 애니메이션 중이면 XCUITest 동작이 늦어 시각을 정하지 않는다)
                dismissKeyboardByDrag()
                XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 2), "끌어 내리면 키보드가 내려간다")
                tapScrollToBottomIfShown()
                step = 2
            case 2:  // 답이 흘러오는 중(내린 뒤 곧바로)
                input.tap()
                XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 2), "다시 누르면 키보드가 올라온다")
                refocused = Date()
                step = 3
            default: break
            }
            let shot = XCUIScreen.main.screenshot()
            if inkRatio(messageArea(), in: shot) < 0.002 {
                attach(shot, "blank#\(n)")
                XCTFail("말풍선 영역이 비었다(#\(n), \(t)초)")
                return
            }
            if Date().timeIntervalSince(refocused) > 1.2, t > 9 {  // 다시 올린 키보드가 자리 잡고 답이 흘러오는 중
                if !newestShown() {
                    attach(shot, "not-following#\(n)")
                    XCTFail("흘러오는 답의 끝이 입력창 위에 없다(#\(n), \(t)초): \(newestAnswer().map { "\($0.frame)" } ?? "없음")")
                    return
                }
                if scrollToBottom.exists {
                    attach(shot, "detached#\(n)")
                    XCTFail("따라가는 중인데 `맨 아래로`가 보인다(#\(n), \(t)초)")
                    return
                }
            }
            if let streaming = snapshot(answer) {
                let length = streaming.label.count
                if !sawStreaming { sawStreaming = true; lastGrowth = Date() }
                if length > lastLength { lastLength = length; lastGrowth = Date() }
            } else if sawStreaming, finishedAnswer.exists, finishedAnswer.frame.intersects(messageArea()) {
                finished = true  // 흘러오던 답이 끝나 끝난 답이 화면에 있다
            }
            if sawStreaming, !finished {
                if Date().timeIntervalSince(lastGrowth) > 2 {
                    attach(shot, "stalled#\(n)")
                    XCTFail("답 글이 2초 넘게 자라지 않는다(화면 갱신 멈춤, #\(n), \(t)초, \(lastLength)자)")
                    return
                }
            }
            n += 1
        }
        XCTAssertTrue(finished, "답이 끝까지 왔다")
        XCTAssertEqual(step, 3, "답이 흘러오는 중에 키보드를 다시 올렸다")
        XCTAssertTrue(app.keyboards.firstMatch.exists, "키보드가 올라와 있다")
        Thread.sleep(forTimeInterval: 1)
        let shot = XCUIScreen.main.screenshot()
        attach(shot, "end")
        XCTAssertTrue(newestShown(), "끝나면 답의 마지막 줄이 입력창 위에 보인다: \(finishedAnswer.frame)")
        XCTAssertGreaterThan(inkRatio(messageArea(), in: shot), 0.002)
    }

    /// 답이 흘러오는 동안 약 240pt 올려 두면 보던 행(흘러오는 답, 위끝이 화면 위에 있다)이 그 자리(±2pt)에 머물고 답은 아래로만 자라며
    /// `맨 아래로`가 보인다. 누르면 2초 안에 다시 따라간다. Duo·iPhone 17에서 240pt 위에는 질문이 아니라 답 본문이 보인다.
    func test6ScrolledUpStaysPutWhileStreaming() {
        launch()
        open("긴 작업 대화")
        send("도구 많이 해 줘")
        XCTAssertTrue(streamingAnswer.waitForExistence(timeout: 12), "답이 흘러오기 시작한다")
        Thread.sleep(forTimeInterval: 1.2)  // 턴이 접히고 답이 보인 뒤
        dragDown(by: 240)
        XCTAssertTrue(scrollToBottom.waitForExistence(timeout: 2), "올려 두면 `맨 아래로`가 보인다")
        guard let start = newestAnswer() else { return XCTFail("보던 답이 보인다") }
        let y0 = start.frame.minY, length0 = start.label.count
        let held = Date().addingTimeInterval(4)
        var length = length0
        while Date() < held {
            guard let now = newestAnswer() else { return XCTFail("보던 답이 사라졌다") }
            length = now.label.count
            if abs(now.frame.minY - y0) > 2 {
                attach(XCUIScreen.main.screenshot(), "moved")
                XCTFail("올려 둔 자리가 움직였다: \(y0) → \(now.frame.minY)")
                return
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertGreaterThan(length, length0, "그동안 답이 아래에서 자랐다")
        XCTAssertTrue(scrollToBottom.exists, "머무는 동안 `맨 아래로`가 남는다")
        tapScrollToBottomIfShown()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline, !newestShown() { Thread.sleep(forTimeInterval: 0.1) }
        XCTAssertTrue(newestShown(), "누르면 2초 안에 가장 새 글이 입력창 위에 보인다")
        let stay = Date().addingTimeInterval(3)
        while Date() < stay, streamingAnswer.exists {
            if !newestShown() {
                attach(XCUIScreen.main.screenshot(), "lost")
                XCTFail("다시 따라가지 않는다: \(newestAnswer().map { "\($0.frame)" } ?? "없음")")
                return
            }
            Thread.sleep(forTimeInterval: 0.15)
        }
        XCTAssertFalse(scrollToBottom.exists, "따라가는 중에는 없다")
    }

    /// 맨 위 근처에서 앞 페이지가 붙어도 보던 질문이 제자리(±2pt)다: 저절로 미리 받을 때(가짜 서버가 2.5초 늦게 준다)와,
    /// 첫 시도가 실패한 대화에서 맨 위의 `이전 메시지 더 보기`를 눌러 받을 때 모두.
    func test7LoadOlderNoJump() {
        launch()
        openFromList("느린 기록 페이지", showing: "느린 기록의 마지막 답")
        XCTAssertTrue(el("chat.windowInfo").waitForExistence(timeout: 5), "DEBUG 창 정보가 있다")
        var landed = 0
        for _ in 0..<20 where landed < 2 {
            guard let n0 = windowCount() else { return XCTFail("창 정보 값이 없다") }
            chatScroll.swipeDown(velocity: .fast)
            // 스크롤이 멈춘 뒤에도 아직 받는 중이어야 붙기 전 자리를 잴 수 있다.
            guard windowCount() == n0, let seen = middleQuestion() else { continue }
            // 이전 페이지는 4초 늦게 온다(쓸어 올리는 한 번보다 길다: 쓰는 도중에 붙어 재지 못하는 일이 없게).
            guard waitWindowChange(from: n0, timeout: 6) else { continue }  // 아직 맨 위 근처가 아니다
            Thread.sleep(forTimeInterval: 0.3)
            guard let y = questionMinY(seen.label) else { return XCTFail("보던 질문(\(seen.label))이 사라졌다") }
            if abs(y - seen.minY) > 2 {
                attach(XCUIScreen.main.screenshot(), "auto-moved")
                return XCTFail("저절로 앞 페이지가 붙자 보던 질문이 움직였다: \(seen.minY) → \(y)")
            }
            landed += 1
        }
        XCTAssertEqual(landed, 2, "맨 위로 올라가는 동안 앞 페이지가 저절로 두 번 붙는다")

        openFromList("끊기는 기록 페이지", showing: "끊기는 기록의 마지막 답")
        let older = app.buttons["chat.loadOlder"]
        for _ in 0..<20 where !(older.exists && older.isHittable && older.isEnabled) {
            chatScroll.swipeDown(velocity: .fast)
            Thread.sleep(forTimeInterval: 0.5)
        }
        XCTAssertTrue(older.isHittable && older.isEnabled, "저절로 받기가 실패한 뒤 맨 위에 `이전 메시지 더 보기`")
        guard let n0 = windowCount(), let seen = middleQuestion() else { return XCTFail("보던 질문이 없다") }
        older.tap()
        XCTAssertTrue(waitWindowChange(from: n0, timeout: 4), "누르면 앞 페이지가 붙는다")
        Thread.sleep(forTimeInterval: 0.3)
        guard let y = questionMinY(seen.label) else { return XCTFail("보던 질문(\(seen.label))이 사라졌다") }
        XCTAssertEqual(y, seen.minY, accuracy: 2, "눌러 앞 페이지가 붙어도 보던 질문은 제자리")
    }

    /// 창을 작게(최대 60개) 둔 1000행 대화: 끝까지 튕겨 올리면 `1번째 질문`이 보이고, 끝까지 내리면 최신 답이 보이며
    /// `맨 아래로`가 없다. 오가는 동안 화면이 비지 않고 창은 언제나 max + 한 페이지(80개) 이하다(앞·뒤 페이지를 받고 먼 쪽을
    /// 자른다. 보던 자리 앞뒤 보호 범위 때문에 못 자르면 멈춘 뒤 자르므로 max를 한 페이지까지 넘길 수 있다).
    func test8InfiniteScrollTrimRefetch() {
        launch(window: "60,40,20")
        openFromList("천 줄 대화", showing: "천 줄 대화의 마지막 답")
        XCTAssertTrue(el("chat.windowInfo").waitForExistence(timeout: 5), "DEBUG 창 정보가 있다")
        var largest = 0
        func sample(_ context: String) -> Bool {
            let shot = XCUIScreen.main.screenshot()
            if inkRatio(messageArea(), in: shot) < 0.002 {
                attach(shot, "blank-\(context)")
                XCTFail("말풍선 영역이 비었다(\(context))")
                return false
            }
            guard let n = windowCount() else { XCTFail("창 정보 값이 없다(\(context))"); return false }
            largest = max(largest, n)
            if n > 80 {
                attach(shot, "over-\(context)")
                XCTFail("창이 max + 한 페이지(80개)를 넘었다(\(context)): n=\(n)")
                return false
            }
            return true
        }
        guard sample("opened") else { return }
        let first = app.staticTexts.matching(identifier: "message.user").matching(NSPredicate(format: "label == %@", "1번째 질문")).firstMatch
        var swipes = 0
        while !(first.exists && first.isHittable), swipes < 200 {
            fling(older: true)
            swipes += 1
            guard sample("up-\(swipes)") else { return }
        }
        XCTAssertTrue(first.isHittable, "끝까지 올리면 1번째 질문이 보인다(\(swipes)번 튕김)")
        attach(XCUIScreen.main.screenshot(), "trimmed-top")
        XCTAssertTrue(scrollToBottom.exists, "맨 위에서는 `맨 아래로`가 보인다")
        let last = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "천 줄 대화의 마지막 답")).firstMatch
        swipes = 0
        while !(last.exists && last.isHittable), swipes < 200 {
            fling(older: false)
            swipes += 1
            guard sample("down-\(swipes)") else { return }
        }
        XCTAssertTrue(last.isHittable, "끝까지 내리면 최신 답이 보인다(\(swipes)번 튕김)")
        for _ in 0..<3 where scrollToBottom.exists { fling(older: false) }
        XCTAssertTrue(scrollToBottom.waitForNonExistence(timeout: 3), "최신 끝에서는 `맨 아래로`가 없다")
        guard sample("end") else { return }
        XCTAssertGreaterThan(largest, 40, "창이 자라고 잘리며 오갔다")
    }

    /// 검색 결과(`(검색표식)`: 첫 페이지 밖의 질문)를 열면 창을 그 주변 한 페이지로 바꾸고(around), 그 질문이 보이는 영역
    /// 가운데(±25%)에 강조되어 서고, 3초 동안
    /// 맨 아래로 끌려가지 않으며 `맨 아래로`가 보인다(창 아래에 더 새 메시지). 누르면 최신 끝으로 간다.
    func test9SearchJumpCentersAndHolds() {
        launch()
        chatTab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("(검색표식)")
        let hit = el("search.message")
        XCTAssertTrue(hit.waitForExistence(timeout: 10), "검색 결과")
        hit.tap()
        // 강조는 1.5초뿐인데 요소를 찾는 데만 1~2초가 걸린다: 누른 직후부터 화면을 이어 찍어 두고, 자리를 안 뒤에 그 띠를 본다.
        var early: [XCUIScreenshot] = []
        let capture = Date().addingTimeInterval(2.5)
        while Date() < capture {
            early.append(XCUIScreen.main.screenshot())
            Thread.sleep(forTimeInterval: 0.15)
        }
        let target = app.staticTexts.matching(identifier: "message.user")
            .matching(NSPredicate(format: "label CONTAINS %@", "(검색표식)")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 10), "검색한 질문이 보인다")
        guard let f0 = snapshot(target)?.frame else { return XCTFail("검색한 질문이 사라졌다") }
        let top = app.navigationBars.firstMatch.frame.maxY, bottom = el("composer.input").frame.minY
        let mid = (top + bottom) / 2, band = (bottom - top) * 0.25
        XCTAssertEqual(f0.midY, mid, accuracy: band, "보이는 영역 가운데(±25%)")
        guard let n = windowCount() else { return XCTFail("DEBUG 창 정보가 없다") }
        XCTAssertLessThanOrEqual(n, 60, "창은 검색한 질문 주변 한 페이지(around)다: 거기까지의 모든 페이지를 받지 않는다")
        // 강조: 말풍선 왼쪽 빈 띠가 강조색을 띠었다가 1.5초 뒤 바탕으로 돌아온다.
        let strip = CGRect(x: 22, y: f0.midY - 6, width: max(4, f0.minX - 30), height: 12)
        let deadline = Date().addingTimeInterval(3)
        var drift: CGFloat = 0
        while Date() < deadline {
            guard let f = snapshot(target)?.frame else { return XCTFail("3초 안에 검색한 질문이 사라졌다(맨 아래로 끌림)") }
            drift = max(drift, abs(f.minY - f0.minY))
            Thread.sleep(forTimeInterval: 0.25)
        }
        XCTAssertLessThanOrEqual(drift, 4, "3초 동안 그 자리에 머문다")
        let plain = meanColor(strip, in: XCUIScreen.main.screenshot())
        func distance(_ shot: XCUIScreenshot) -> Double {
            let c = meanColor(strip, in: shot)
            return abs(c.0 - plain.0) + abs(c.1 - plain.1) + abs(c.2 - plain.2)
        }
        guard let brightest = early.max(by: { distance($0) < distance($1) }) else { return XCTFail("이동 직후 화면이 없다") }
        attach(brightest, "jumped")
        XCTAssertGreaterThan(distance(brightest), 12, "처음에는 강조, 1.5초 뒤 사라진다: 바탕 \(plain)")
        XCTAssertTrue(scrollToBottom.exists, "창 아래에 더 새 메시지가 있어 `맨 아래로`가 보인다")
        scrollToBottom.tap()
        let newest = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "message.assistant", "번째 답변 끝"))
        func latestShown() -> Bool {
            let input = el("composer.input").frame
            for i in 0..<newest.count {
                if let f = snapshot(newest.element(boundBy: i))?.frame, f.maxY <= input.minY + 1, f.maxY > top + 20 { return true }
            }
            return false
        }
        let end = Date().addingTimeInterval(4)
        while Date() < end, !(latestShown() && !scrollToBottom.exists) { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertTrue(latestShown(), "누르면 최신 답의 끝이 입력창 위에 보인다")
        XCTAssertFalse(scrollToBottom.exists, "최신 끝에서는 `맨 아래로`가 없다")
    }

    /// 검색 결과로 연 대화(최신에 붙지 않은 창)를 떠났다 돌아와도 메시지가 보인다: 떠날 때 그 창은 지워지고,
    /// 돌아오면 여느 대화처럼 최신부터 다시 연다. 목록도 맨 아래에 선다: 최신 답의 끝이 입력창 위에 보이고 `맨 아래로`는 없다
    /// (옛 자리의 숫자 오프셋을 새 창에 끼워 맞춰 가운데쯤에 서지 않는다).
    func test10SearchJumpSurvivesLeavingAndReturning() {
        launch()
        chatTab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("(검색표식)")
        let hit = el("search.message")
        XCTAssertTrue(hit.waitForExistence(timeout: 10), "검색 결과")
        hit.tap()
        let target = app.staticTexts.matching(identifier: "message.user")
            .matching(NSPredicate(format: "label CONTAINS %@", "(검색표식)")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 10), "검색한 질문이 보인다")
        Thread.sleep(forTimeInterval: 2.5)  // 이동 알림이 사라진 뒤
        let home = app.buttons.matching(NSPredicate(format: "label == %@", "홈")).firstMatch
        XCTAssertTrue(home.waitForExistence(timeout: 5))
        home.tap()
        Thread.sleep(forTimeInterval: 1)
        chatTab.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10), "대화 화면으로 돌아왔다")
        let anyMessage = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ OR identifier == %@", "message.user", "message.assistant")).firstMatch
        XCTAssertTrue(anyMessage.waitForExistence(timeout: 10), "돌아오면 메시지가 있다")
        Thread.sleep(forTimeInterval: 0.5)
        let shot = XCUIScreen.main.screenshot()
        if inkRatio(messageArea(), in: shot) < 0.002 {
            attach(shot, "blank-after-return")
            XCTFail("돌아오니 말풍선 영역이 비었다")
        }
        let top = app.navigationBars.firstMatch.frame.maxY
        let newest = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier == %@ AND label CONTAINS %@", "message.assistant", "60번째 답변 끝"))
        func latestShown() -> Bool {
            let input = el("composer.input").frame
            for i in 0..<newest.count {
                if let f = snapshot(newest.element(boundBy: i))?.frame, f.maxY <= input.minY + 1, f.maxY > top + 20 { return true }
            }
            return false
        }
        let end = Date().addingTimeInterval(5)
        while Date() < end, !(latestShown() && !scrollToBottom.exists) { Thread.sleep(forTimeInterval: 0.2) }
        if !latestShown() { attach(XCUIScreen.main.screenshot(), "position-after-return") }
        XCTAssertTrue(latestShown(), "돌아오면 최신 답의 끝이 입력창 위에 보인다")
        XCTAssertFalse(scrollToBottom.exists, "최신 끝이라 `맨 아래로`가 없다")

        // 한 번 더: 위로 멀리 올라가 앞 페이지를 받은 뒤(보던 행이 최신 한 페이지 밖) 떠났다 돌아온다. 떠날 때 창을 최신
        // 한 페이지로 줄이며 보던 행이 잘려 나간다: 목록은 남은 창의 맨 위가 아니라 최신 끝에 선다.
        for _ in 0..<6 {
            fling(older: true)
            Thread.sleep(forTimeInterval: 1.2)
        }
        XCTAssertGreaterThan(windowCount() ?? 0, 60, "앞 페이지를 받았다(보던 행이 최신 한 페이지 밖)")
        XCTAssertFalse(latestShown())
        home.tap()
        Thread.sleep(forTimeInterval: 1)
        chatTab.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10), "대화 화면으로 다시 돌아왔다")
        let again = Date().addingTimeInterval(5)
        while Date() < again, !(latestShown() && !scrollToBottom.exists) { Thread.sleep(forTimeInterval: 0.2) }
        if !latestShown() { attach(XCUIScreen.main.screenshot(), "position-after-second-return") }
        XCTAssertTrue(latestShown(), "다시 돌아와도 최신 답의 끝이 입력창 위에 보인다")
        XCTAssertFalse(scrollToBottom.exists, "다시 돌아와도 `맨 아래로`가 없다")
    }

    /// 펼친 도구 카드는 화면 밖으로 멀리 갔다 돌아와도 펼친 그대로다(최종 검토 I2): 목록은 화면을 벗어난 셀을 다른 행에
    /// 다시 쓰므로 카드의 펼침은 화면이 기억한다. 맨 아래 답 위의 묶음을 펼치고 그 안 도구 카드 하나를 펼친 뒤, 위로 멀리
    /// 튕겼다가 `맨 아래로`로 돌아와 같은 카드를 다시 찾는다.
    func test13ExpandedToolCardSurvivesScrollingAway() {
        launch()
        open("긴 작업 대화")
        func inArea(_ id: String, containing text: String? = nil) -> XCUIElementSnapshot? {
            let area = messageArea()
            guard let root = try? chatScroll.snapshot() else { return nil }
            var found: XCUIElementSnapshot?
            func walk(_ s: XCUIElementSnapshot) {
                if found == nil, s.identifier == id, text.map({ s.label.contains($0) }) ?? true,
                   s.frame.minY > area.minY + 10, s.frame.maxY < area.maxY - 10 { found = s }
                s.children.forEach(walk)
            }
            walk(root)
            return found
        }
        // 도구가 든 묶음(생각 과정만 묶인 줄은 펼쳐도 도구 카드가 없다).
        var group = inArea("turn.activity", containing: "도구")
        for _ in 0..<12 where group == nil {
            dragDown(by: 220)
            group = inArea("turn.activity", containing: "도구")
        }
        guard let header = group else { return XCTFail("도구 묶음이 보이지 않는다") }
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: header.frame.midX, dy: header.frame.midY)).tap()
        Thread.sleep(forTimeInterval: 0.8)  // 펼치기 애니메이션
        var card = inArea("message.tool")
        for _ in 0..<6 where card == nil {
            dragUp(by: 160)  // 펼친 내용이 묶음 줄 아래로 늘어난다: 조금씩 올려 본다
            card = inArea("message.tool")
        }
        guard let tool = card else { return XCTFail("펼친 묶음 안의 도구 카드가 보이지 않는다") }
        let label = tool.label
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: tool.frame.midX, dy: tool.frame.midY)).tap()
        let same = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == %@ AND label == %@",
                                                                        "message.tool", label)).firstMatch
        let opened = Date().addingTimeInterval(3)
        while Date() < opened, snapshot(same)?.value as? String != "펼침" { Thread.sleep(forTimeInterval: 0.2) }
        XCTAssertEqual(snapshot(same)?.value as? String, "펼침", "눌러 펼쳤다")
        for _ in 0..<3 {
            fling(older: true)
            Thread.sleep(forTimeInterval: 1.2)
        }
        XCTAssertNil(inArea("message.tool"), "카드가 화면 밖으로 갔다")
        tapScrollToBottomIfShown()
        let back = Date().addingTimeInterval(4)
        while Date() < back, scrollToBottom.exists { Thread.sleep(forTimeInterval: 0.2) }
        // 맨 아래에서 그 묶음까지는 긴 답 둘(15번째·14번째)을 지나야 한다.
        var again: XCUIElementSnapshot?
        for _ in 0..<30 {
            if let s = snapshot(same), s.frame.minY > messageArea().minY, s.frame.maxY < messageArea().maxY { again = s; break }
            dragDown(by: 260)
        }
        guard let returned = again else { return XCTFail("돌아와서 그 도구 카드를 찾지 못했다") }
        XCTAssertEqual(returned.value as? String, "펼침", "멀리 갔다 돌아와도 펼친 그대로")
    }

    /// 보관된 대화를 검색 결과로 열어도 찾은 질문이 강조되어 서고 그대로 남는다. 보관된 대화는 화면이 보관 목록을 먼저 받느라
    /// 검색 이동이 시작된 뒤에야 대화 열기 차례가 온다: 그때 따로 열면 늦게 닿은 최신 페이지가 찾아 둔 창을 덮는다
    /// (가짜 서버가 이 대화의 두 번째 최신 페이지 요청을 3초 늦춘다).
    func test11SearchJumpIntoArchivedChatKeepsTheTarget() {
        launch()
        chatTab.tap()
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        field.typeText("(보관표식)")
        let hit = el("search.message")
        XCTAssertTrue(hit.waitForExistence(timeout: 10), "검색 결과")
        hit.tap()
        var early: [XCUIScreenshot] = []
        let capture = Date().addingTimeInterval(3.5)
        while Date() < capture {
            early.append(XCUIScreen.main.screenshot())
            Thread.sleep(forTimeInterval: 0.15)
        }
        let target = app.staticTexts.matching(identifier: "message.user")
            .matching(NSPredicate(format: "label CONTAINS %@", "(보관표식)")).firstMatch
        XCTAssertTrue(target.waitForExistence(timeout: 10), "검색한 질문이 보인다")
        guard let f0 = snapshot(target)?.frame else { return XCTFail("검색한 질문이 사라졌다") }
        // 늦은 최신 페이지가 닿을 때(누른 뒤 약 3초)를 지나서도 그 자리에 있다.
        let deadline = Date().addingTimeInterval(4)
        while Date() < deadline {
            guard let f = snapshot(target)?.frame else { return XCTFail("검색한 질문이 사라졌다(창이 최신 페이지로 덮였다)") }
            XCTAssertEqual(f.minY, f0.minY, accuracy: 4, "그 자리에 머문다")
            Thread.sleep(forTimeInterval: 0.25)
        }
        let strip = CGRect(x: 22, y: f0.midY - 6, width: max(4, f0.minX - 30), height: 12)
        let plain = meanColor(strip, in: XCUIScreen.main.screenshot())
        let brightest = early.map { shot -> Double in
            let c = meanColor(strip, in: shot)
            return abs(c.0 - plain.0) + abs(c.1 - plain.1) + abs(c.2 - plain.2)
        }.max() ?? 0
        XCTAssertGreaterThan(brightest, 12, "처음에는 강조된다")
        XCTAssertTrue(scrollToBottom.exists, "창 아래에 더 새 메시지가 있어 `맨 아래로`가 보인다")
    }

    /// VoiceOver 순서 점검: 대화 목록의 접근성 요소가 화면 위에서 아래 순서로 나열되고, 같은 id가 겹치지 않는다.
    /// 접근성 감사(요소 설명)도 목록 안 요소에 대해 돌린다.
    func test12AccessibilityOrderIsTopToBottom() throws {
        launch()
        openFromList("리포트 서버 따로 띄우기", showing: "네, 알겠습니다")
        guard let root = try? chatScroll.snapshot() else { return XCTFail("대화 목록 스냅숏 없음") }
        var ys: [(String, CGFloat)] = []
        func walk(_ s: XCUIElementSnapshot) {
            if s.identifier.hasPrefix("message.") || s.identifier.hasPrefix("group.") || s.identifier == "turn.activity" {
                ys.append((s.identifier + ":" + s.label.prefix(12), s.frame.minY))
            }
            s.children.forEach(walk)
        }
        walk(root)
        XCTAssertGreaterThanOrEqual(ys.count, 2, "보이는 요소가 둘 이상")
        for (a, b) in zip(ys, ys.dropFirst()) {
            XCTAssertLessThanOrEqual(a.1, b.1 + 1, "접근성 순서가 화면 순서와 같다: \(a.0) \(a.1) → \(b.0) \(b.1)")
        }
        try app.performAccessibilityAudit(for: .sufficientElementDescription) { issue in
            // 시스템 막대·탭 레일 요소는 이 목록의 범위가 아니다.
            let id = issue.element?.identifier ?? ""
            return !(id.hasPrefix("message.") || id.hasPrefix("chat.") || id.hasPrefix("composer.") || id.hasPrefix("group."))
        }
    }

    /// 스크린숏 영역의 평균 색(0–255).
    private func meanColor(_ area: CGRect, in shot: XCUIScreenshot) -> (Double, Double, Double) {
        guard let cg = shot.image.cgImage else { return (0, 0, 0) }
        let scale = CGFloat(cg.width) / app.windows.firstMatch.frame.width
        let rect = CGRect(x: area.minX * scale, y: area.minY * scale, width: area.width * scale, height: area.height * scale).integral
        guard let crop = cg.cropping(to: rect) else { return (0, 0, 0) }
        let w = crop.width, h = crop.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = pixels.withUnsafeMutableBytes { buffer -> Bool in
            guard let ctx = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(crop, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn, w * h > 0 else { return (0, 0, 0) }
        var r = 0.0, g = 0.0, b = 0.0
        for i in 0..<(w * h) {
            r += Double(pixels[i * 4]); g += Double(pixels[i * 4 + 1]); b += Double(pixels[i * 4 + 2])
        }
        let n = Double(w * h)
        return (r / n, g / n, b / n)
    }
}

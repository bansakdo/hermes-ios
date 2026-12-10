// 구현 목적: Duo 안쪽 화면 채팅 목록(세로 `채팅 목록` 원·왼쪽 가장자리 쓸기, 가로 폭 조절·접기) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 가짜 서버(127.0.0.1)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 TEST_RUNNER_HERMES_SHOT_DIR,
// TEST_RUNNER_HERMES_SHOT_PREFIX=inner일 때만 돈다. 안쪽 화면(약 668×949) 크기의 시뮬레이터가 없어(시뮬레이터 iPhone Duo는 바깥 화면)
// DEBUG 실행 인자 `-HermesForceDuoInner`로 가로로 돌 수 있는 큰 아이폰(iPhone 18 Pro Max 등)을 안쪽 화면으로 띄운다. 세로는 실제 안쪽
// 화면처럼 ···가 제목 줄에 남는 배치다. 끄는 중 화면은 테스트가 drag-start.txt를 쓴 뒤 밖에서 simctl로 찍는다.
import XCTest

final class ChatListResizeScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var prefix = ""
    private var server = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let prefix = env["HERMES_SHOT_PREFIX"],
              prefix == "inner" else {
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

    private func shot(_ name: String, wait: TimeInterval = 1.5) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")))
    }

    private func note(_ name: String, _ text: String) {
        try? text.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name), atomically: true, encoding: .utf8)
    }

    private func row(_ title: String) -> XCUIElement {
        app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", title)).firstMatch
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// 창 왼쪽 끝(x = 1)에서 오른쪽으로 쓸기.
    private func edgeSwipe() {
        let window = app.windows.firstMatch
        let y = window.frame.height * 0.55
        let start = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 1, dy: y))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 180, dy: 0)))
        Thread.sleep(forTimeInterval: 0.8)
    }

    func testChatListScreens() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launchArguments = ["-HermesForceDuoInner"]
        app.launch()
        let tab = app.tabBars.buttons["채팅"].firstMatch
        if tab.waitForExistence(timeout: 15) { tab.tap() } else { app.buttons["채팅"].firstMatch.tap() }
        XCTAssertTrue(row("앱 출시 일정 정리").waitForExistence(timeout: 15))
        // 세로, 고른 대화 없음: 내용 폭 전체의 그냥 목록(떠 있는 목록·막 없음).
        XCTAssertTrue(el("chatList.full").waitForExistence(timeout: 5), "고른 대화가 없으면 전체 목록")
        XCTAssertFalse(el("chatList.overlay").exists, "떠 있는 목록이 아니다")
        XCTAssertFalse(el("chatList.scrim").exists, "막이 없다")
        let full = el("chatList.full").frame
        let window = app.windows.firstMatch.frame
        note("inner-portrait-empty-full.txt", "full=\(full) window=\(window)")
        XCTAssertGreaterThanOrEqual(full.width, window.width - 1, "내용 폭 전체")
        shot("inner-portrait-empty-full")
        // 빈 상태로 가로(옆 목록) → 세로: 다시 전체 목록.
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(el("chatSplit.empty").waitForExistence(timeout: 3), "가로 빈 상태: 옆 목록 + 빈 상태")
        XCTAssertTrue(row("서버 점검").isHittable)
        XCUIDevice.shared.orientation = .portrait
        Thread.sleep(forTimeInterval: 2)
        XCTAssertTrue(el("chatList.full").waitForExistence(timeout: 3), "세로로 돌아오면 다시 전체 목록")
        row("앱 출시 일정 정리").tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertFalse(el("chatList.full").exists, "대화를 고르면 전체 목록이 빠진다")
        portraitButton()
        do {
            shot("inner-portrait-closed")
            // 가장자리 띠 안에서 시작한 세로 끌기로는 목록이 열리지 않는다.
            let window = app.windows.firstMatch
            let start = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 6, dy: window.frame.height * 0.7))
            start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 20, dy: -window.frame.height * 0.4)))
            Thread.sleep(forTimeInterval: 1)
            XCTAssertFalse(el("chatList.overlay").exists, "세로 끌기로는 목록이 열리지 않는다")
            edgeSwipe()
            XCTAssertTrue(el("chatList.overlay").waitForExistence(timeout: 3), "왼쪽 가장자리 쓸기로 떠 있는 목록이 열린다")
            shot("inner-portrait-swipe-open", wait: 1)
            app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()  // 막을 눌러 닫는다
            Thread.sleep(forTimeInterval: 0.8)
            XCTAssertFalse(el("chatList.overlay").exists, "막을 누르면 닫힌다")
        }
        landscape()
    }

    /// 세로 `채팅 목록` 원: 제목 줄 왼쪽 끝, 막대 안, 제목과 겹치지 않음, 눌림 44pt.
    private func portraitButton() {
        let button = el("chat.listButton")
        XCTAssertTrue(button.waitForExistence(timeout: 3), "세로 `채팅 목록` 원")
        let frame = button.frame
        let bar = app.navigationBars.firstMatch.frame
        let title = el("chat.title").frame
        note("\(prefix)-portrait-button.txt", "button=\(frame) bar=\(bar) title=\(title) window=\(app.windows.firstMatch.frame)")
        XCTAssertGreaterThanOrEqual(frame.minX, 0, "화면 안")
        XCTAssertLessThan(frame.minX, 30, "왼쪽 끝")
        XCTAssertGreaterThanOrEqual(frame.minY, bar.minY - 1)
        XCTAssertLessThanOrEqual(frame.maxY, bar.maxY + 1)
        XCTAssertFalse(frame.intersects(title), "제목과 겹치지 않음")
        XCTAssertGreaterThanOrEqual(frame.width, 44)
    }

    /// 가로 옆 목록: 기본 → 끄는 중(밖에서 캡처) → 끈 뒤 → 접힘 → 가장자리 쓸기로 다시 붙임 → 원으로 접고 원으로 다시 붙임.
    private func landscape() {
        XCUIDevice.shared.orientation = .landscapeLeft
        Thread.sleep(forTimeInterval: 2)
        let window = app.windows.firstMatch.frame
        XCTAssertGreaterThan(window.width, window.height, "가로로 돌았다(\(window.size))")
        if !el("chatList.collapse").exists, el("chat.listButton").exists { el("chat.listButton").tap() }  // 앞 실행이 접어 둔 경우
        let handle = el("chatList.resizeHandle")
        XCTAssertTrue(handle.waitForExistence(timeout: 3), "경계 손잡이")
        XCTAssertTrue(el("chatList.collapse").exists, "목록 머리의 접기 원")
        XCTAssertFalse(el("chat.listButton").exists, "목록이 붙어 있으면 제목 줄 원은 없다")
        XCTAssertEqual(handle.value as? String, "260포인트", "기본 폭(새로 설치한 앱)")
        let before = handle.frame.midX
        note("inner-landscape-default.txt", "handle=\(handle.frame) value=\(handle.value ?? "") window=\(window)")
        shot("inner-landscape-default")
        // 손잡이 자리의 세로 끌기는 폭을 바꾸지 않는다(그 자리 대화 스크롤로 간다).
        let vertical = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.2))
        vertical.press(forDuration: 0.05, thenDragTo: vertical.withOffset(CGVector(dx: 4, dy: 90)))
        Thread.sleep(forTimeInterval: 0.8)
        XCTAssertEqual(handle.value as? String, "260포인트", "세로 끌기로는 폭이 그대로")
        let start = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        note("drag-start.txt", "start")
        start.press(forDuration: 0.3, thenDragTo: start.withOffset(CGVector(dx: 80, dy: 0)), withVelocity: .slow,
                    thenHoldForDuration: 4)
        Thread.sleep(forTimeInterval: 0.8)
        let after = handle.frame.midX
        note("inner-landscape-after.txt", "before=\(before) after=\(after) value=\(handle.value ?? "")")
        XCTAssertGreaterThan(after, before + 40, "끌어서 넓어졌다")
        shot("inner-landscape-after-drag")
        let start2 = handle.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start2.press(forDuration: 0.3, thenDragTo: start2.withOffset(CGVector(dx: -260, dy: 0)))
        Thread.sleep(forTimeInterval: 1)
        XCTAssertFalse(el("chatList.resizeHandle").exists, "최소보다 60pt 넘게 좁히면 접힌다")
        let expand = el("chat.listButton")
        XCTAssertTrue(expand.waitForExistence(timeout: 3), "접히면 대화 제목 줄에 원")
        XCTAssertEqual(expand.label, "채팅 목록 펼치기")
        shot("inner-landscape-collapsed")
        edgeSwipe()
        XCTAssertTrue(el("chatList.resizeHandle").waitForExistence(timeout: 3), "가장자리 쓸기로 다시 붙는다")
        el("chatList.collapse").tap()
        XCTAssertTrue(el("chat.listButton").waitForExistence(timeout: 3), "접기 원")
        el("chat.listButton").tap()
        XCTAssertTrue(el("chatList.resizeHandle").waitForExistence(timeout: 3), "펼치기 원")
        shot("inner-landscape-redocked", wait: 1)
    }
}

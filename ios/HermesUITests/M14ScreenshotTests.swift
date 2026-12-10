// 구현 목적: M14 Task 2 입력창(보내기 자리의 음성 통화·강조색 보내기·한 줄 모델 칩)과 맨 아래로 버튼 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(긴 모델 이름 대화·긴 대화)에서만 돈다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER,
// 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M14ScreenshotTests: XCTestCase {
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
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] }
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["채팅"].waitForExistence(timeout: 15))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func open(_ title: String) {
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
    }

    /// 빈 입력창: 마이크 · 음성 통화(보내기 자리). 글을 쓰면 같은 자리가 강조색 보내기.
    func test1CallButtonThenAccentSend() {
        launch()
        open("배포 지연 로그 분석")
        let call = app.buttons["composer.voiceCall"]
        XCTAssertTrue(call.waitForExistence(timeout: 5), "빈 입력창: 보내기 자리에 음성 통화")
        XCTAssertEqual(call.label, "음성 통화")
        XCTAssertFalse(app.buttons["composer.send"].exists)
        let mic = app.buttons["composer.mic"]
        XCTAssertLessThan(mic.frame.maxX, call.frame.minX + 1, "마이크 · 통화 순")
        let chip = app.buttons["chat.modelChip"]
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        XCTAssertEqual(chip.label, "gpt-6.2-sol · medium")
        XCTAssertEqual(chip.frame.midY, call.frame.midY, accuracy: 4, "칩과 원들이 한 줄")
        shot("composer-call")
        let slotX = call.frame.midX
        // 통화 화면은 M14CallScreenshotTests가 가짜 엔진으로 확인한다(여기서 누르면 마이크 권한을 묻는다).
        let input = el("composer.input")
        input.tap()
        input.typeText("어제 9시 로그도 같이 봐 줘")
        let send = app.buttons["composer.send"]
        XCTAssertTrue(send.waitForExistence(timeout: 5), "글이 생기면 보내기")
        XCTAssertFalse(call.exists)
        XCTAssertEqual(send.frame.midX, slotX, accuracy: 2, "같은 자리")
        shot("composer-send")
    }

    /// 긴 모델 이름: 한 줄 칩에서 모델 이름 끝만 줄고(` · high`는 그대로), 원들은 같은 줄에 남는다.
    func test2LongModelChip() {
        launch()
        open("코드 리뷰")
        let chip = app.buttons["chat.modelChip"]
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        // 설정을 받아 오면 칩이 긴 모델 이름으로 바뀐다.
        expectation(for: NSPredicate(format: "label == %@", "claude-opus-5-5-thinking-preview · high"), evaluatedWith: chip)
        waitForExpectations(timeout: 10)
        XCTAssertEqual(chip.label, "claude-opus-5-5-thinking-preview · high", "VoiceOver는 줄이지 않은 전체를 읽는다")
        let call = app.buttons["composer.voiceCall"]
        XCTAssertTrue(call.exists)
        XCTAssertEqual(chip.frame.midY, call.frame.midY, accuracy: 4, "칩을 줄여 한 줄에 둔다")
        XCTAssertLessThan(chip.frame.maxX, app.buttons["composer.mic"].frame.minX + 1)
        XCTAssertLessThan(chip.frame.height, 50, "칩은 한 줄")
        shot("model-chip-long")
    }

    /// 큰 글씨(AX3): 칩이 최소 너비로도 안 들어가면 원들이 아랫줄로 내려가고 칩은 여전히 한 줄.
    func test3LargeTextLongModelChip() {
        launch(largeText: true)
        open("코드 리뷰")
        let chip = app.buttons["chat.modelChip"]
        XCTAssertTrue(chip.waitForExistence(timeout: 5))
        expectation(for: NSPredicate(format: "label == %@", "claude-opus-5-5-thinking-preview · high"), evaluatedWith: chip)
        waitForExpectations(timeout: 10)
        let call = app.buttons["composer.voiceCall"]
        XCTAssertTrue(call.exists)
        XCTAssertLessThanOrEqual(chip.frame.maxY, call.frame.minY + 4, "원들은 아랫줄")
        shot("large-model-chip-long")
    }

    /// 위로 올리면 입력창 위 가운데에 `맨 아래로`. 누르면 맨 아래로 가고 버튼이 사라진다.
    func test4ScrollToBottom() {
        launch()
        open("NAS 마운트 점검 기록")
        let last = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "장애가 지속될 때만")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        let button = app.buttons["chat.scrollToBottom"]
        XCTAssertFalse(button.exists, "맨 아래에서는 없다")
        for _ in 0..<4 where !button.exists {
            el("chat.scroll").swipeDown(velocity: .slow)
        }
        XCTAssertTrue(button.waitForExistence(timeout: 3), "위로 올리면 나타난다")
        XCTAssertEqual(button.label, "맨 아래로")
        XCTAssertEqual(button.frame.midX, app.windows.firstMatch.frame.midX, accuracy: 2, "가운데")
        XCTAssertLessThanOrEqual(button.frame.maxY, el("composer.input").frame.minY, "입력창 위")
        shot("scroll-to-bottom")
        button.tap()
        XCTAssertTrue(button.waitForNonExistence(timeout: 3), "맨 아래에 닿으면 사라진다")
        XCTAssertTrue(last.isHittable, "마지막 메시지가 보인다")
    }

    /// 맨 아래에서 마지막 행(대기 메시지)을 취소해 지워도 `맨 아래로`가 남지 않는다.
    func test5CancelLastQueuedRowKeepsButtonHidden() {
        launch()
        open("대기열 취소 확인")
        let cancel = app.buttons["message.cancelQueued"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1)
        let button = app.buttons["chat.scrollToBottom"]
        XCTAssertFalse(button.exists, "맨 아래에서는 없다")
        cancel.tap()
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5), "대기 메시지가 지워진다")
        Thread.sleep(forTimeInterval: 1.5)
        XCTAssertFalse(button.exists, "마지막 행이 지워져도 맨 아래면 없다")
    }

    /// 위로 끝까지 올리면 앞 페이지가 저절로 붙어 첫 질문이 보이고, 다시 끝까지 내리면 `맨 아래로`가 사라진다.
    /// (`이전 메시지 더 보기` 버튼은 저절로 받기와 함께 남지만 늘 누를 수 있는 것은 아니라 누르지 않는다.)
    func test6LoadOlderThenScrollDown() {
        launch()
        open("긴 기록 페이지")
        let last = app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "70번째 답변")).firstMatch
        XCTAssertTrue(last.waitForExistence(timeout: 10))
        let first = app.staticTexts.matching(NSPredicate(format: "label == %@", "1번째 질문")).firstMatch
        for _ in 0..<40 where !first.isHittable { el("chat.scroll").swipeDown(velocity: .fast) }
        XCTAssertTrue(first.isHittable, "위로 끝까지 올리면 앞 페이지가 붙어 첫 질문이 보인다")
        let button = app.buttons["chat.scrollToBottom"]
        XCTAssertTrue(button.exists, "위에 있으니 보인다")
        for _ in 0..<40 where !last.isHittable { el("chat.scroll").swipeUp(velocity: .fast) }
        XCTAssertTrue(last.isHittable, "끝까지 내리면 마지막 메시지가 보인다")
        for _ in 0..<3 where button.exists { el("chat.scroll").swipeUp(velocity: .fast) }  // 끝에 닿을 때까지
        XCTAssertTrue(button.waitForNonExistence(timeout: 3), "맨 아래면 없다")
    }
}

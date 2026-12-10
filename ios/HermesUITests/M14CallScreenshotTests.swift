// 구현 목적: M14 Task 4 통화 화면(듣는 중·확인 중·말하는 중·동시에)·글로 보기 띠·끝난 뒤 대화·설정 › 음성 통화 캡처 전용 테스트.
// 환경 변수가 없으면 건너뛴다. 가짜 서버(127.0.0.1)와 Debug 전용 가짜 통화 엔진(`-HermesVoiceCallDemo <상황>`)으로만 돈다:
// 마이크·음성 인식·실제 게이트웨이는 쓰지 않는다. 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR,
// 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M14CallScreenshotTests: XCTestCase {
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

    private func launch(demo: String? = nil) {
        app = XCUIApplication()
        if let demo { app.launchArguments += ["-HermesVoiceCallDemo", demo] }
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

    private func text(containing part: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", part)).firstMatch
    }

    private func waitForLabel(_ element: XCUIElement, _ label: String, timeout: TimeInterval = 10) {
        expectation(for: NSPredicate(format: "label == %@", label), evaluatedWith: element)
        waitForExpectations(timeout: timeout)
    }

    /// 프로필 대화(기본은 업무 개발)를 열고 통화 버튼을 누른다.
    private func openCall(_ title: String = "배포 지연 로그 분석", shootStart: Bool = false) {
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", title)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        let call = app.buttons["composer.voiceCall"]
        XCTAssertTrue(call.waitForExistence(timeout: 10))
        if shootStart { shot("call-start") }
        call.tap()
        XCTAssertTrue(el("call.waveform").waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["call.end"].exists)
        XCTAssertEqual(app.buttons["call.mute"].label, "음소거")
        XCTAssertEqual(app.buttons["call.end"].label, "끝내기")
        XCTAssertEqual(app.buttons["call.showChat"].label, "글로 보기")
    }

    /// 듣는 중(아래 막대·내 말 자막) → 글로 보기 띠 → 띠로 돌아오기 → 끝내기.
    func test1ListeningThenBanner() {
        launch(demo: "listening")
        openCall(shootStart: true)
        waitForLabel(el("call.waveform"), "듣는 중")
        XCTAssertTrue(el("call.title").label == "업무 개발", "프로필 대화는 프로필 이름")
        XCTAssertTrue(text(containing: "9시 정각에 큐가").waitForExistence(timeout: 5), "내 말이 자막으로")
        XCTAssertFalse(app.staticTexts["듣는 중"].exists, "상태 글씨는 없다")
        shot("call-listening")

        app.buttons["call.showChat"].tap()
        let banner = app.buttons["call.banner"]
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "글로 보기: 대화 위에 띠")
        XCTAssertTrue(banner.label.hasPrefix("통화 중 0:"), banner.label)
        XCTAssertTrue(el("composer.input").exists, "대화 화면이 보인다")
        let mic = app.buttons["composer.mic"]
        XCTAssertTrue(mic.exists)
        XCTAssertFalse(mic.isEnabled, "통화 중에는 받아쓰기가 꺼진다(오디오 세션을 지킨다)")
        shot("call-banner")
        // 대화를 떠나도(목록·다른 탭) 띠가 남아 통화가 켜져 있음을 알리고 돌아갈 수 있다.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        XCTAssertTrue(app.staticTexts.matching(identifier: "conversation.title").firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(banner.exists, "대화 목록에도 띠")
        app.tabBars.buttons["홈"].tap()
        XCTAssertTrue(banner.waitForExistence(timeout: 5), "다른 탭에도 띠")
        shot("call-banner-home")
        banner.tap()
        XCTAssertTrue(el("call.waveform").waitForExistence(timeout: 5), "띠를 누르면 통화 화면으로")
        app.buttons["call.end"].tap()
        XCTAssertTrue(banner.waitForNonExistence(timeout: 5), "끝나면 띠가 사라진다")
        app.tabBars.buttons["채팅"].tap()
        let row = app.staticTexts.matching(identifier: "conversation.title")
            .matching(NSPredicate(format: "label == %@", "배포 지연 로그 분석")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["composer.mic"].isEnabled, "끝나면 받아쓰기를 다시 쓸 수 있다")
        XCTAssertTrue(text(containing: "음성 통화 시작").waitForExistence(timeout: 5))
        XCTAssertTrue(text(containing: "음성 통화 · ").waitForExistence(timeout: 5))
    }

    /// 확인 중: 막대가 눕고 빛이 훑는다. 도구 실행은 한 줄.
    func test2Thinking() {
        launch(demo: "thinking")
        openCall()
        waitForLabel(el("call.waveform"), "확인 중")
        let tool = el("call.tool")
        XCTAssertTrue(tool.waitForExistence(timeout: 8))
        expectation(for: NSPredicate(format: "label CONTAINS %@", "파일 검색 · 도구 2개"), evaluatedWith: tool)
        waitForExpectations(timeout: 8)
        shot("call-thinking", wait: 0.6)
        app.buttons["call.end"].tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 5))
    }

    /// 말하는 중: 위 막대·읽는 문장 자막. 끝낸 뒤 대화에는 시작·끝 표시와 `음성` 표시가 남는다.
    func test3SpeakingThenChatAfterCall() {
        launch(demo: "speaking")
        openCall("리서치 자료 정리")  // 끝난 뒤 대화를 다른 테스트의 통화 표시 없이 보이려고 다른 프로필 대화
        waitForLabel(el("call.waveform"), "말하는 중", timeout: 15)
        XCTAssertTrue(text(containing: "어제 9시 정각엔").waitForExistence(timeout: 5))
        shot("call-speaking")
        Thread.sleep(forTimeInterval: 2)  // 답이 끝까지 오게
        app.buttons["call.end"].tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 5))
        XCTAssertTrue(el("message.voiceTag").waitForExistence(timeout: 5), "말로 보낸 질문에 음성 표시")
        XCTAssertEqual(el("message.voiceTag").label, "음성")
        XCTAssertTrue(text(containing: "음성 통화 시작").exists)
        XCTAssertTrue(text(containing: "음성 통화 · ").waitForExistence(timeout: 5))
        XCTAssertTrue(text(containing: "잔고 조회 실패").exists, "답은 보통 답변으로 남는다")
        shot("call-after")
    }

    /// 동시에 말함: 위아래 막대가 함께 움직인다.
    func test4BothTalking() {
        launch(demo: "both")
        openCall()
        waitForLabel(el("call.waveform"), "말하는 중", timeout: 15)
        shot("call-both", wait: 0.8)
        Thread.sleep(forTimeInterval: 2)
        app.buttons["call.end"].tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 5))
    }

    /// 설정 › 음성 통화.
    func test5Settings() {
        launch()
        app.tabBars.buttons["설정"].tap()
        let link = app.buttons["settings.voiceCall"]
        XCTAssertTrue(link.waitForExistence(timeout: 5))
        link.tap()
        XCTAssertTrue(app.staticTexts["말 끝 판단 시간"].waitForExistence(timeout: 5))
        XCTAssertEqual(el("voiceCall.delayValue").label, "1.5초")
        XCTAssertTrue(app.buttons["voiceCall.voice.default"].exists, "목소리 목록의 기본")
        XCTAssertTrue(text(containing: "고품질 한국어 음성").exists)
        shot("settings-voice-call")
    }
}

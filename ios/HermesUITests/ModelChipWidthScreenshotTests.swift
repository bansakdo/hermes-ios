// 구현 목적: 새 대화 입력창 위 줄의 프로필 칩 + 모델 칩, 기존 대화의 모델 칩이 화면 너비를 쓰는지 확인하고 캡처하는 테스트
// (환경 변수가 없으면 건너뜀). 가짜 서버(TEST_RUNNER_HERMES_UITEST_SERVER)의 기본 모델 이름을 길게 두고 화면 크기별로 돌린다.
// 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(기기·화면 모드). HERMES_SHOT_LANDSCAPE=1이면 가로로 돌린다.
import XCTest

final class ModelChipWidthScreenshotTests: XCTestCase {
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
        XCUIDevice.shared.orientation = env["HERMES_SHOT_LANDSCAPE"] == "1" ? .landscapeLeft : .portrait
    }

    private func launch(largeText: Bool = false) {
        app = XCUIApplication()
        // 접근성 큰 글씨 AX3: 칩 줄이 접히거나 화면을 넘지 않는지 본다.
        if largeText { app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXL"] }
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(tab("홈").waitForExistence(timeout: 15))
    }

    /// 탭 버튼. iPad는 탭 막대가 위쪽 막대로 바뀌어 tabBars에 없을 수 있어 버튼 전체에서 찾는다.
    private func tab(_ name: String) -> XCUIElement { app.buttons[name].firstMatch }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    /// 홈의 알약으로 새 대화를 연다(키보드가 함께 올라온다).
    private func openNewChat() {
        tab("홈").tap()
        let ask = app.buttons["home.ask"]
        XCTAssertTrue(ask.waitForExistence(timeout: 15))
        ask.tap()
        XCTAssertTrue(el("chat.newChatModelChip").waitForExistence(timeout: 10))
        let window = app.windows.firstMatch.frame
        if UIDevice.current.userInterfaceIdiom == .pad, window.height > window.width {
            // 세로 iPad는 목록이 입력창 위에 겹쳐 열린다: 오른쪽을 눌러 닫고 입력창을 다시 누른다.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.3)).tap()
            el("composer.input").tap()
        }
    }

    /// 칩 줄은 입력창 위 한 줄, `+`와 오른쪽 원들은 입력창 안 한 줄. 서로 겹치지 않고 창을 넘지 않는다.
    private func assertTwoSingleRows(trailing: String, _ state: String) {
        let ids = ["chat.profileChip", "chat.newChatModelChip", "composer.input", "composer.attach", "composer.mic", trailing]
        let frames = ids.map { el($0).frame }
        let (profile, model, input, attach, mic, last) = (frames[0], frames[1], frames[2], frames[3], frames[4], frames[5])
        let window = app.windows.firstMatch.frame
        print("CHIPS \(suffix) \(state) 창 \(window.size) · " + zip(ids, frames).map { "\($0) \($1)" }.joined(separator: " · "))
        XCTAssertEqual(profile.midY, model.midY, accuracy: 2, "\(state): 칩 두 개가 한 줄")
        XCTAssertLessThanOrEqual(max(profile.maxY, model.maxY), input.minY + 1, "\(state): 칩은 입력창 위")
        XCTAssertEqual(attach.midY, mic.midY, accuracy: 2, "\(state): `+`와 받아쓰기가 한 줄")
        XCTAssertEqual(mic.midY, last.midY, accuracy: 2, "\(state): 받아쓰기와 맨 오른쪽 원이 한 줄")
        for (i, frame) in frames.enumerated() {
            XCTAssertFalse(frame.isEmpty, "\(state): \(ids[i]) 없음")
            XCTAssertTrue(window.insetBy(dx: -1, dy: -1).contains(frame), "\(state): \(ids[i]) \(frame)이 창 \(window)을 넘음")
            for j in frames.indices where j > i {
                let overlap = frame.intersection(frames[j])
                XCTAssertTrue(overlap.isNull || overlap.width <= 1 || overlap.height <= 1, "\(state): \(ids[i])와 \(ids[j])가 겹침")
            }
        }
    }

    /// 목록을 아래로 끌어 키보드를 내린다(interactive). `이어서 하기` 카드가 끌기를 받지 않게 입력창 오른쪽 여백에서 끈다.
    private func dismissKeyboard() {
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let x = el("composer.voiceCall").frame.maxX + 16
        origin.withOffset(CGVector(dx: x, dy: el("chat.newChatModelChip").frame.minY - 6))
            .press(forDuration: 0.05, thenDragTo: origin.withOffset(CGVector(dx: x, dy: app.windows.firstMatch.frame.height - 10)))
        XCTAssertTrue(app.keyboards.firstMatch.waitForNonExistence(timeout: 5), "키보드가 내려감")
    }

    private func choose(_ profile: String) {
        el("chat.profileChip").tap()
        let row = el("profileSheet.row.\(profile)")
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(row.waitForNonExistence(timeout: 5))
    }

    /// 새 대화: 자동 → 이름 있는 프로필 → 이름이 아주 긴 프로필. 키보드를 올렸을 때와 내렸을 때.
    func test1NewChatChips() {
        launch()
        openNewChat()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "키보드가 올라옴")
        shot("chip-auto-kb")
        assertTwoSingleRows(trailing: "composer.voiceCall", "자동·키보드")
        dismissKeyboard()
        shot("chip-auto")
        assertTwoSingleRows(trailing: "composer.voiceCall", "자동")
        choose("work")
        shot("chip-work")
        assertTwoSingleRows(trailing: "composer.voiceCall", "업무")
        el("composer.input").tap()
        el("composer.input").typeText("hi")
        XCTAssertTrue(app.buttons["composer.send"].waitForExistence(timeout: 5))
        shot("chip-work-text-kb")
        assertTwoSingleRows(trailing: "composer.send", "업무·글·키보드")
        choose("long")
        shot("chip-long")
        assertTwoSingleRows(trailing: "composer.send", "긴 프로필·글")
    }

    /// 기존 대화의 모델 칩(기본 프로필 목록).
    func test2ExistingChatChip() {
        launch()
        tab("채팅").tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(el("composer.input").waitForExistence(timeout: 10))
        shot("chip-existing")
    }

    /// 큰 글씨(AX3) 새 대화: 칩 줄과 버튼 줄이 접히지 않는다.
    func test3LargeTextNewChat() {
        launch(largeText: true)
        openNewChat()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5), "키보드가 올라옴")
        shot("chip-large-kb")
        assertTwoSingleRows(trailing: "composer.voiceCall", "큰 글씨·키보드")
        dismissKeyboard()
        shot("chip-large")
        assertTwoSingleRows(trailing: "composer.voiceCall", "큰 글씨")
    }
}

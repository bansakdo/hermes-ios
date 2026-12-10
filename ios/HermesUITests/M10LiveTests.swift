// 구현 목적: M10 실제 SSH 접속 점검용 UI 테스트(환경 변수 TEST_RUNNER_HERMES_LIVE_PHASE(테스트 안에서는 HERMES_LIVE_PHASE)가 없으면 건너뜀). 서버는 앱 기본 주소(맥의 tailnet 주소)를 쓴다.
// phase=key: 설정 › 터미널 › 접속 키에서 공개키를 복사한다(시뮬레이터 클립보드). phase=connect: 실제로 접속해 지문·한글·재접속·자주 쓰는 명령을 확인한다.
// 스크린샷은 HERMES_SHOT_DIR(live-*.png)에 저장한다.
import XCTest

final class M10LiveTests: XCTestCase {
    private var phase = ""
    private var dir = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let p = env["HERMES_LIVE_PHASE"], !p.isEmpty else { throw XCTSkip("HERMES_LIVE_PHASE가 없어 건너뜀") }
        phase = p
        dir = env["HERMES_SHOT_DIR"] ?? NSTemporaryDirectory()
        continueAfterFailure = false
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png")))
    }

    private func launch() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-terminal.user", "me"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        let row = app.descendants(matching: .any)["settings.terminalSettings"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.descendants(matching: .any)["terminal.settings.user"].waitForExistence(timeout: 10))
        return app
    }

    private func waitStatus(_ app: XCUIApplication, _ text: String, timeout: TimeInterval = 20) {
        let status = app.descendants(matching: .any)["terminal.status"]
        // tmux를 켜면 상태는 세션 칩의 값(`<세션>, <호스트> · <상태>`)에 있다.
        let ok = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let exp = XCTNSPredicateExpectation(predicate: ok, object: status)
        XCTAssertEqual(XCTWaiter().wait(for: [exp], timeout: timeout), .completed, "상태 \(text) 대기 실패")
    }

    func testLive() throws {
        switch phase {
        case "key": try runKey()
        case "connect": try runConnect()
        default: XCTFail("알 수 없는 phase: \(phase)")
        }
    }

    private func runKey() throws {
        let app = launch()
        app.buttons["terminal.settings.key"].tap()
        let pub = app.descendants(matching: .any)["terminal.key.public"].firstMatch
        XCTAssertTrue(pub.waitForExistence(timeout: 15))
        let line = (pub.label.isEmpty ? (pub.value as? String ?? "") : pub.label)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(line.hasPrefix("ecdsa-sha2-nistp256 "), "공개키 형식: \(line.prefix(30))")
        XCTAssertTrue(line.hasSuffix(" hermes-iphone"), "공개키 끝: \(line.suffix(30))")
        print("LIVE_PUBKEY=\(line)")
        let att = XCTAttachment(string: line)
        att.lifetime = .keepAlways
        add(att)
        app.buttons["terminal.key.copy"].tap()
        Thread.sleep(forTimeInterval: 1.0)
        shot("live-key")
    }

    private func runConnect() throws {
        let app = launch()
        let open = app.buttons["terminal.settings.open"]
        var n = 0
        while !open.isHittable && n < 6 { app.swipeUp(); n += 1 }
        open.tap()

        // 처음 접속 시트: 지문을 읽어 남기고 신뢰한다.
        let trust = app.buttons["terminal.trust"]
        // 이미 저장된 지문이면 시트 없이 바로 연결된다.
        if trust.waitForExistence(timeout: 12) {
            let fp = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "SHA256:")).firstMatch
            XCTAssertTrue(fp.waitForExistence(timeout: 5))
            let text = fp.label
            let found = text.components(separatedBy: .whitespacesAndNewlines).first { $0.hasPrefix("SHA256:") } ?? text
            print("LIVE_FINGERPRINT=\(found)")
            let att = XCTAttachment(string: "LIVE_FINGERPRINT=\(found)")
            att.lifetime = .keepAlways
            add(att)
            trust.tap()
        }

        waitStatus(app, "연결됨")
        Thread.sleep(forTimeInterval: 1.5)
        app.typeText("echo 한글-ok-$((40+2))\n")
        Thread.sleep(forTimeInterval: 2)
        shot("live-connected")

        // 백그라운드 → 복귀: 다시 연결 + 알약
        XCUIDevice.shared.press(.home)
        Thread.sleep(forTimeInterval: 5)
        app.activate()
        waitStatus(app, "연결됨", timeout: 30)
        XCTAssertTrue(app.staticTexts["hermes 세션에 다시 연결됨"].waitForExistence(timeout: 10))
        shot("live-reconnected", wait: 0)

        // 자주 쓰는 명령: 디스크
        Thread.sleep(forTimeInterval: 2.5)  // 알약이 사라진 뒤
        let quick = app.buttons["terminal.quick.key"]
        XCTAssertTrue(quick.waitForExistence(timeout: 10))
        quick.tap()
        let disk = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "디스크")).firstMatch
        // 디스크는 5번째 줄이라 시트를 올리고 목록을 밀어야 보인다.
        var tries = 0
        while !disk.exists && tries < 3 {
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.62))
            from.press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)))
            tries += 1
        }
        if !disk.exists { shot("live-quick-debug", wait: 0.3) }
        XCTAssertTrue(disk.waitForExistence(timeout: 5))
        disk.tap()
        Thread.sleep(forTimeInterval: 2)
        shot("live-quick")

        app.buttons["terminal.close"].tap()
    }
}

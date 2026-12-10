// 구현 목적: 서버 상태 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 가짜 서버(/__mode/*로 정상·NAS 응답 없음·실패 전환)에서만 돈다.
// 서버는 HERMES_UITEST_SERVER(…/app), 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(기기-light|dark).
import XCTest

final class ServerStatusScreenshotTests: XCTestCase {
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

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func setMode(_ mode: String) {
        let base = URL(string: server)!.deletingLastPathComponent().appendingPathComponent("__mode/\(mode)")
        let done = expectation(description: mode)
        URLSession.shared.dataTask(with: base) { _, _, _ in done.fulfill() }.resume()
        wait(for: [done], timeout: 5)
    }

    func testServerStatusScreens() {
        setMode("normal")
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        func tab(_ name: String) -> XCUIElement { app.buttons.matching(NSPredicate(format: "label == %@", name)).firstMatch }
        XCTAssertTrue(tab("설정").waitForExistence(timeout: 15))
        tab("설정").tap()
        let entry = app.descendants(matching: .any)["settings.serverStatus"].firstMatch
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 1.5)
        shot("entry")
        entry.tap()
        XCTAssertTrue(app.descendants(matching: .any)["serverStatus.cpu"].firstMatch.waitForExistence(timeout: 10))
        shot("top", wait: 1.5)
        app.swipeUp()
        shot("middle")
        let expand = app.buttons["20개 보기"]
        XCTAssertTrue(expand.waitForExistence(timeout: 5))
        app.swipeUp()
        shot("bottom")
        expand.tap()
        shot("expanded")
        app.swipeDown(); app.swipeDown(); app.swipeDown()

        // NAS 응답 없음, 이어서 갱신 실패(다음 5초 갱신에서 반영)
        setMode("nas_down")
        Thread.sleep(forTimeInterval: 6)
        shot("nas-down", wait: 0.5)
        setMode("fail")
        Thread.sleep(forTimeInterval: 11)
        shot("failed", wait: 0.5)
    }
}

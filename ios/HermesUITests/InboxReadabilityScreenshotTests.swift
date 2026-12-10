// 구현 목적: 편지함 가독성(상세 본문 마크다운·`이어서 대화`의 리포트 카드) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(마크다운 NAS 리포트 항목 1, followup이 `📥` 시스템 메시지로 새 대화를 연다)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class InboxReadabilityScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private var server = ""
    private let title = "NAS NFS 마운트 감시 실패 분석"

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

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    func testInboxReportAndFollowupCard() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["편지함"].waitForExistence(timeout: 15))
        app.tabBars.buttons["편지함"].tap()
        let row = app.staticTexts[title]
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()

        // 상세 본문은 답변 렌더러로 그린다: 마크다운 기호가 글에 남지 않는다.
        let body = el("inbox.body")
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        XCTAssertTrue(body.label.hasPrefix("🔍 NAS NFS 마운트 감시 오류 분석"), body.label)
        XCTAssertFalse(body.label.contains("# "))
        XCTAssertFalse(body.label.contains("**"))
        shot("inbox-detail", wait: 1.5)

        app.swipeUp()
        let followup = app.buttons["이어서 대화"]
        XCTAssertTrue(followup.waitForExistence(timeout: 5))
        shot("inbox-detail-bottom", wait: 1.0)
        followup.tap()

        // 이어서 대화: 첫 시스템 메시지는 왼쪽 정렬 리포트 카드, 길어서 접혀 있다.
        let header = el("report.header")
        XCTAssertTrue(header.waitForExistence(timeout: 15))
        XCTAssertEqual(header.label, "편지함에서 가져옴, \(title)")
        XCTAssertTrue(el("report.body").exists)
        // 제목 줄은 카드에 없다(내비게이션 제목에만 보인다).
        XCTAssertFalse(app.descendants(matching: .any).matching(identifier: "message.report")
            .descendants(matching: .staticText).matching(NSPredicate(format: "label == %@", title)).firstMatch.exists)
        let toggle = app.buttons["report.toggle"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 5))
        XCTAssertEqual(toggle.label, "펼치기")
        XCTAssertGreaterThanOrEqual(toggle.frame.height.rounded(), 44)
        // 카드는 왼쪽 정렬(화면 왼쪽 가장자리 근처에서 시작한다).
        XCTAssertLessThan(el("message.report").frame.minX, 40)
        shot("chat-report-collapsed", wait: 1.5)

        toggle.tap()
        XCTAssertEqual(app.buttons["report.toggle"].label, "접기")
        app.swipeDown()
        shot("chat-report-expanded", wait: 1.5)
    }
}

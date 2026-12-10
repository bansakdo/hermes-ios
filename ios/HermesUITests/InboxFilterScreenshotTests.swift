// 구현 목적: 편지함 필터(칩·작업별 메뉴·검색 강조·빈 상태) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(한 분석 작업의 `Hermes 오류 원인 분석` 보고서 4, 작업 결과 3, 열린 승인 1, 닫힌 질문 1)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class InboxFilterScreenshotTests: XCTestCase {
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

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func launchToInbox() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["편지함"].waitForExistence(timeout: 15))
        app.tabBars.buttons["편지함"].tap()
        XCTAssertTrue(el("inbox.chip.all").waitForExistence(timeout: 15))
    }

    private func chip(_ raw: String) -> XCUIElement { el("inbox.chip.\(raw)") }

    func testInboxFilters() {
        launchToInbox()
        chip("all").tap()
        XCTAssertTrue(chip("all").isSelected)
        XCTAssertEqual(chip("all").label, "전체 9개")
        XCTAssertEqual(chip("unread").label, "안 읽음 3개")
        XCTAssertEqual(chip("needsAction").label, "확인 필요 1개")
        XCTAssertEqual(chip("incident").label, "오류 분석 4개")
        XCTAssertEqual(chip("cron").label, "작업 결과 3개")
        XCTAssertGreaterThanOrEqual(chip("all").frame.height.rounded(), 44)
        XCTAssertGreaterThanOrEqual(el("inbox.jobMenu").frame.height.rounded(), 44)
        XCTAssertTrue(app.searchFields["검색"].exists)
        // 오류 분석 제목에 보고서 제목이 담기므로 둘째 줄은 첫 발견만 보인다.
        XCTAssertTrue(app.staticTexts["NAS NFS 마운트 감시 오류 분석"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@", "media, files, docs, archive")).firstMatch
            .exists)
        XCTAssertTrue(app.staticTexts["자막 정리 · 11월 자막 파일 3개를 합쳤습니다"].exists)
        shot("inbox-filter-default", wait: 1.5)

        // 작업별 메뉴.
        el("inbox.jobMenu").tap()
        let analyst = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Hermes 오류 원인 분석")).firstMatch
        XCTAssertTrue(analyst.waitForExistence(timeout: 5))
        shot("inbox-filter-job-menu", wait: 1.0)
        analyst.tap()
        let clear = el("inbox.jobClear")
        XCTAssertTrue(clear.waitForExistence(timeout: 5))
        XCTAssertEqual(clear.label, "작업 거르기 해제, Hermes 오류 원인 분석")
        XCTAssertEqual(chip("all").label, "전체 4개")
        XCTAssertEqual(chip("cron").label, "작업 결과 0개")
        shot("inbox-filter-job-selected", wait: 1.0)

        // 빈 상태: 분석 작업 + 작업 결과 칩.
        chip("cron").tap()
        let empty = app.staticTexts["작업 결과 없음"]
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        shot("inbox-filter-empty", wait: 1.0)
        clear.tap()
        XCTAssertTrue(el("inbox.jobMenu").waitForExistence(timeout: 5))

        // 검색: 오류 분석 칩 안에서 `NAS`.
        chip("incident").tap()
        let field = app.searchFields["검색"]
        field.tap()
        field.typeText("NAS")
        let count = el("inbox.resultCount")
        XCTAssertTrue(count.waitForExistence(timeout: 5))
        XCTAssertEqual(count.label, "오류 분석 중 1개")
        shot("inbox-filter-search", wait: 1.5)

        field.typeText("없는말")
        XCTAssertTrue(app.staticTexts["검색 결과 없음"].waitForExistence(timeout: 5))
        shot("inbox-filter-no-results", wait: 1.0)

        // 마지막 칩은 다시 열어도 남는다.
        app.terminate()
        launchToInbox()
        XCTAssertTrue(chip("incident").isSelected)
        chip("all").tap()
    }
}

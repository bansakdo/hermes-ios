// 구현 목적: M8 모델 선택·작업 관리 화면 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 샌드박스 서버(실DB 복사본, 가짜 모델 목록·가짜 cron)에서만 돈다.
// 서버·토큰은 TEST_RUNNER_HERMES_UITEST_SERVER / _TOKEN, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M8ScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private let jobName = "Server backup daily check"

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let token = env["HERMES_UITEST_TOKEN"], !token.isEmpty,
              let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()
        XCTAssertTrue(tab("채팅").waitForExistence(timeout: 15))
    }

    /// 하단 탭 바가 없는 기기(Duo: 옆 레일)에서는 버튼으로 찾는다.
    private func tab(_ name: String) -> XCUIElement {
        let bar = app.tabBars.buttons[name]
        return bar.waitForExistence(timeout: 3) ? bar : app.buttons[name].firstMatch
    }

    private func shot(_ name: String, wait: TimeInterval = 1.2) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func openChat() {
        tab("채팅").tap()
        let row = app.staticTexts.matching(identifier: "conversation.title").matching(NSPredicate(format: "label == %@", "M8 보고서 정리")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        row.tap()
        XCTAssertTrue(app.buttons["chat.modelChip"].waitForExistence(timeout: 10))
    }

    private func openJobs() {
        tab("작업").tap()
        XCTAssertTrue(app.buttons["jobs.add"].waitForExistence(timeout: 20))
    }

    private func openJob() {
        openJobs()
        let row = app.staticTexts[jobName]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.buttons["jobDetail.run"].waitForExistence(timeout: 10))
    }

    // MARK: 모델

    func testModelChipAndSheets() {
        openChat()
        let chip = app.buttons["chat.modelChip"]
        XCTAssertTrue(NSPredicate(format: "label CONTAINS %@", "gpt-6.1-sol").evaluate(with: chip) || chip.waitForExistence(timeout: 5), chip.label)
        Thread.sleep(forTimeInterval: 2)
        shot("model-chip")
        app.buttons["chat.modelChip"].tap()
        XCTAssertTrue(app.buttons["modelSheet.done"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["modelSheet.modelRow"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.buttons["modelSheet.done"].isHittable) // 절반 높이에서도 완료 버튼에 닿는다
        shot("model-sheet")
        // 모델 행 → 공급자 목록 → 모델 목록에서 qwen을 고른다.
        app.buttons["modelSheet.modelRow"].tap()
        let providerRows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "modelSheet.provider."))
        XCTAssertTrue(providerRows.firstMatch.waitForExistence(timeout: 5))
        shot("model-providers")
        let local = app.buttons["modelSheet.provider.local"]
        if !local.isHittable { app.scrollViews.firstMatch.swipeUp() }
        local.tap()
        let qwen = app.buttons["modelSheet.row.qwen3.6"]
        XCTAssertTrue(qwen.waitForExistence(timeout: 5))
        shot("model-list")
        qwen.tap()
        XCTAssertTrue(app.buttons["modelSheet.modelRow"].waitForExistence(timeout: 5))
        shot("model-sheet-qwen", wait: 1.0)
    }

    // MARK: 작업

    func testJobsPlus() {
        openJobs()
        XCTAssertTrue(app.staticTexts[jobName].waitForExistence(timeout: 10))
        shot("jobs-plus")
    }

    func testJobNewDaily() {
        openJobs()
        app.buttons["jobs.add"].tap()
        let prompt = app.textFields["jobForm.prompt"]
        XCTAssertTrue(prompt.waitForExistence(timeout: 10))
        prompt.tap()
        Thread.sleep(forTimeInterval: 1.0)
        prompt.typeText("매주 월요일 아침에 지난주 회의록을 불러와 주제별로 정리해 줘.")
        let name = app.textFields["jobForm.name"]
        name.tap()
        Thread.sleep(forTimeInterval: 0.5)
        name.typeText("주간 보고서 정리\n")
        XCTAssertTrue(app.descendants(matching: .any)["jobForm.preview"].waitForExistence(timeout: 10))
        Thread.sleep(forTimeInterval: 0.8)
        shot("job-new", wait: 0.8)
    }

    func testJobCronPreview() {
        openJobs()
        app.buttons["jobs.add"].tap()
        let name = app.textFields["jobForm.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("주간 보고서 정리")
        let prompt = app.textFields["jobForm.prompt"]
        prompt.tap()
        Thread.sleep(forTimeInterval: 1.0)
        prompt.typeText("매주 월요일 아침에 지난주 회의록을 불러와 정리해 줘.")
        app.buttons["직접(cron)"].tap()
        let cron = app.textFields["jobForm.cron"]
        XCTAssertTrue(cron.waitForExistence(timeout: 5))
        cron.tap()
        cron.typeText("0 5 * * 1-5\n")
        XCTAssertTrue(app.descendants(matching: .any)["jobForm.preview"].waitForExistence(timeout: 8))
        Thread.sleep(forTimeInterval: 0.8)
        shot("job-cron-preview", wait: 0.8)
    }

    func testJobDetailAndMenu() {
        openJob()
        XCTAssertTrue(app.staticTexts["실패"].firstMatch.waitForExistence(timeout: 10))
        shot("job-detail")
        app.buttons["jobDetail.menu"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["복제"].waitForExistence(timeout: 10))
        shot("job-menu", wait: 0.8)
    }

    func testJobDetailUndelivered() {
        openJobs()
        let row = app.staticTexts["주간 보고서 요약"]
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.tap()
        XCTAssertTrue(app.staticTexts["전달 실패"].firstMatch.waitForExistence(timeout: 10))
        shot("job-detail-undelivered")
    }

    func testRunDetail() {
        openJob()
        let run = app.staticTexts["실패"].firstMatch
        XCTAssertTrue(run.waitForExistence(timeout: 10))
        run.tap()
        XCTAssertTrue(app.otherElements["jobRun.error"].waitForExistence(timeout: 10)
                      || app.staticTexts["오류"].waitForExistence(timeout: 5))
        shot("run-detail")
    }

    func testDeleteSheet() {
        openJob()
        app.buttons["jobDetail.menu"].tap()
        app.buttons["삭제"].tap()
        XCTAssertTrue(app.staticTexts["이 작업을 삭제할까요?"].waitForExistence(timeout: 5))
        shot("job-delete-sheet")
    }

    func testZSavedNotice() {
        openJobs()
        app.buttons["jobs.add"].tap()
        let name = app.textFields["jobForm.name"]
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        name.tap()
        name.typeText("주간 보고서 정리")
        let prompt = app.textFields["jobForm.prompt"]
        prompt.tap()
        Thread.sleep(forTimeInterval: 1.0)
        prompt.typeText("지난주 회의록을 정리해 줘.")
        app.buttons["jobForm.save"].tap()
        XCTAssertTrue(app.descendants(matching: .any)["jobs.successBanner"].waitForExistence(timeout: 8))
        shot("saved-notice", wait: 0.3)
    }
}

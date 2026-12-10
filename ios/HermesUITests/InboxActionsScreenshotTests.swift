// 구현 목적: 편지함 동작(스와이프 읽음·삭제, 길게 눌러 선택 모드, 일괄 읽음·삭제와 확인 시트, 건너뜀 안내) 검증과 캡처(환경 변수가 없으면 건너뜀).
// 실제 게이트웨이가 아닌 가짜 서버(inbox-actions-fake: 항목 9개, 안 읽음 3, 열린 승인 1)에서만 돈다. 실행마다 서버를 새로 띄운다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class InboxActionsScreenshotTests: XCTestCase {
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
    private func chip(_ raw: String) -> XCUIElement { el("inbox.chip.\(raw)") }

    private func row(_ title: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: "inbox.row")
            .matching(NSPredicate(format: "label CONTAINS %@", title)).firstMatch
    }

    /// 행을 가로로 끌어 스와이프 동작을 드러낸다(끝까지 밀지 않는다). leading이면 왼쪽에서 오른쪽으로.
    private func reveal(_ element: XCUIElement, leading: Bool) {
        let from = element.coordinate(withNormalizedOffset: CGVector(dx: leading ? 0.1 : 0.9, dy: 0.5))
        let to = element.coordinate(withNormalizedOffset: CGVector(dx: leading ? 0.45 : 0.55, dy: 0.5))
        from.press(forDuration: 0.05, thenDragTo: to)
    }

    private func title(_ text: String) -> XCUIElement { app.navigationBars.staticTexts[text] }

    func testInboxActions() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["편지함"].waitForExistence(timeout: 15))
        app.tabBars.buttons["편지함"].tap()
        XCTAssertTrue(chip("all").waitForExistence(timeout: 15))
        chip("all").tap()
        XCTAssertEqual(chip("all").label, "전체 9개")
        XCTAssertEqual(chip("unread").label, "안 읽음 3개")

        // 앞쪽 스와이프: 안 읽은 행이면 `읽음`.
        let news = row("아침 뉴스 요약")
        XCTAssertTrue(news.waitForExistence(timeout: 5))
        reveal(news, leading: true)
        let read = el("inbox.swipe.read")
        XCTAssertTrue(read.waitForExistence(timeout: 5))
        XCTAssertEqual(read.label, "읽음")
        XCTAssertGreaterThanOrEqual(read.frame.height.rounded(), 44)
        shot("inbox-actions-swipe-read", wait: 0.8)
        read.tap()
        XCTAssertTrue(chip("unread").waitForLabel("안 읽음 2개"))

        // 읽은 행의 앞쪽 스와이프는 `안 읽음`. 바로 닫는다.
        reveal(news, leading: true)
        XCTAssertTrue(el("inbox.swipe.read").waitForExistence(timeout: 5))
        XCTAssertEqual(el("inbox.swipe.read").label, "안 읽음")
        el("inbox.swipe.read").tap()
        XCTAssertTrue(chip("unread").waitForLabel("안 읽음 3개"))

        // 뒤쪽 스와이프: `삭제`(확인 없이 바로).
        reveal(news, leading: false)
        let delete = el("inbox.swipe.delete")
        XCTAssertTrue(delete.waitForExistence(timeout: 5))
        XCTAssertEqual(delete.label, "삭제")
        shot("inbox-actions-swipe-delete", wait: 0.8)
        delete.tap()
        XCTAssertTrue(chip("all").waitForLabel("전체 8개"))
        XCTAssertTrue(chip("unread").waitForLabel("안 읽음 2개"))
        XCTAssertFalse(row("아침 뉴스 요약").exists)

        // 짧게 누르면 그대로 상세(길게 누르기를 붙여도 탭은 살아 있다). 상세를 열면 읽음이 되므로 읽은 행으로 시험한다.
        row("Server backup").tap()
        XCTAssertTrue(el("inbox.body").waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssertTrue(chip("all").waitForExistence(timeout: 5))

        // 길게 누르면 선택 모드(상세로 넘어가지 않는다). 안 읽은 행 하나면 막대는 `읽음`·`삭제`.
        let nas = row("NAS NFS 마운트 감시 오류 분석")
        nas.press(forDuration: 0.8)
        XCTAssertTrue(title("1개 선택").waitForExistence(timeout: 5))
        XCTAssertFalse(app.buttons["이어서 대화"].exists)
        XCTAssertTrue(el("inbox.selectDone").exists)
        XCTAssertEqual(el("inbox.selectDone").label, "완료")
        XCTAssertEqual(el("inbox.selectAll").label, "전체 선택")
        XCTAssertFalse(app.tabBars.buttons["편지함"].isHittable)
        XCTAssertTrue(el("inbox.selection.read").exists)
        XCTAssertFalse(el("inbox.selection.unread").exists)
        XCTAssertTrue(el("inbox.selection.delete").isEnabled)
        XCTAssertGreaterThanOrEqual(el("inbox.selection.delete").frame.height.rounded(), 44)
        XCTAssertTrue(row("NAS NFS 마운트 감시 오류 분석").isSelected)
        shot("inbox-actions-selection", wait: 0.8)
        el("inbox.selection.read").tap()
        XCTAssertTrue(chip("unread").waitForLabel("안 읽음 1개"))
        XCTAssertTrue(app.tabBars.buttons["편지함"].waitForExistence(timeout: 5))

        // 오류 분석 칩 안에서 선택: `전체 선택`은 거른 목록(오류 분석 4개)만.
        chip("incident").tap()
        row("리포트 백업 오류 분석").press(forDuration: 0.8)
        XCTAssertTrue(title("1개 선택").waitForExistence(timeout: 5))
        XCTAssertTrue(el("inbox.selection.unread").exists)
        XCTAssertFalse(el("inbox.selection.read").exists)
        el("inbox.selectAll").tap()
        XCTAssertTrue(title("4개 선택").waitForExistence(timeout: 5))
        XCTAssertEqual(el("inbox.selectAll").label, "전체 해제")
        el("inbox.selectDone").tap()
        XCTAssertTrue(title("편지함").waitForExistence(timeout: 5) || app.navigationBars["편지함"].exists)

        // 전체 칩에서 모두 고르면(열린 승인 포함) 읽음·안 읽음·삭제가 모두 보인다.
        chip("all").tap()
        row("리포트 백업 오류 분석").press(forDuration: 0.8)
        XCTAssertTrue(title("1개 선택").waitForExistence(timeout: 5))
        el("inbox.selectAll").tap()
        XCTAssertTrue(title("8개 선택").waitForExistence(timeout: 5))
        XCTAssertTrue(el("inbox.selection.read").exists)
        XCTAssertTrue(el("inbox.selection.unread").exists)
        shot("inbox-actions-selection-all", wait: 0.8)

        // 일괄 삭제는 확인 시트(지울 수 있는 7개). 열린 승인은 빠지고 안내가 뜬다.
        el("inbox.selection.delete").tap()
        XCTAssertTrue(app.staticTexts["7개 삭제"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["삭제한 항목은 되돌릴 수 없음"].exists)
        shot("inbox-actions-delete-confirm", wait: 1.0)
        app.buttons["conversation.delete"].firstMatch.tap()
        let notice = el("inbox.notice")
        XCTAssertTrue(notice.waitForExistence(timeout: 5))
        shot("inbox-actions-after-delete", wait: 0.3)  // 띠는 3초 뒤 사라지므로 먼저 찍는다
        XCTAssertEqual(notice.label, "확인 필요 항목 1개 제외")
        // 띠는 탭 막대 위에 보인다(위쪽 내비게이션 막대 뒤로 숨지 않는다).
        XCTAssertGreaterThan(notice.frame.minY, app.frame.height / 2)
        XCTAssertLessThan(notice.frame.maxY, app.tabBars.firstMatch.frame.minY + 1)
        XCTAssertGreaterThanOrEqual(notice.frame.height.rounded(), 44)
        XCTAssertTrue(chip("all").waitForLabel("전체 1개"))
        XCTAssertEqual(chip("needsAction").label, "확인 필요 1개")
        XCTAssertEqual(chip("unread").label, "안 읽음 1개")
    }
}

private extension XCUIElement {
    func waitForLabel(_ label: String, timeout: TimeInterval = 5) -> Bool {
        let p = NSPredicate(format: "label == %@", label)
        return XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: p, object: self)], timeout: timeout) == .completed
    }
}

// 구현 목적: M12 프로필 편집 화면(성격·모델·정보 편집, 저장·충돌 알림) 캡처 전용 테스트(환경 변수가 없으면 건너뜀).
// 실제 ~/.hermes 프로필에는 저장하지 않도록 가짜 서버(프로필 API 흉내, GET /__conflict로 다음 쓰기를 409로)에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
import XCTest

final class M12ScreenshotTests: XCTestCase {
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

    private func tap(_ id: String) {
        let e = el(id)
        XCTAssertTrue(e.waitForExistence(timeout: 10), id)
        e.tap()
    }

    func testProfileEditing() throws {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        XCTAssertTrue(el("profiles.row.work-dev").waitForExistence(timeout: 10))
        shot("profiles-list")
        tap("profiles.row.work-dev")
        XCTAssertTrue(el("profile.soul").waitForExistence(timeout: 10))
        shot("profile-detail")
        tap("profile.tools")
        XCTAssertTrue(el("profile.toolsSheet").waitForExistence(timeout: 10))
        shot("tools-sheet")
        app.buttons["닫기"].firstMatch.tap()
        XCTAssertTrue(el("profile.soul").waitForExistence(timeout: 10))

        // 성격: 편집 화면 → 글 덧붙이고 저장 → 상세에 저장됨 알림
        tap("profile.soul")
        let text = el("profile.soul.text")
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        shot("soul-editor")
        text.tap()
        text.typeText("\n- 답은 한국어로.")
        tap("profile.soul.back")
        XCTAssertTrue(app.buttons["버리기"].waitForExistence(timeout: 5))
        // 팝오버형이라 취소 버튼이 없고 바깥을 누르면 닫힌다.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.45)).tap()
        XCTAssertTrue(app.buttons["버리기"].waitForNonExistence(timeout: 5))
        tap("profile.soul.save")
        XCTAssertTrue(el("profile.notice").waitForExistence(timeout: 10))
        shot("saved-notice")

        // 모델 시트
        tap("profile.model")
        XCTAssertTrue(el("modelSheet.modelRow").waitForExistence(timeout: 10))
        shot("model-sheet")
        tap("modelSheet.modelRow")
        if el("modelSheet.row.gpt-6-luna").waitForExistence(timeout: 3) == false {
            // 공급자가 여럿이면 공급자 단계를 거친다.
            let providers = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "modelSheet.provider."))
            for i in 0..<providers.count {
                providers.element(boundBy: i).tap()
                if el("modelSheet.row.gpt-6-luna").waitForExistence(timeout: 3) { break }
                app.navigationBars.buttons.firstMatch.tap()
            }
        }
        tap("modelSheet.row.gpt-6-luna")
        tap("profileModel.effort.low")
        tap("profileModel.save")
        XCTAssertTrue(el("profile.notice").waitForExistence(timeout: 10))

        // 정보 편집 + 충돌
        tap("profile.displayName")
        let name = el("profile.meta.displayName")
        XCTAssertTrue(name.waitForExistence(timeout: 10))
        shot("meta-editor")
        let conflict = URL(string: server)!.appendingPathComponent("__conflict")
        _ = try? Data(contentsOf: conflict)
        name.tap()
        name.typeText(" 2")
        tap("profile.meta.save")
        XCTAssertTrue(el("profile.notice.reload").waitForExistence(timeout: 10))
        shot("conflict-notice")
        tap("profile.notice.reload")
        Thread.sleep(forTimeInterval: 1)
    }

    func testNewProfile() throws {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        XCTAssertTrue(el("profiles.row.work-dev").waitForExistence(timeout: 10))
        tap("profiles.new")
        XCTAssertTrue(el("newProfile.name").waitForExistence(timeout: 10))

        tap("newProfile.name")
        app.typeText("research-lab")
        tap("newProfile.displayName")
        app.typeText("리서치")
        app.buttons["설정 복제"].tap()
        tap("newProfile.cloneFrom")
        app.buttons["업무 개발"].firstMatch.tap()
        el("newProfile.description").tap()
        app.typeText("자료 조사")
        shot("new-profile")

        tap("newProfile.create")
        XCTAssertTrue(el("profile.soul").waitForExistence(timeout: 10))
    }

    /// 4c·4b·4d: 끄기 확인·꺼진 상세, 삭제 시트(켜짐·거부), 대화 스와이프 삭제의 빨강.
    func testParkDeleteDestructive() throws {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        tap("profiles.row.work-dev")
        tap("profile.park")
        XCTAssertTrue(el("profile.park.confirm").waitForExistence(timeout: 5))
        shot("park-confirm")
        tap("profile.park.confirm")
        XCTAssertTrue(el("profile.unpark").waitForExistence(timeout: 10))
        shot("parked-detail")
        tap("profile.unpark")
        XCTAssertTrue(el("profile.park").waitForExistence(timeout: 10))
        app.navigationBars.buttons.firstMatch.tap()

        // 삭제 거부(채널 경로가 가리킴)
        tap("profiles.row.work-ops")
        tap("profile.delete")
        XCTAssertTrue(el("deleteProfile.blocked").waitForExistence(timeout: 10))
        shot("delete-blocked")
        tap("deleteProfile.cancel")
        app.navigationBars.buttons.firstMatch.tap()

        // 삭제 가능: 이름 입력 전 비활성 → 입력 후 활성 → 삭제 → 목록에 삭제됨
        tap("profiles.row.writing-notes")
        tap("profile.delete")
        let field = el("deleteProfile.name")
        XCTAssertTrue(field.waitForExistence(timeout: 10))
        field.tap()
        app.typeText("writing-notes")
        shot("delete-sheet")
        tap("deleteProfile.delete")
        XCTAssertTrue(el("profile.notice").waitForExistence(timeout: 10))

        // 대화 스와이프 삭제
        app.tabBars.buttons["채팅"].tap()
        let row = app.descendants(matching: .any)["conversation.row"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.swipeLeft()
        XCTAssertTrue(el("conversation.delete").waitForExistence(timeout: 5))
        shot("conversation-swipe-delete")
        el("conversation.delete").tap()
        XCTAssertTrue(el("conversation.deleteCancel").waitForExistence(timeout: 5))
    }

    /// 리뷰 수정 1: 메뉴 안 삭제(시스템 destructive 역할)와 상세 맨 아래 스크롤.
    func testFixRoundMenus() throws {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["설정"].waitForExistence(timeout: 15))
        app.tabBars.buttons["설정"].tap()
        tap("settings.profiles")
        tap("profiles.row.work-dev")
        XCTAssertTrue(el("profile.delete").waitForExistence(timeout: 10))
        app.swipeUp()
        app.swipeUp()

        app.tabBars.buttons["채팅"].tap()
        let row = app.descendants(matching: .any)["conversation.row"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 10))
        row.press(forDuration: 1.2)
        XCTAssertTrue(el("conversation.rename").waitForExistence(timeout: 5))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.9)).tap()
        row.tap()
        tap("chat.moreMenu")
        Thread.sleep(forTimeInterval: 0.5)
        shot("chat-menu-delete")
    }
}

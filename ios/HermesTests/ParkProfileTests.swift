import XCTest
@testable import Hermes

private func detail(name: String = "writing-notes", isDefault: Bool = false, standalone: Bool = false,
                    parked: Bool = false) -> ProfileDetail {
    let s = ProfileSummary(name: name, displayName: "미디어", description: "", isDefault: isDefault, model: "gpt-6.2-sol",
                           provider: "openai-codex", standalone: standalone, parked: parked, served: !parked, skillCount: 1,
                           cronCount: 2, alias: nil)
    return ProfileDetail(summary: s, etag: "e1")
}

@MainActor
final class ParkProfileTests: XCTestCase {
    private func make(_ api: FakeAPI, _ d: ProfileDetail) async -> ProfileEditor {
        api.profileDetails[d.summary.name] = d
        let editor = ProfileEditor(api: api, name: d.summary.name)
        await editor.load()
        return editor
    }

    func testGuidanceReplacesButtonForDefaultAndStandalone() {
        XCTAssertEqual(ProfilePresentation.parkGuidance(detail(name: "default", isDefault: true).summary), "기본 프로필은 끌 수 없음")
        XCTAssertEqual(ProfilePresentation.parkGuidance(detail(standalone: true).summary), "별도 게이트웨이 프로필은 앱에서 끌 수 없음")
        XCTAssertNil(ProfilePresentation.parkGuidance(detail().summary))
        XCTAssertNotNil(ProfilePresentation.parkGuidance(detail().summary, ownGatewayRunning: true))
    }

    func testParkShowsOffStateAndNotice() async {
        let api = FakeAPI()
        let editor = await make(api, detail())
        var changed: [ProfileDetail] = []
        editor.onChange = { changed.append($0) }
        XCTAssertTrue(editor.canPark)
        await editor.park()
        XCTAssertEqual(api.parkCalls.map(\.park), [true])
        XCTAssertEqual(editor.detail?.summary.parked, true)
        XCTAssertEqual(editor.notice, .parked)
        XCTAssertEqual(editor.notice?.text, "꺼짐")
        XCTAssertEqual(ProfilePresentation.stateCells(editor.detail!).first?.title, "꺼짐")
        XCTAssertEqual(changed.last?.summary.parked, true)
        XCTAssertEqual(ProfileBadges.for(editor.detail!.summary).map(\.text), ["꺼짐", "작업 2"])
    }

    func testUnparkShowsOnNotice() async {
        let api = FakeAPI()
        let editor = await make(api, detail(parked: true))
        await editor.unpark()
        XCTAssertEqual(api.parkCalls.map(\.park), [false])
        XCTAssertEqual(editor.detail?.summary.parked, false)
        XCTAssertEqual(editor.detail?.summary.served, true)
        XCTAssertEqual(editor.notice?.text, "켜짐")
        XCTAssertEqual(ProfilePresentation.stateCells(editor.detail!).first?.title, "기본")
    }

    func testParkFailureTexts() async {
        let api = FakeAPI()
        let editor = await make(api, detail())
        api.parkError = .unreachable
        await editor.park()
        XCTAssertEqual(editor.notice?.text, "끄기 실패 · 서버 연결 확인 필요")
        XCTAssertEqual(editor.detail?.summary.parked, false)
        await editor.unpark()
        XCTAssertEqual(editor.notice?.text, "켜기 실패 · 서버 연결 확인 필요")
        api.parkError = .server(500)
        await editor.park()
        XCTAssertEqual(editor.notice?.text, "끄기 실패 · 서버 오류")
    }

    func testGatewayRunningRejectionTurnsButtonIntoGuidance() async {
        let api = FakeAPI()
        let editor = await make(api, detail())
        api.parkError = .badRequest("profile gateway running")
        await editor.park()
        XCTAssertEqual(editor.notice?.text, "끄기 실패 · 게이트웨이 실행 중")
        XCTAssertTrue(editor.ownGatewayRunning)
        XCTAssertFalse(editor.canPark)
        XCTAssertNotNil(ProfilePresentation.parkGuidance(editor.detail!.summary, ownGatewayRunning: editor.ownGatewayRunning))
    }

    func testLiveConversationsRefusalShowsReasonAndKeepsProfileOn() async {
        let api = FakeAPI()
        let editor = await make(api, detail())
        api.parkError = .profileConflict("conversations running")
        await editor.park()
        XCTAssertEqual(editor.notice?.text, "진행 중인 대화 있음 · 끝난 뒤 다시")
        XCTAssertEqual(editor.notice?.isSuccess, false)  // Theme.warn, never red
        XCTAssertEqual(editor.detail?.summary.parked, false)
        XCTAssertTrue(editor.canPark)  // retry once the conversations are done
        api.parkError = nil
        await editor.park()
        XCTAssertEqual(editor.detail?.summary.parked, true)
    }

    func testServerRefusalCodeIsMappedToProfileConflict() {
        XCTAssertTrue(APIClient.profileConflictReasons.contains("conversations running"))
    }

    func testParkedBadgeInList() {
        let badges = ProfileBadges.for(detail(parked: true).summary)
        XCTAssertTrue(badges.contains(.init(text: "꺼짐", tone: .warn)))
    }

    func testSuccessNoticesAreAccentAndFailuresWarn() {
        XCTAssertTrue(ProfileNotice.parked.isSuccess)
        XCTAssertTrue(ProfileNotice.unparked.isSuccess)
        XCTAssertFalse(ProfileNotice.parkFailed("x").isSuccess)
        XCTAssertFalse(ProfileNotice.conflict.isSuccess)
    }

    func testUnconfirmedParkIsFailureAndReloads() async {
        let api = FakeAPI()
        let editor = await make(api, detail())
        api.parkConfirmed = false
        await editor.park()
        XCTAssertEqual(editor.notice?.text, "끄기 실패 · 확인 안 됨")
        XCTAssertEqual(editor.detail?.summary.parked, false)  // 다시 받은 상세(서버 값)
        await editor.unpark()
        XCTAssertEqual(editor.notice?.text, "켜기 실패 · 확인 안 됨")
    }
}

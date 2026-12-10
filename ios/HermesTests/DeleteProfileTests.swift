import XCTest
@testable import Hermes

private func profile(_ name: String = "writing-notes", display: String = "글쓰기 노트", isDefault: Bool = false,
                     standalone: Bool = false) -> ProfileSummary {
    ProfileSummary(name: name, displayName: display, description: "", isDefault: isDefault, model: nil, provider: nil,
                   standalone: standalone, parked: false, served: true, skillCount: 0, cronCount: 2, alias: nil)
}

@MainActor
final class DeleteProfileTests: XCTestCase {
    private func make(_ api: FakeAPI, _ p: ProfileSummary = profile()) async -> DeleteProfileModel {
        let model = DeleteProfileModel(api: api, profile: p)
        await model.load()
        return model
    }

    func testDeleteEnabledOnlyOnExactName() async {
        let model = await make(FakeAPI())
        XCTAssertFalse(model.canDelete)
        for typed in ["writing", "Writing-Notes", "writing-notes ", " writing-notes", "WRITING-NOTES"] {
            model.typedName = typed
            XCTAssertFalse(model.canDelete, typed)
        }
        model.typedName = "writing-notes"
        XCTAssertTrue(model.canDelete)
        XCTAssertEqual(model.title, "글쓰기 노트 삭제")
        XCTAssertEqual(model.prompt, "확인하려면 writing-notes 입력")
    }

    func testStatsRows() async {
        let api = FakeAPI()
        api.deleteCheckValue = ProfileDeleteCheck(blockedReason: nil, routedChannels: 0, cronCount: 2, stateDbBytes: 184 * 1024 * 1024,
                                                  standalone: false)
        let model = await make(api)
        XCTAssertEqual(model.rows.map(\.title), ["예약 작업", "대화 기록", "연결된 Discord 채널"])
        XCTAssertEqual(model.rows.map(\.value), ["2개", "184MB", "없음"])
        XCTAssertTrue(model.showsParkHint)
    }

    func testRoutedBlocksWithRejectionText() async {
        let api = FakeAPI()
        api.deleteCheckValue = ProfileDeleteCheck(blockedReason: "routed", routedChannels: 1, cronCount: 0, stateDbBytes: 0, standalone: false)
        let model = await make(api)
        model.typedName = "writing-notes"
        XCTAssertEqual(model.blockedText, "삭제 불가 · Discord 채널 1개가 이 프로필로 연결됨")
        XCTAssertFalse(model.canDelete)
        let outcome = await model.delete()
        XCTAssertNil(outcome)
        XCTAssertTrue(api.profileDeletes.isEmpty)
    }

    func testDefaultIsBlocked() async {
        let model = await make(FakeAPI(), profile("default", display: "", isDefault: true))
        model.typedName = "default"
        XCTAssertEqual(model.blockedText, "삭제 불가 · 기본 프로필")
        XCTAssertFalse(model.canDelete)
        XCTAssertFalse(model.showsParkHint)
    }

    func testOwnGatewayRunningHidesParkHint() async {
        let model = DeleteProfileModel(api: FakeAPI(), profile: profile(), ownGatewayRunning: true)
        XCTAssertFalse(model.showsParkHint)
    }

    func testStandaloneRowAndNoParkHint() async {
        let api = FakeAPI()
        api.deleteCheckValue = ProfileDeleteCheck(blockedReason: nil, routedChannels: 0, cronCount: 1, stateDbBytes: 10, standalone: true)
        let model = await make(api, profile("writing-dev", standalone: true))
        XCTAssertEqual(model.rows.last?.value, "별도 게이트웨이")
        XCTAssertFalse(model.showsParkHint)
    }

    func testSuccessSendsConfirmName() async {
        let api = FakeAPI()
        let model = await make(api)
        model.typedName = "writing-notes"
        let outcome = await model.delete()
        XCTAssertEqual(outcome, .deleted(settling: false))
        XCTAssertEqual(api.profileDeletes.first?.confirmName, "writing-notes")
        XCTAssertEqual(ProfileNotice.deleted(settling: false).text, "삭제됨")
    }

    func testSettlementPendingText() async {
        let api = FakeAPI()
        api.deleteSettlementPending = true
        let model = await make(api)
        model.typedName = "writing-notes"
        let outcome = await model.delete()
        XCTAssertEqual(outcome, .deleted(settling: true))
        XCTAssertEqual(ProfileNotice.deleted(settling: true).text, "삭제됨 · 정리 진행 중")
    }

    func testFailureTexts() async {
        let api = FakeAPI()
        let model = await make(api)
        model.typedName = "writing-notes"
        api.deleteProfileError = .unreachable
        let first = await model.delete()
        XCTAssertNil(first)
        XCTAssertEqual(model.failure?.text, "삭제 실패 · 서버 연결 확인 필요")
        api.deleteProfileError = .server(500)
        _ = await model.delete()
        XCTAssertEqual(model.failure?.text, "삭제 실패 · 서버 오류")
        api.deleteProfileError = .badRequest("confirm_name does not match")
        _ = await model.delete()
        XCTAssertEqual(model.failure?.text, "삭제 실패 · 이름 불일치")
    }

    func testLiveConversationsRefusalShowsReason() async {
        let api = FakeAPI()
        let model = await make(api)
        model.typedName = "writing-notes"
        api.deleteProfileError = .profileConflict("conversations running")
        let outcome = await model.delete()
        XCTAssertNil(outcome)
        XCTAssertEqual(model.failure?.text, "진행 중인 대화 있음 · 끝난 뒤 다시")
        XCTAssertNil(model.blockedText)  // not a permanent block: retry later
    }

    func testConflictTurnsIntoBlockedState() async {
        let api = FakeAPI()
        let model = await make(api)
        model.typedName = "writing-notes"
        api.deleteProfileError = .conflict(nil)
        api.deleteCheckValue = ProfileDeleteCheck(blockedReason: "routed", routedChannels: 2, cronCount: 0, stateDbBytes: 0, standalone: false)
        let outcome = await model.delete()
        XCTAssertNil(outcome)
        XCTAssertEqual(model.blockedText, "삭제 불가 · Discord 채널 2개가 이 프로필로 연결됨")
        XCTAssertFalse(model.canDelete)
    }

    func testStoreRemovesDeletedAndShowsNotice() async {
        let api = FakeAPI()
        api.profilesList = [profile("default", display: "", isDefault: true)]
        let store = ProfilesStore(api: api)
        await store.refresh()
        await store.deleted(name: "writing-notes", settling: true, noticeLifetime: .seconds(60))
        XCTAssertEqual(store.notice?.text, "삭제됨 · 정리 진행 중")
        XCTAssertEqual(store.profiles.map(\.name), ["default"])
        XCTAssertEqual(api.profilesCalls, 2)
    }
}

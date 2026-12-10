import XCTest
@testable import Hermes

private func summary(_ name: String, display: String = "") -> ProfileSummary {
    ProfileSummary(name: name, displayName: display, description: "", isDefault: name == "default", model: nil, provider: nil,
                   standalone: false, parked: false, served: true, skillCount: 0, cronCount: 0, alias: nil)
}

final class NewProfileRulesTests: XCTestCase {
    func testFormat() {
        for ok in ["a", "research-lab", "a_b-1", "0abc", String(repeating: "a", count: 64)] {
            XCTAssertTrue(NewProfileRules.isValidFormat(ok), ok)
        }
        for bad in ["", "-a", "_a", "Abc", "a b", "a.b", "한글", "a/b", String(repeating: "a", count: 65)] {
            XCTAssertFalse(NewProfileRules.isValidFormat(bad), bad)
        }
    }

    func testReservedAndExistingDisableCreate() {
        let existing = ["default", "work-dev"]
        XCTAssertTrue(NewProfileRules.canCreate("research-lab", existing: existing))
        XCTAssertFalse(NewProfileRules.canCreate("", existing: existing))
        for name in ["hermes", "default", "test", "tmp", "root", "sudo"] {
            XCTAssertEqual(NewProfileRules.problem(name, existing: []), .reserved, name)
            XCTAssertFalse(NewProfileRules.canCreate(name, existing: []))
        }
        XCTAssertEqual(NewProfileRules.problem("work-dev", existing: existing), .exists)
        XCTAssertFalse(NewProfileRules.canCreate("work-dev", existing: existing))
        XCTAssertEqual(NewProfileRules.problem("Bad", existing: existing), .format)
    }

    func testRequestBodyBlankAndClone() {
        let blank = APIClient.createProfileBody(name: "lab", displayName: "", description: nil, cloneFrom: nil)
        XCTAssertEqual(blank as? [String: String], ["name": "lab"])
        let clone = APIClient.createProfileBody(name: "lab", displayName: "리서치", description: "조사", cloneFrom: "default")
        XCTAssertEqual(clone as? [String: String],
                       ["name": "lab", "display_name": "리서치", "description": "조사", "clone_from": "default"])
    }

    func testFailureText() {
        XCTAssertEqual(NewProfileRules.failureText(APIError.conflict(nil)), "만들기 실패 · 이미 있는 이름")
        XCTAssertEqual(NewProfileRules.failureText(APIError.badRequest("invalid profile name")), "만들기 실패 · 이름 형식 확인 필요")
        XCTAssertEqual(NewProfileRules.failureText(APIError.badRequest("clone source not found")), "만들기 실패 · 복제할 프로필 없음")
        XCTAssertEqual(NewProfileRules.failureText(APIError.badRequest("display_name must be at most 64 characters")), "만들기 실패 · 표시 이름 너무 김")
        XCTAssertEqual(NewProfileRules.failureText(APIError.badRequest("description must be at most 1000 characters")), "만들기 실패 · 설명 너무 김")
        XCTAssertEqual(NewProfileRules.capped(String(repeating: "가", count: 70), limit: 64).unicodeScalars.count, 64)
        XCTAssertEqual(NewProfileRules.capped("짧음", limit: 64), "짧음")
        XCTAssertEqual(NewProfileRules.failureText(APIError.unreachable), "만들기 실패 · 서버 연결 확인 필요")
        XCTAssertEqual(NewProfileRules.failureText(APIError.server(500)), "만들기 실패 · 서버 오류")
    }
}

@MainActor
final class NewProfileModelTests: XCTestCase {
    private func make(_ api: FakeAPI, from: String = "default") -> NewProfileModel {
        NewProfileModel(api: api, profiles: [summary("default"), summary("work-dev", display: "업무 개발")], cloneFrom: from)
    }

    func testBlankSendsNoCloneSource() async {
        let api = FakeAPI()
        let m = make(api)
        m.name = "lab"
        m.displayName = " 리서치 "
        let detail = await m.create()
        XCTAssertEqual(detail?.summary.name, "lab")
        XCTAssertEqual(api.creates.count, 1)
        XCTAssertEqual(api.creates[0].name, "lab")
        XCTAssertEqual(api.creates[0].displayName, "리서치")
        XCTAssertNil(api.creates[0].cloneFrom)
    }

    func testCloneSendsSource() async {
        let api = FakeAPI()
        let m = make(api, from: "work-dev")
        m.name = "lab"
        m.mode = .clone
        _ = await m.create()
        XCTAssertEqual(api.creates.first?.cloneFrom, "work-dev")
    }

    func testInvalidNameNeverCallsServer() async {
        let api = FakeAPI()
        let m = make(api)
        m.name = "default"
        let detail = await m.create()
        XCTAssertNil(detail)
        XCTAssertTrue(api.creates.isEmpty)
    }

    func testFailureIsReported() async {
        let api = FakeAPI()
        api.createError = .conflict(nil)
        let m = make(api)
        m.name = "lab"
        let detail = await m.create()
        XCTAssertNil(detail)
        XCTAssertEqual(m.failure, "만들기 실패 · 이미 있는 이름")
        XCTAssertFalse(m.creating)
    }

    func testHasInputIgnoresModeOnly() {
        let m = make(FakeAPI())
        m.mode = .clone
        XCTAssertFalse(m.hasInput)
        m.description = "x"
        XCTAssertTrue(m.hasInput)
    }
}

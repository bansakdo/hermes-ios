import XCTest
@testable import Hermes

final class MemoryPresentationTests: XCTestCase {
    func testCharsCountScalarsLikePython() {
        XCTAssertEqual(MemoryPresentation.chars("👍🏽"), 2)
        XCTAssertEqual(MemoryPresentation.chars("한글"), 2)
        XCTAssertEqual(MemoryPresentation.chars("\u{1112}\u{1161}\u{11AB}"), 3)  // NFD 한
    }

    func testProjectedCharsMatchesServerJoin() {
        let s = MemoryTargetState(enabled: true, limit: 100, chars: 7, entries: ["abc", "d"])  // "abc\n§\nd" = 7
        XCTAssertEqual(MemoryPresentation.projectedChars(state: s, replacing: nil, with: "  ef "), 7 + 3 + 2)
        XCTAssertEqual(MemoryPresentation.projectedChars(state: s, replacing: "d", with: nil), 3)
        XCTAssertEqual(MemoryPresentation.projectedChars(state: s, replacing: "abc", with: "x"), 5)
    }

    func testCountAndSummaryText() {
        XCTAssertEqual(MemoryPresentation.countText(1204, limit: 1375), "1,204/1,375자")
        let r = (0..<9).map { MemoryScopeResult(profile: "p\($0)", status: "applied", error: nil) }
            + (0..<4).map { MemoryScopeResult(profile: "m\($0)", status: "missing", error: nil) }
        XCTAssertEqual(MemoryPresentation.summary(r), "13곳 중 9곳 반영 · 4곳 해당 항목 없음")
        let f = r + [MemoryScopeResult(profile: "x", status: "failed", error: "blocked")]
        XCTAssertEqual(MemoryPresentation.summary(f), "14곳 중 9곳 반영 · 4곳 해당 항목 없음 · 1곳 실패: x(보안 검사)")
    }

    func testSummaryNamesEveryFailedProfileWithReason() {
        let r = (0..<11).map { MemoryScopeResult(profile: "p\($0)", status: "applied", error: nil) }
            + [MemoryScopeResult(profile: "support", status: "failed", error: "over_limit"),
               MemoryScopeResult(profile: "beta", status: "failed", error: nil),
               MemoryScopeResult(profile: "gamma", status: "failed", error: "disabled")]
        XCTAssertEqual(MemoryPresentation.summary(r),
                       "14곳 중 11곳 반영 · 3곳 실패: support(한도 초과), beta(알 수 없는 오류), gamma(대화에 넣기 꺼짐)")
        let one = [MemoryScopeResult(profile: "support", status: "failed", error: "over_limit")]
        XCTAssertEqual(MemoryPresentation.summary(one), "1곳 중 1곳 실패: support(한도 초과)")
    }

    func testShortReasonTable() {
        let reasons = ["over_limit": "한도 초과", "blocked": "보안 검사", "changed": "항목이 바뀜", "drift": "파일 형식 오류",
                       "invalid": "잘못된 요청", "disabled": "대화에 넣기 꺼짐", "weird": "알 수 없는 오류"]
        for (code, text) in reasons { XCTAssertEqual(MemoryPresentation.reason(code), text, code) }
        XCTAssertEqual(MemoryPresentation.reason(nil), "알 수 없는 오류")
    }

    func testErrorTexts() {
        XCTAssertEqual(MemoryPresentation.errorText("over_limit"), "저장 불가: 한도 초과")
        XCTAssertEqual(MemoryPresentation.errorText("blocked"), "저장 불가: 보안 검사")
        XCTAssertEqual(MemoryPresentation.errorText("changed"), "항목이 바뀌어 저장 안 됨")
        XCTAssertEqual(MemoryPresentation.errorText("drift"), "저장 불가: 파일 형식 오류")
        XCTAssertEqual(MemoryPresentation.errorText("invalid"), "저장 불가: 빈 내용 또는 구분자")
        XCTAssertEqual(MemoryPresentation.errorText("disabled"), "저장 불가: 대화에 넣기 꺼짐")
        XCTAssertEqual(MemoryPresentation.errorText("failed"), "저장 실패")
        XCTAssertEqual(MemoryPresentation.errorText(nil), "저장 실패")
    }

    func testDecodesServerJSON() throws {
        let json = """
        {"profile":"p","etag":"e","write_approval":true,"pending":2,"targets":{
         "user":{"enabled":true,"limit":1375,"chars":3,"entries":["abc"]},
         "memory":{"enabled":false,"limit":2200,"chars":0,"entries":[]}}}
        """
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        let m = try d.decode(ProfileMemory.self, from: Data(json.utf8))
        XCTAssertTrue(m.writeApproval)
        XCTAssertEqual(m.targets[.user].entries, ["abc"])
        XCTAssertFalse(m.targets[.memory].enabled)
    }
}

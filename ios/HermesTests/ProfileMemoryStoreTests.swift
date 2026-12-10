import XCTest
@testable import Hermes

@MainActor
final class ProfileMemoryStoreTests: XCTestCase {
    func testChangedNoticeAndReload() async {
        let api = FakeAPI()
        api.memoryErrors = [.memory("changed")]
        let store = ProfileMemoryStore(api: api, profile: "p")
        let ok = await store.replace(.user, old: "a", content: "b")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.notice, .error("항목이 바뀌어 저장 안 됨"))
        XCTAssertEqual(store.notice?.isError, true)
        XCTAssertEqual(api.memoryLoads, 1)
        XCTAssertNotNil(store.memory)
    }

    func testOtherCodeShowsErrorTextWithoutReload() async {
        let api = FakeAPI()
        api.memoryErrors = [.memory("over_limit")]
        let store = ProfileMemoryStore(api: api, profile: "p")
        let ok = await store.add(.memory, content: "x")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.notice, .error("저장 불가: 한도 초과"))
        XCTAssertEqual(api.memoryLoads, 0)
    }

    func testAllProfilesAddNoticeIsSummary() async {
        let api = FakeAPI()
        api.memoryResults = [MemoryScopeResult(profile: "a", status: "applied", error: nil),
                             MemoryScopeResult(profile: "b", status: "exists", error: nil)]
        let store = ProfileMemoryStore(api: api, profile: "p")
        let ok = await store.add(.user, content: "x", allProfiles: true)
        XCTAssertTrue(ok)
        XCTAssertEqual(store.notice?.text, "2곳 중 1곳 반영 · 1곳 이미 있음")
        XCTAssertEqual(store.notice?.isError, false)
        XCTAssertEqual(api.memoryWrites.first?.all, true)
    }

    func testAllProfilesSummaryWithFailureIsError() async {
        let api = FakeAPI()
        api.memoryResults = [MemoryScopeResult(profile: "a", status: "applied", error: nil),
                             MemoryScopeResult(profile: "b", status: "failed", error: "over_limit")]
        let store = ProfileMemoryStore(api: api, profile: "p")
        _ = await store.add(.user, content: "x", allProfiles: true)
        XCTAssertEqual(store.notice?.text, "2곳 중 1곳 반영 · 1곳 실패: b(한도 초과)")
        XCTAssertEqual(store.notice?.isError, true)
    }

    func testUnsupportedFlag() async {
        let api = FakeAPI()
        api.memoryErrors = [.memory("memory_unsupported")]
        let store = ProfileMemoryStore(api: api, profile: "p")
        await store.load()
        XCTAssertTrue(store.unsupported)
    }

    func testSettingsSendLoadedEtagAndOnlyChangedField() async {
        let api = FakeAPI()
        let store = ProfileMemoryStore(api: api, profile: "p")
        await store.load()
        await store.setEnabled(.user, false)
        await store.setWriteApproval(true)
        XCTAssertEqual(api.memorySettingSaves[0].etag, "m1")
        XCTAssertEqual(api.memorySettingSaves[0].user, false)
        XCTAssertNil(api.memorySettingSaves[0].memory)
        XCTAssertEqual(api.memorySettingSaves[1].approval, true)
    }
}

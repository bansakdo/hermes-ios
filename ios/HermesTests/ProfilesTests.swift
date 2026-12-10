import XCTest
@testable import Hermes

private func summary(_ name: String = "work-dev", display: String = "업무 개발", isDefault: Bool = false,
                     standalone: Bool = false, parked: Bool = false, served: Bool = true, cron: Int = 0,
                     skills: Int = 0) -> ProfileSummary {
    ProfileSummary(name: name, displayName: display, description: "설명", isDefault: isDefault, model: "gpt-6.2-sol",
                   provider: "openai-codex", standalone: standalone, parked: parked, served: served,
                   skillCount: skills, cronCount: cron, alias: nil)
}

private let listJSON = #"""
{"profiles":[
 {"name":"default","display_name":"","description":"공용 비서","is_default":true,"model":"gpt-6.2-sol","provider":"openai-codex","standalone":false,"parked":false,"served":true,"skill_count":4,"cron_count":0,"alias":null},
 {"name":"writing-dev","display_name":"글쓰기 개발","description":"","is_default":false,"model":null,"provider":null,"standalone":true,"parked":false,"served":false,"skill_count":0,"cron_count":2,"alias":"blog"}]}
"""#

private let detailJSON = #"""
{"name":"work-dev","display_name":"업무 개발","description":"업무 자료","is_default":false,"model":"gpt-6.2-sol","provider":"openai-codex","standalone":false,"parked":true,"served":false,"skill_count":41,"cron_count":23,"alias":null,"reasoning_effort":"medium","soul_bytes":2150,"memory_bytes":12288,"channels":["discord","matrix"],"routed_channels":1,"toolsets":["web","file"],"toolsets_platform":"cli","etag":"abc123"}
"""#

final class ProfilesDecodingTests: XCTestCase {
    private let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()

    func testListDecodes() throws {
        let list = try decoder.decode(ProfilesEnvelope.self, from: Data(listJSON.utf8)).profiles
        XCTAssertEqual(list.map(\.name), ["default", "writing-dev"])
        XCTAssertTrue(list[0].isDefault)
        XCTAssertNil(list[1].model)
        XCTAssertTrue(list[1].standalone)
        XCTAssertEqual(list[1].cronCount, 2)
        XCTAssertEqual(list[1].alias, "blog")
    }

    func testDetailDecodesFlatJSON() throws {
        let d = try decoder.decode(ProfileDetail.self, from: Data(detailJSON.utf8))
        XCTAssertEqual(d.summary.name, "work-dev")
        XCTAssertTrue(d.summary.parked)
        XCTAssertEqual(d.reasoningEffort, "medium")
        XCTAssertEqual(d.soulBytes, 2150)
        XCTAssertEqual(d.memoryBytes, 12288)
        XCTAssertEqual(d.channels, ["discord", "matrix"])
        XCTAssertEqual(d.routedChannels, 1)
        XCTAssertEqual(d.toolsets, ["web", "file"])
        XCTAssertEqual(d.toolsetsPlatform, "cli")
        XCTAssertEqual(d.etag, "abc123")
    }
}

final class ProfilesPresentationTests: XCTestCase {
    func testBadgesDefaultStandaloneParkedAndJobs() {
        XCTAssertEqual(ProfileBadges.for(summary("default", display: "", isDefault: true)).map(\.text), ["기본"])
        XCTAssertEqual(ProfileBadges.for(summary("writing-dev", standalone: true)).map(\.text), ["별도 게이트웨이"])
        XCTAssertEqual(ProfileBadges.for(summary(cron: 23)).map(\.text), ["작업 23"])
        XCTAssertEqual(ProfileBadges.for(summary(parked: true, cron: 2)).map(\.text), ["꺼짐", "작업 2"])
        XCTAssertEqual(ProfileBadges.for(summary(cron: 0)), [])
    }

    func testBadgeTones() {
        XCTAssertEqual(ProfileBadges.for(summary("default", isDefault: true)).first?.tone, .accent)
        XCTAssertEqual(ProfileBadges.for(summary(standalone: true)).first?.tone, .warn)
        XCTAssertEqual(ProfileBadges.for(summary(cron: 1)).first?.tone, .plain)
    }

    func testTitleSlugAndListAvatar() {
        let d = summary("default", display: "", isDefault: true)
        XCTAssertEqual(ProfilePresentation.title(d), "기본")
        XCTAssertEqual(ProfilePresentation.slug(d), "default")
        // 목록 아이콘(M13): 아이콘 없는 기본은 회색 말풍선, 나머지는 표시 이름 앞 2글자.
        XCTAssertEqual(ProfileAvatarContent.make(name: d.name, summary: d), .defaultBubble)
        let a = summary()
        XCTAssertEqual(ProfilePresentation.title(a), "업무 개발")
        XCTAssertEqual(ProfilePresentation.slug(a), "work-dev")
        XCTAssertEqual(ProfileAvatarContent.make(name: a.name, summary: a), .initials("업무", background: nil))
        XCTAssertNil(ProfilePresentation.slug(summary("lab", display: "")))
        XCTAssertEqual(ProfileAvatarContent.make(name: "lab", summary: summary("lab", display: "")), .initials("LA", background: nil))
    }

    func testModelLine() {
        XCTAssertEqual(ProfilePresentation.modelLine(model: "gpt-6.2-sol", effort: "medium"), "gpt-6.2-sol · medium")
        XCTAssertEqual(ProfilePresentation.modelLine(model: "gpt-6.2-sol", effort: nil), "gpt-6.2-sol")
        XCTAssertEqual(ProfilePresentation.modelLine(model: nil, effort: "high"), "모델 미설정")
    }

    func testListHeaderCountsServedOnDefaultGateway() {
        let list = [summary("default", isDefault: true), summary("a"), summary("b", served: false),
                    summary("writing-dev", standalone: true)]
        XCTAssertEqual(ProfilePresentation.listHeader(list), "4개 · 기본 게이트웨이에서 2개 실행")
    }

    func testByteText() {
        XCTAssertEqual(ProfilePresentation.byteText(0), "0B")
        XCTAssertEqual(ProfilePresentation.byteText(512), "512B")
        XCTAssertEqual(ProfilePresentation.byteText(2150), "2.1KB")
        XCTAssertEqual(ProfilePresentation.byteText(2048), "2KB")
        XCTAssertEqual(ProfilePresentation.byteText(12288), "12KB")
        XCTAssertEqual(ProfilePresentation.byteText(3 * 1024 * 1024 / 2), "1.5MB")
    }

    func testStateCellsRunning() {
        let d = ProfileDetail(summary: summary(cron: 23, skills: 41), memoryBytes: 12288, channels: ["discord", "matrix"], routedChannels: 1)
        let cells = ProfilePresentation.stateCells(d)
        XCTAssertEqual(cells[0], ProfileStateCell(title: "기본", caption: "게이트웨이에서 실행"))
        XCTAssertEqual(cells[1], ProfileStateCell(title: "Discord 1", caption: "연결된 채널"))
        XCTAssertEqual(cells[2], ProfileStateCell(title: "23개", caption: "예약 작업"))
        XCTAssertEqual(cells[3], ProfileStateCell(title: "41개 · 12KB", caption: "스킬 · 기억"))
        XCTAssertEqual(ProfilePresentation.channelsText(routed: 3), "Discord 3")
        XCTAssertEqual(ProfilePresentation.channelsText(routed: 0), "없음")
    }

    func testStateCellsStandaloneAndParked() {
        let standalone = ProfileDetail(summary: summary("writing-dev", standalone: true))
        XCTAssertEqual(ProfilePresentation.stateCells(standalone)[0].title, "별도")
        XCTAssertEqual(ProfilePresentation.stateCells(standalone)[1].title, "없음")
        let parked = ProfileDetail(summary: summary(parked: true))
        XCTAssertEqual(ProfilePresentation.stateCells(parked)[0], ProfileStateCell(title: "꺼짐", caption: "봇·예약 작업 멈춤", isWarn: true))
    }

    func testToolsetsBasis() {
        XCTAssertEqual(ProfilePresentation.toolsetsBasis("cli"), "CLI 기준 목록")
        XCTAssertEqual(ProfilePresentation.toolsetsBasis("hermes-app"), "hermes-app 기준 목록")
    }
}

@MainActor
final class ProfilesStoreTests: XCTestCase {
    func testRefreshLoadsProfiles() async {
        let api = FakeAPI()
        api.profilesList = [summary("default", isDefault: true), summary()]
        let store = ProfilesStore(api: api)
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertEqual(store.profiles.map(\.name), ["default", "work-dev"])
    }

    func testFirstFailureThenKeepsListOnLaterFailure() async {
        let api = FakeAPI()
        api.profilesError = .unreachable
        let store = ProfilesStore(api: api)
        await store.refresh()
        XCTAssertTrue(store.loadFailed)
        XCTAssertFalse(store.loaded)

        api.profilesError = nil
        api.profilesList = [summary()]
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)

        api.profilesError = .unreachable
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
        XCTAssertEqual(store.profiles.count, 1)
    }
}

final class ProfilesAPIClientTests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    func testProfilesAndDetailRequests() async throws {
        StubURLProtocol.handler = { _ in (200, Data(listJSON.utf8)) }
        let list = try await client.profiles()
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(list.count, 2)

        StubURLProtocol.handler = { _ in (200, Data(detailJSON.utf8)) }
        let d = try await client.profileDetail(name: "work-dev")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/work-dev")
        XCTAssertEqual(d.etag, "abc123")
    }

    func testDetailNotFound() async {
        StubURLProtocol.handler = { _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        do {
            _ = try await client.profileDetail(name: "nope")
            XCTFail("expected notFound")
        } catch {
            XCTAssertEqual(error as? APIError, .notFound)
        }
    }
}

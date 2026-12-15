// 구현 목적: 도구 연결 목록 스토어가 현재 프로필로 MCP·플러그인을 함께 받고, 실패·프로필 전환·배너 수명을 바르게 다루는지 검증한다.
import XCTest
@testable import Hermes

/// 목록 두 개만 쓰는 가짜. 나머지 메서드는 이 Task의 스토어가 부르지 않는다.
actor FakeToolsAPI: ToolConnectionsAPI {
    struct Failure: Error {}

    var serversByProfile: [String: McpList] = [:]
    var pluginsByProfile: [String: [PluginItem]] = [:]
    var failing = false
    private(set) var mcpCalls: [String] = []
    private(set) var pluginCalls: [String] = []
    var catalogByProfile: [String: CatalogPage] = [:]
    /// 이 프로필의 카탈로그 응답은 gate를 풀 때까지 붙잡아 둔다(늦게 온 응답 시험용).
    var catalogGate: (profile: String, gate: SleepGate)?
    private(set) var catalogProfiles: [String] = []

    func setCatalog(_ page: CatalogPage?, for profile: String) { catalogByProfile[profile] = page }
    func holdCatalog(for profile: String, gate: SleepGate) { catalogGate = (profile, gate) }

    func set(servers: [McpSummary], appChats: String = "all", plugins: [PluginItem] = [], for profile: String) {
        serversByProfile[profile] = McpList(servers: servers, appChatsUseMcp: appChats)
        pluginsByProfile[profile] = plugins
    }

    func setFailing(_ on: Bool) { failing = on }

    func mcpServers(profile: String) async throws -> McpList {
        mcpCalls.append(profile)
        if failing { throw Failure() }
        return serversByProfile[profile] ?? McpList(servers: [], appChatsUseMcp: "all")
    }

    func plugins(profile: String) async throws -> [PluginItem] {
        pluginCalls.append(profile)
        if failing { throw Failure() }
        return pluginsByProfile[profile] ?? []
    }

    func mcpDetail(profile: String, server: String) async throws -> McpDetail { throw Failure() }
    func addMcpServer(profile: String, _ new: NewMcpServer) async throws -> McpCreateResult { throw Failure() }
    func setMcpEnabled(profile: String, server: String, enabled: Bool) async throws -> McpMutation { throw Failure() }
    func setMcpTools(profile: String, server: String, include: [String]?, exclude: [String]?) async throws -> McpMutation {
        throw Failure()
    }
    func testMcpServer(profile: String, server: String) async throws -> McpTestResult { throw Failure() }
    func deleteMcpServer(profile: String, server: String) async throws { throw Failure() }
    func setPluginEnabled(profile: String, key: String, enabled: Bool) async throws -> PluginToggleResult { throw Failure() }
    func savePluginEnv(profile: String, key: String, values: [String: String]) async throws -> PluginItem? { throw Failure() }
    func removePlugin(profile: String, key: String) async throws -> PluginActivation? { throw Failure() }
    func pluginCatalog(profile: String, query: String, limit: Int) async throws -> CatalogPage {
        catalogProfiles.append(profile)
        if let held = catalogGate, held.profile == profile { await held.gate.sleep(.zero) }
        guard let page = catalogByProfile[profile] else { throw Failure() }
        return page
    }
    func installPlugin(profile: String, catalogName: String, env: [String: String]) async throws -> PluginInstallResult {
        throw Failure()
    }
}

private func server(_ name: String, enabled: Bool = true) -> McpSummary {
    McpSummary(name: name, transport: .http, source: "config", plugin: nil, enabled: enabled,
               status: enabled ? .connected : .disabled, errorKind: nil, toolCount: 1, auth: "none")
}

private func item(_ key: String, status: String = "enabled") -> PluginItem {
    PluginItem(key: key, name: key, version: "1.0.0", description: "", source: "catalog", status: status,
               protected: false, removable: true, env: [])
}

private func profile(_ name: String, isDefault: Bool = false) -> ProfileSummary {
    ProfileSummary(name: name, displayName: "", description: "", isDefault: isDefault, model: nil, provider: nil,
                   standalone: false, parked: false, served: true, skillCount: 0, cronCount: 0, alias: nil)
}

@MainActor
final class ToolsStoreTests: XCTestCase {
    func testRefreshLoadsBothListsForCurrentProfile() async {
        let api = FakeToolsAPI()
        await api.set(servers: [server("github")], appChats: "none", plugins: [item("google")], for: "default")
        let store = ToolsStore(api: api)
        XCTAssertEqual(store.profile, "default")
        await store.refresh()
        let mcpCalls = await api.mcpCalls
        let pluginCalls = await api.pluginCalls
        XCTAssertEqual(mcpCalls, ["default"])
        XCTAssertEqual(pluginCalls, ["default"])
        XCTAssertEqual(store.servers.map(\.name), ["github"])
        XCTAssertEqual(store.appChatsUseMcp, "none")
        XCTAssertEqual(store.plugins.map(\.key), ["google"])
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
    }

    func testSelectProfileSwitchesLists() async {
        let api = FakeToolsAPI()
        await api.set(servers: [server("github")], plugins: [item("google")], for: "default")
        await api.set(servers: [server("notion")], plugins: [item("weixin")], for: "work")
        let store = ToolsStore(api: api)
        await store.refresh()
        await store.select(profile: "work")
        XCTAssertEqual(store.profile, "work")
        XCTAssertEqual(store.servers.map(\.name), ["notion"])
        XCTAssertEqual(store.plugins.map(\.key), ["weixin"])
        let mcpCalls = await api.mcpCalls
        XCTAssertEqual(mcpCalls, ["default", "work"])
    }

    func testFirstFailureSetsLoadFailed() async {
        let api = FakeToolsAPI()
        await api.setFailing(true)
        let store = ToolsStore(api: api)
        await store.refresh()
        XCTAssertTrue(store.loadFailed)
        XCTAssertFalse(store.loaded)
    }

    func testLaterFailureKeepsLists() async {
        let api = FakeToolsAPI()
        await api.set(servers: [server("github")], plugins: [item("google")], for: "default")
        let store = ToolsStore(api: api)
        await store.refresh()
        await api.setFailing(true)
        await store.refresh()
        XCTAssertFalse(store.loadFailed)
        XCTAssertEqual(store.servers.map(\.name), ["github"])
        XCTAssertEqual(store.plugins.map(\.key), ["google"])
    }

    func testReplaceAndRemove() async {
        let api = FakeToolsAPI()
        await api.set(servers: [server("github"), server("weather")], plugins: [item("google"), item("weixin")],
                      for: "default")
        let store = ToolsStore(api: api)
        await store.refresh()
        store.replace(server("weather", enabled: false))
        XCTAssertEqual(store.servers.last?.enabled, false)
        store.replace(item("weixin", status: "disabled"))
        XCTAssertEqual(store.plugins.last?.status, "disabled")
        store.removed(server: "github")
        store.removed(plugin: "google")
        XCTAssertEqual(store.servers.map(\.name), ["weather"])
        XCTAssertEqual(store.plugins.map(\.key), ["weixin"])
    }

    func testBannerDisappearsAfterLifetime() async throws {
        let store = ToolsStore(api: FakeToolsAPI())
        store.showBanner("google 켜짐 · 지금 적용", lifetime: .milliseconds(50))
        XCTAssertEqual(store.banner, "google 켜짐 · 지금 적용")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(store.banner)
    }

    /// 앞 배너의 타이머가 뒤에 띄운 배너를 지우지 않는다.
    func testNewerBannerOutlivesOlderTimer() async throws {
        let store = ToolsStore(api: FakeToolsAPI())
        store.showBanner("a", lifetime: .milliseconds(50))
        store.showBanner("b", lifetime: .seconds(5))
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.banner, "b")
    }

    /// 프로필 목록을 받으면 아직 없는 프로필 대신 기본 프로필로 맞추고 다시 받는다.
    func testProfilesLoadPicksDefault() async {
        let api = FakeToolsAPI()
        await api.set(servers: [server("github")], for: "home")
        let store = ToolsStore(api: api)
        await store.setProfiles([profile("work"), profile("home", isDefault: true)])
        XCTAssertEqual(store.profile, "home")
        XCTAssertEqual(store.servers.map(\.name), ["github"])
        XCTAssertEqual(store.profiles.map(\.name), ["work", "home"])
    }
}

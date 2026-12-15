// 구현 목적: 플러그인 상세 화면 모델 — protected 켜기 막음, 켜기 결과·실패 되돌림, 키 저장 규칙, 삭제 가능 여부.
import XCTest
@testable import Hermes

/// 플러그인 상세·카탈로그 화면용 가짜. 호출 기록과 정해 둔 응답·오류만 가진다.
actor FakePluginAPI: ToolConnectionsAPI {
    struct Failure: Error {}

    var toggleResult: PluginToggleResult?
    var toggleError: Error?
    var envResult: PluginItem?
    var removeError: Error?
    var catalogPage = CatalogPage(total: 0, entries: [])
    var installResult: PluginInstallResult?
    var installError: Error?
    var pluginList: [PluginItem]?
    private(set) var toggleCalls: [Bool] = []
    private(set) var envCalls: [[String: String]] = []
    private(set) var removeCalls: [String] = []
    private(set) var catalogCalls: [CatalogCall] = []
    private(set) var installCalls: [InstallCall] = []

    struct CatalogCall: Equatable {
        var query: String
        var limit: Int
    }

    struct InstallCall: Equatable {
        var name: String
        var env: [String: String]
    }

    func setToggle(_ r: PluginToggleResult?, error: Error? = nil) {
        toggleResult = r
        toggleError = error
    }
    func setEnvResult(_ p: PluginItem?) { envResult = p }
    func setPluginList(_ list: [PluginItem]?) { pluginList = list }
    func setRemoveError(_ e: Error?) { removeError = e }
    func setCatalog(_ p: CatalogPage) { catalogPage = p }
    func setInstall(_ r: PluginInstallResult?, error: Error? = nil) {
        installResult = r
        installError = error
    }

    func setPluginEnabled(profile: String, key: String, enabled: Bool) async throws -> PluginToggleResult {
        toggleCalls.append(enabled)
        if let toggleError { throw toggleError }
        guard let toggleResult else { throw Failure() }
        return toggleResult
    }

    func savePluginEnv(profile: String, key: String, values: [String: String]) async throws -> PluginItem? {
        envCalls.append(values)
        guard let envResult else { throw Failure() }
        return envResult
    }

    func removePlugin(profile: String, key: String) async throws -> PluginActivation? {
        removeCalls.append(key)
        if let removeError { throw removeError }
        return .restart
    }

    func pluginCatalog(profile: String, query: String, limit: Int) async throws -> CatalogPage {
        catalogCalls.append(CatalogCall(query: query, limit: limit))
        return catalogPage
    }

    func installPlugin(profile: String, catalogName: String, env: [String: String]) async throws -> PluginInstallResult {
        installCalls.append(InstallCall(name: catalogName, env: env))
        if let installError { throw installError }
        guard let installResult else { throw Failure() }
        return installResult
    }

    func mcpServers(profile: String) async throws -> McpList { throw Failure() }
    func mcpDetail(profile: String, server: String) async throws -> McpDetail { throw Failure() }
    func addMcpServer(profile: String, _ new: NewMcpServer) async throws -> McpCreateResult { throw Failure() }
    func setMcpEnabled(profile: String, server: String, enabled: Bool) async throws -> McpMutation { throw Failure() }
    func setMcpTools(profile: String, server: String, include: [String]?, exclude: [String]?) async throws -> McpMutation {
        throw Failure()
    }
    func testMcpServer(profile: String, server: String) async throws -> McpTestResult { throw Failure() }
    func deleteMcpServer(profile: String, server: String) async throws { throw Failure() }
    func plugins(profile: String) async throws -> [PluginItem] {
        guard let pluginList else { throw Failure() }
        return pluginList
    }
}

func makePlugin(key: String = "google", status: String = "disabled", protected: Bool = false, removable: Bool = true,
                env: [PluginEnvSpec] = []) -> PluginItem {
    PluginItem(key: key, name: key, version: "1.2.0", description: "", source: "catalog", status: status,
               protected: protected, removable: removable, env: env)
}

@MainActor
final class PluginDetailModelTests: XCTestCase {
    func testProtectedCannotToggleAndSkipsAPI() async {
        let api = FakePluginAPI()
        let model = PluginDetailModel(api: api, profile: "default",
                                      item: makePlugin(key: "hermes-app", status: "enabled", protected: true,
                                                       removable: false))
        XCTAssertFalse(model.canToggle)
        let ok = await model.setEnabled(false)
        XCTAssertFalse(ok)
        let calls = await api.toggleCalls
        XCTAssertEqual(calls, [])
        XCTAssertEqual(model.item.status, "enabled")
    }

    func testSetEnabledSuccessStoresActivationAndReplacesItem() async {
        let api = FakePluginAPI()
        let on = makePlugin(status: "enabled")
        await api.setToggle(PluginToggleResult(plugin: on, activation: .partial, unchanged: false))
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin())
        XCTAssertTrue(model.canToggle)
        let ok = await model.setEnabled(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.item, on)
        XCTAssertEqual(model.activation, .partial)
        let calls = await api.toggleCalls
        XCTAssertEqual(calls, [true])
    }

    func testSetEnabledWithoutPluginInResponseReloadsFromList() async {
        let api = FakePluginAPI()
        let on = makePlugin(status: "enabled")
        await api.setToggle(PluginToggleResult(plugin: nil, activation: .now, unchanged: false))
        await api.setPluginList([makePlugin(key: "other"), on])
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin())
        let ok = await model.setEnabled(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.item, on)
        XCTAssertEqual(model.activation, .now)
    }

    func testSetEnabledFailureKeepsItem() async {
        let api = FakePluginAPI()
        await api.setToggle(nil, error: APIError.toolConflict("busy"))
        let original = makePlugin()
        let model = PluginDetailModel(api: api, profile: "default", item: original)
        let ok = await model.setEnabled(true)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.item, original)
        XCTAssertNil(model.activation)
        XCTAssertEqual(model.notice, "저장 실패")
    }

    func testSaveKeysSkipsBlankAndClearsDrafts() async {
        let api = FakePluginAPI()
        let missing = [PluginEnvSpec(name: "A_KEY", description: nil, url: nil, set: false),
                       PluginEnvSpec(name: "B_KEY", description: nil, url: nil, set: false)]
        let saved = makePlugin(env: [PluginEnvSpec(name: "A_KEY", description: nil, url: nil, set: true),
                                     PluginEnvSpec(name: "B_KEY", description: nil, url: nil, set: false)])
        await api.setEnvResult(saved)
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin(env: missing))
        model.keyDrafts = ["A_KEY": "secret", "B_KEY": "   "]
        await model.saveKeys()
        let calls = await api.envCalls
        XCTAssertEqual(calls, [["A_KEY": "secret"]])
        XCTAssertEqual(model.keyDrafts, [:])
        XCTAssertEqual(model.item.env.first { $0.name == "A_KEY" }?.set, true)
        XCTAssertEqual(model.notice, "저장됨")
    }

    func testSaveKeysFailureKeepsDrafts() async {
        let api = FakePluginAPI()
        let model = PluginDetailModel(api: api, profile: "default",
                                      item: makePlugin(env: [PluginEnvSpec(name: "A_KEY", description: nil, url: nil,
                                                                          set: false)]))
        model.keyDrafts = ["A_KEY": "secret"]
        await model.saveKeys()
        XCTAssertEqual(model.notice, "저장 실패")
        XCTAssertEqual(model.keyDrafts, ["A_KEY": "secret"])
    }

    func testSaveKeysWithOnlyBlankSkipsAPI() async {
        let api = FakePluginAPI()
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin())
        model.keyDrafts = ["A_KEY": ""]
        await model.saveKeys()
        let calls = await api.envCalls
        XCTAssertEqual(calls, [])
        XCTAssertFalse(model.hasKeyDrafts)
    }

    func testCanRemoveFollowsRemovable() {
        let api = FakePluginAPI()
        XCTAssertFalse(PluginDetailModel(api: api, profile: "default",
                                         item: makePlugin(removable: false)).canRemove)
        XCTAssertTrue(PluginDetailModel(api: api, profile: "default", item: makePlugin()).canRemove)
    }

    func testRemoveSuccessReturnsActivation() async {
        let api = FakePluginAPI()
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin())
        let result = await model.remove()
        XCTAssertEqual(result, .some(.restart))
        let calls = await api.removeCalls
        XCTAssertEqual(calls, ["google"])
    }

    func testRemoveFailureReturnsNilWithNotice() async {
        let api = FakePluginAPI()
        await api.setRemoveError(APIError.toolConflict("protected"))
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin())
        let result = await model.remove()
        XCTAssertTrue(result == PluginActivation??.none)
        XCTAssertEqual(model.notice, "삭제 실패")
    }

    func testRemoveNotRemovableSkipsAPI() async {
        let api = FakePluginAPI()
        let model = PluginDetailModel(api: api, profile: "default", item: makePlugin(removable: false))
        let result = await model.remove()
        XCTAssertTrue(result == PluginActivation??.none)
        let calls = await api.removeCalls
        XCTAssertEqual(calls, [])
    }

    func testRemovedBannerAndSourceLine() {
        XCTAssertEqual(ToolPresentation.removedBanner(name: "google", activation: .restart),
                       "google 삭제됨 · 게이트웨이 재시작 필요")
        XCTAssertEqual(ToolPresentation.removedBanner(name: "google", activation: nil), "google 삭제됨")
        XCTAssertEqual(PluginDetailView.sourceLine(makePlugin()), "공식 카탈로그 · v1.2.0")
        var noVersion = makePlugin()
        noVersion.version = ""
        XCTAssertEqual(PluginDetailView.sourceLine(noVersion), "공식 카탈로그")
    }
}

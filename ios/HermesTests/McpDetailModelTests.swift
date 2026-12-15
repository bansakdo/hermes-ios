// 구현 목적: MCP 상세 화면 모델 — 켜기 실패 되돌림(test_required), 도구 필터 전송 규칙, 연결 시험 문구, 삭제 가능 여부.
import XCTest
@testable import Hermes

/// 상세 화면용 가짜. 호출 기록과 정해 둔 응답·오류만 가진다.
actor FakeMcpDetailAPI: ToolConnectionsAPI {
    struct Failure: Error {}

    var detail: McpDetail
    var enableError: Error?
    var testResult = McpTestResult(ok: true, errorKind: nil, error: nil, tools: [], needsLogin: false)
    var deleteFails = false
    /// 켜기 응답에서 상세를 뺀다(서버가 쓰기 뒤 상세를 못 읽은 경우).
    var omitServer = false
    private(set) var toolsCalls: [ToolsCall] = []
    private(set) var enableCalls: [Bool] = []
    private(set) var deleteCalls: [String] = []

    struct ToolsCall: Equatable {
        var include: [String]?
        var exclude: [String]?
    }

    init(detail: McpDetail) { self.detail = detail }

    func setEnableError(_ e: Error?) { enableError = e }
    func setOmitServer(_ on: Bool) { omitServer = on }
    func setTestResult(_ r: McpTestResult) { testResult = r }

    func mcpDetail(profile: String, server: String) async throws -> McpDetail { detail }

    func setMcpEnabled(profile: String, server: String, enabled: Bool) async throws -> McpMutation {
        enableCalls.append(enabled)
        if let enableError { throw enableError }
        detail.enabled = enabled
        detail.status = enabled ? .connected : .disabled
        return McpMutation(server: omitServer ? nil : detail, reloaded: true)
    }

    func setMcpTools(profile: String, server: String, include: [String]?, exclude: [String]?) async throws -> McpMutation {
        toolsCalls.append(ToolsCall(include: include, exclude: exclude))
        if include == nil, exclude == nil {
            detail.toolsFilter = nil
        } else {
            detail.toolsFilter = McpToolsFilter(include: include, exclude: exclude)
        }
        return McpMutation(server: detail, reloaded: true)
    }

    func testMcpServer(profile: String, server: String) async throws -> McpTestResult { testResult }

    func deleteMcpServer(profile: String, server: String) async throws {
        deleteCalls.append(server)
        if deleteFails { throw Failure() }
    }

    func mcpServers(profile: String) async throws -> McpList { throw Failure() }
    func addMcpServer(profile: String, _ new: NewMcpServer) async throws -> McpCreateResult { throw Failure() }
    func plugins(profile: String) async throws -> [PluginItem] { throw Failure() }
    func setPluginEnabled(profile: String, key: String, enabled: Bool) async throws -> PluginToggleResult { throw Failure() }
    func savePluginEnv(profile: String, key: String, values: [String: String]) async throws -> PluginItem? { throw Failure() }
    func removePlugin(profile: String, key: String) async throws -> PluginActivation? { throw Failure() }
    func pluginCatalog(profile: String, query: String, limit: Int) async throws -> CatalogPage { throw Failure() }
    func installPlugin(profile: String, catalogName: String, env: [String: String]) async throws -> PluginInstallResult {
        throw Failure()
    }
}

private func makeDetail(transport: McpTransport = .stdio, source: String = "config", enabled: Bool = false,
                        tools: [String] = ["b_tool", "a_tool", "c_tool"]) -> McpDetail {
    McpDetail(name: "files", transport: transport, source: source, plugin: source == "plugin" ? "github" : nil,
              enabled: enabled, status: enabled ? .connected : .disabled, errorKind: nil, toolCount: tools.count,
              auth: "none", url: nil, command: "npx", args: ["-y", "pkg"], envKeys: [], toolsFilter: nil,
              tools: tools.map { McpTool(name: $0, description: "") }, lastTest: nil)
}

@MainActor
final class McpDetailModelTests: XCTestCase {
    func testEnableTestRequiredKeepsStateAndShowsNotice() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        await api.setEnableError(APIError.toolConflict("test_required"))
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        let ok = await model.setEnabled(true)
        XCTAssertFalse(ok)
        XCTAssertEqual(model.detail?.enabled, false)
        XCTAssertEqual(model.notice, "연결 시험 필요")
        XCTAssertFalse(model.busy)
    }

    func testEnableSuccessReplacesDetail() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        let ok = await model.setEnabled(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.detail?.enabled, true)
        XCTAssertEqual(model.detail?.status, .connected)
        let calls = await api.enableCalls
        XCTAssertEqual(calls, [true])
    }

    func testEnableWithoutServerInResponseReloadsDetail() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        await api.setOmitServer(true)
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        let ok = await model.setEnabled(true)
        XCTAssertTrue(ok)
        XCTAssertEqual(model.detail?.enabled, true)
        XCTAssertNil(model.notice)
    }

    func testLoadIncludesAllToolsWithoutFilter() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        XCTAssertEqual(model.included, ["a_tool", "b_tool", "c_tool"])
    }

    func testToolFilterRules() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        // 하나 끄기 → 남은 것 정렬해 include.
        await model.toggleTool("b_tool")
        XCTAssertEqual(model.included, ["a_tool", "c_tool"])
        // 다 끄기 → include [].
        await model.toggleTool("a_tool")
        await model.toggleTool("c_tool")
        XCTAssertEqual(model.included, [])
        // 다시 모두 켜기 → nil/nil.
        await model.selectAll()
        XCTAssertEqual(model.included, ["a_tool", "b_tool", "c_tool"])
        let calls = await api.toolsCalls
        XCTAssertEqual(calls, [
            .init(include: ["a_tool", "c_tool"], exclude: nil),
            .init(include: ["c_tool"], exclude: nil),
            .init(include: [], exclude: nil),
            .init(include: nil, exclude: nil),
        ])
    }

    func testTogglingLastOffToolBackOnSendsNoFilter() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        await model.toggleTool("a_tool")
        await model.toggleTool("a_tool")
        let calls = await api.toolsCalls
        XCTAssertEqual(calls.last, .init(include: nil, exclude: nil))
    }

    func testLoadReadsIncludeAndExcludeFilters() async {
        var d = makeDetail()
        d.toolsFilter = McpToolsFilter(include: ["a_tool"], exclude: nil)
        let api = FakeMcpDetailAPI(detail: d)
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        XCTAssertEqual(model.included, ["a_tool"])

        var e = makeDetail()
        e.toolsFilter = McpToolsFilter(include: nil, exclude: ["a_tool"])
        let api2 = FakeMcpDetailAPI(detail: e)
        let model2 = McpDetailModel(api: api2, profile: "default", name: "files")
        await model2.load()
        XCTAssertEqual(model2.included, ["b_tool", "c_tool"])
    }

    func testRunTestNotices() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        await model.runTest()
        XCTAssertEqual(model.notice, "연결 시험 통과")
        XCTAssertEqual(model.testResult?.ok, true)

        await api.setTestResult(McpTestResult(ok: false, errorKind: "timeout", error: "timed out", tools: [],
                                              needsLogin: false))
        await model.runTest()
        XCTAssertEqual(model.notice, "연결 실패")
    }

    func testCanDeleteOnlyForConfigSource() async {
        let plugin = McpDetailModel(api: FakeMcpDetailAPI(detail: makeDetail(source: "plugin")), profile: "default",
                                    name: "files")
        await plugin.load()
        XCTAssertFalse(plugin.canDelete)
        let config = McpDetailModel(api: FakeMcpDetailAPI(detail: makeDetail()), profile: "default", name: "files")
        await config.load()
        XCTAssertTrue(config.canDelete)
    }

    func testDeleteSuccessReturnsTrue() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        let ok = await model.delete()
        XCTAssertTrue(ok)
        let calls = await api.deleteCalls
        XCTAssertEqual(calls, ["files"])
    }

    func testInitialTestResultFromCreate() async {
        let api = FakeMcpDetailAPI(detail: makeDetail())
        let test = McpTestResult(ok: true, errorKind: nil, error: nil, tools: [], needsLogin: false)
        let model = McpDetailModel(api: api, profile: "default", name: "files", initialTest: test)
        XCTAssertEqual(model.testResult, test)
        XCTAssertEqual(model.notice, "연결 시험 통과")
    }

    func testSummaryMirrorsDetail() async {
        let api = FakeMcpDetailAPI(detail: makeDetail(enabled: true))
        let model = McpDetailModel(api: api, profile: "default", name: "files")
        await model.load()
        XCTAssertEqual(model.summary?.name, "files")
        XCTAssertEqual(model.summary?.enabled, true)
        XCTAssertEqual(model.summary?.toolCount, 3)
    }

    func testStatusLineDropsTransportPrefix() {
        let s = McpSummary(name: "github", transport: .http, source: "config", plugin: nil, enabled: true,
                           status: .connected, errorKind: nil, toolCount: 26, auth: "bearer")
        XCTAssertEqual(ToolPresentation.statusLine(s), "연결됨 · 도구 26개")
        var login = s
        login.status = .needsLogin
        XCTAssertEqual(ToolPresentation.statusLine(login), "로그인 필요 · 맥에서 로그인")
    }
}

import XCTest
@testable import Hermes

final class ToolConnectionsAPITests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var settings: AppSettings!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastBody = nil
        StubURLProtocol.lastRequest = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func stub(_ status: Int, _ json: String) {
        StubURLProtocol.handler = { _ in (status, Data(json.utf8)) }
    }

    private func sentBody() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
    }

    private let detailJSON = #"{"name":"fs","transport":"stdio","source":"config","plugin":null,"enabled":false,"status":"disabled","error_kind":null,"tool_count":0,"auth":"none","url":null,"command":"npx","args":["-y","x"],"env_keys":["K"],"tools_filter":{"include":["a"]},"tools":null,"last_test":{"ok":true,"error_kind":null,"at":1.5}}"#

    func testMcpServersPathAndDecode() async throws {
        stub(200, #"{"servers":[{"name":"a","transport":"http","source":"config","plugin":null,"enabled":true,"status":"needs_login","error_kind":null,"tool_count":0,"auth":"oauth"},{"name":"b","transport":"stdio","source":"plugin","plugin":"p","enabled":true,"status":"weird","error_kind":null,"tool_count":3,"auth":"none"}],"app_chats_use_mcp":"yes"}"#)
        let list = try await client.mcpServers(profile: "work")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/work/mcp")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "GET")
        XCTAssertEqual(list.servers[0].status, .needsLogin)
        XCTAssertEqual(list.servers[0].transport, .http)
        XCTAssertEqual(list.servers[1].status, .configured)
        XCTAssertEqual(list.servers[1].plugin, "p")
        XCTAssertEqual(list.servers[1].toolCount, 3)
        XCTAssertEqual(list.appChatsUseMcp, "yes")
    }

    func testMcpDetailDecode() async throws {
        stub(200, detailJSON)
        let d = try await client.mcpDetail(profile: "work", server: "fs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/work/mcp/fs")
        XCTAssertEqual(d.args, ["-y", "x"])
        XCTAssertEqual(d.envKeys, ["K"])
        XCTAssertEqual(d.toolsFilter?.include, ["a"])
        XCTAssertNil(d.toolsFilter?.exclude)
        XCTAssertNil(d.tools)
        XCTAssertEqual(d.lastTest?.ok, true)
        XCTAssertEqual(d.status, .disabled)
    }

    func testAddStdioBody() async throws {
        stub(201, #"{"server":\#(detailJSON),"test":null,"reloaded":true}"#)
        let new = NewMcpServer(name: "fs", transport: .stdio, command: "npx", args: ["-y", "x"], env: ["K": "v"])
        let r = try await client.addMcpServer(profile: "work", new)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/work/mcp")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.toolTestTimeout)
        XCTAssertNil(r.test)
        XCTAssertTrue(r.reloaded)
        let body = try sentBody()
        XCTAssertEqual(body["name"] as? String, "fs")
        XCTAssertEqual(body["transport"] as? String, "stdio")
        XCTAssertEqual(body["command"] as? String, "npx")
        XCTAssertEqual(body["args"] as? [String], ["-y", "x"])
        XCTAssertEqual(body["env"] as? [String: String], ["K": "v"])
        XCTAssertNil(body["enabled"])
        XCTAssertNil(body["bearer_token"])
        XCTAssertNil(body["url"])
    }

    func testAddHttpBodyIncludesTokenOnlyWhenSet() async throws {
        stub(201, #"{"server":\#(detailJSON),"test":{"ok":false,"error_kind":"timeout","error":"x","tools":[],"needs_login":false},"reloaded":false}"#)
        let r = try await client.addMcpServer(profile: "p", NewMcpServer(name: "h", transport: .http, url: "https://x/mcp", bearerToken: "tok"))
        XCTAssertEqual(r.test?.errorKind, "timeout")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.toolWriteTimeout)
        var body = try sentBody()
        XCTAssertEqual(body["bearer_token"] as? String, "tok")
        XCTAssertEqual(body["url"] as? String, "https://x/mcp")
        XCTAssertNil(body["command"])
        _ = try await client.addMcpServer(profile: "p", NewMcpServer(name: "h", transport: .http, url: "https://x/mcp"))
        body = try sentBody()
        XCTAssertNil(body["bearer_token"])
    }

    func testSetToolsSendsNullsToClear() async throws {
        stub(200, #"{"server":\#(detailJSON),"reloaded":true}"#)
        _ = try await client.setMcpTools(profile: "p", server: "fs", include: nil, exclude: nil)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/mcp/fs/tools")
        let body = try sentBody()
        XCTAssertEqual(body.count, 2)
        XCTAssertTrue(body["include"] is NSNull)
        XCTAssertTrue(body["exclude"] is NSNull)
        _ = try await client.setMcpTools(profile: "p", server: "fs", include: ["a"], exclude: nil)
        let b2 = try sentBody()
        XCTAssertEqual(b2["include"] as? [String], ["a"])
        XCTAssertTrue(b2["exclude"] is NSNull)
    }

    func testEnabledTestDeletePaths() async throws {
        stub(200, #"{"server":\#(detailJSON),"reloaded":true}"#)
        let m = try await client.setMcpEnabled(profile: "p", server: "fs", enabled: true)
        XCTAssertEqual(m.server?.name, "fs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/mcp/fs/enabled")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.toolWriteTimeout)
        XCTAssertEqual(try sentBody()["enabled"] as? Bool, true)

        stub(200, #"{"ok":true,"error_kind":null,"error":null,"tools":[{"name":"t","description":"d"}],"needs_login":false}"#)
        let t = try await client.testMcpServer(profile: "p", server: "fs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/mcp/fs/test")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.toolTestTimeout)
        XCTAssertEqual(t.tools, [McpTool(name: "t", description: "d")])

        stub(200, #"{"deleted":true,"reloaded":true}"#)
        try await client.deleteMcpServer(profile: "p", server: "fs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/mcp/fs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.toolWriteTimeout)
    }

    /// 쓰기는 됐지만 서버가 상세를 못 읽으면 server가 null로 온다(실패가 아니다).
    func testMutationWithoutServerDecodes() async throws {
        stub(200, #"{"server":null,"reloaded":false}"#)
        let m = try await client.setMcpEnabled(profile: "p", server: "fs", enabled: true)
        XCTAssertNil(m.server)
        XCTAssertFalse(m.reloaded)
        stub(201, #"{"server":null,"test":null,"reloaded":true}"#)
        let c = try await client.addMcpServer(profile: "p", NewMcpServer(name: "fs", transport: .stdio, command: "npx"))
        XCTAssertNil(c.server)
    }

    func testPluginResultsWithoutPluginDecode() async throws {
        stub(200, #"{"plugin":null,"activation":"now","unchanged":false}"#)
        let t = try await client.setPluginEnabled(profile: "p", key: "k", enabled: true)
        XCTAssertNil(t.plugin)
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.pluginToggleTimeout)
        stub(200, #"{"plugin":null}"#)
        let saved = try await client.savePluginEnv(profile: "p", key: "k", values: ["A": "b"])
        XCTAssertNil(saved)
        stub(201, #"{"plugin":null,"activation":null,"missing_env":[],"enable_refused":"enable refused: x"}"#)
        let i = try await client.installPlugin(profile: "p", catalogName: "notion", env: [:])
        XCTAssertNil(i.plugin)
        XCTAssertEqual(i.enableRefused, "enable refused: x")
    }

    private let pluginJSON = #"{"key":"observability/langfuse","name":"langfuse","version":"1.0","description":"","source":"catalog","status":"not_enabled","protected":false,"removable":true,"env":[{"name":"LANGFUSE_KEY","description":"k","url":"","set":false}]}"# // gitleaks:allow

    func testPluginEnabledBodyUsesKeyInBody() async throws {
        stub(200, #"{"plugin":\#(pluginJSON),"activation":"next_chat","unchanged":false}"#)
        let r = try await client.setPluginEnabled(profile: "default", key: "observability/langfuse", enabled: true) // gitleaks:allow
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/default/plugins/enabled")
        let body = try sentBody()
        XCTAssertEqual(body["key"] as? String, "observability/langfuse")
        XCTAssertEqual(body["enabled"] as? Bool, true)
        XCTAssertEqual(body.count, 2)
        XCTAssertEqual(r.activation, .nextChat)
        XCTAssertEqual(r.plugin?.env.first?.set, false)
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.pluginToggleTimeout)
        XCTAssertFalse(r.unchanged)
    }

    func testPluginsListEnvRemove() async throws {
        stub(200, #"{"plugins":[\#(pluginJSON)]}"#)
        let list = try await client.plugins(profile: "p")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/plugins")
        XCTAssertEqual(list.first?.key, "observability/langfuse") // gitleaks:allow
        XCTAssertTrue(list.first?.removable == true)

        stub(200, #"{"plugin":\#(pluginJSON)}"#)
        _ = try await client.savePluginEnv(profile: "p", key: "k", values: ["A": "b"])
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/plugins/env")
        XCTAssertEqual(try sentBody()["values"] as? [String: String], ["A": "b"])

        stub(200, #"{"removed":true,"activation":"restart"}"#)
        let a = try await client.removePlugin(profile: "p", key: "k")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/plugins/remove")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.pluginToggleTimeout)
        XCTAssertEqual(a, .restart)
    }

    func testCatalogQuery() async throws {
        stub(200, #"{"total":1,"entries":[{"name":"notion","title":"Notion","description":"","version":"1","tier":"official","installed":false,"requires_env":["NOTION_KEY"],"missing_env":["NOTION_KEY"],"expected_activation":"now"}]}"#)
        let page = try await client.pluginCatalog(profile: "p", query: "notion", limit: 50)
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/plugins/catalog")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.query, "q=notion&limit=50")
        XCTAssertEqual(page.total, 1)
        XCTAssertEqual(page.entries.first?.expectedActivation, .now)
        XCTAssertEqual(page.entries.first?.missingEnv, ["NOTION_KEY"])
    }

    func testInstallBodyAndTimeout() async throws {
        stub(201, #"{"plugin":\#(pluginJSON),"activation":null,"missing_env":["X"]}"#)
        let r = try await client.installPlugin(profile: "p", catalogName: "notion", env: ["A": "b"])
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/p/plugins/install")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.pluginInstallTimeout)
        let body = try sentBody()
        XCTAssertEqual(body["catalog_name"] as? String, "notion")
        XCTAssertEqual(body["env"] as? [String: String], ["A": "b"])
        XCTAssertNil(r.activation)
        XCTAssertEqual(r.missingEnv, ["X"])
        XCTAssertNil(r.enableRefused)
    }

    func testToolConflictMapping() async {
        stub(409, #"{"error":"test_required"}"#)
        do { _ = try await client.setMcpEnabled(profile: "p", server: "fs", enabled: true); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .toolConflict("test_required")) }
        stub(409, #"{"error":"protected"}"#)
        do { _ = try await client.removePlugin(profile: "p", key: "k"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .toolConflict("protected")) }
        stub(409, #"{"error":"stale etag"}"#)
        do { _ = try await client.saveMemorySettings(name: "p", etag: "e", memoryEnabled: true, userEnabled: nil, writeApproval: nil); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .conflict(nil)) }
        stub(400, #"{"error":"invalid","field":"url"}"#)
        do { _ = try await client.mcpServers(profile: "p"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .badRequest("invalid")) }
    }

    func testActivationDecode() throws {
        struct W: Decodable { var activation: PluginActivation? }
        let d = JSONDecoder()
        XCTAssertEqual(try d.decode(W.self, from: Data(#"{"activation":"next_chat"}"#.utf8)).activation, .nextChat)
        XCTAssertNil(try d.decode(W.self, from: Data(#"{"activation":null}"#.utf8)).activation)
    }
}

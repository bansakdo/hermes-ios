// 구현 목적: 도구 연결(MCP 서버·플러그인) 화면이 쓰는 서버 기능과 응답 모델.
// 디자인 패턴: HermesAPI처럼 프로토콜로 떼어 화면 모델 테스트에서 가짜로 바꾼다. 실제 구현은 APIClient 확장.
import Foundation

enum McpTransport: String, Decodable, Equatable, Sendable {
    case http, stdio
}

enum McpStatus: String, Decodable, Equatable, Sendable {
    case connected, connecting, failed, disabled, lazy, configured
    case needsLogin = "needs_login"

    /// 모르는 값은 `.configured`.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = McpStatus(rawValue: raw) ?? .configured
    }
}

struct McpSummary: Decodable, Equatable, Sendable {
    var name: String
    var transport: McpTransport
    var source: String
    var plugin: String?
    var enabled: Bool
    var status: McpStatus
    var errorKind: String?
    var toolCount: Int
    var auth: String
}

struct McpList: Decodable, Equatable, Sendable {
    var servers: [McpSummary]
    var appChatsUseMcp: String
}

struct McpTool: Decodable, Equatable, Sendable {
    var name: String
    var description: String
}

struct McpToolsFilter: Decodable, Equatable, Sendable {
    var include: [String]?
    var exclude: [String]?
}

struct McpLastTest: Decodable, Equatable, Sendable {
    var ok: Bool
    var errorKind: String?
    /// 시험한 시각(서버 epoch 초).
    var at: Double?
}

/// 서버가 요약 필드와 상세 필드를 한 객체로 보낸다.
struct McpDetail: Decodable, Equatable, Sendable {
    var name: String
    var transport: McpTransport
    var source: String
    var plugin: String?
    var enabled: Bool
    var status: McpStatus
    var errorKind: String?
    var toolCount: Int
    var auth: String
    var url: String?
    var command: String?
    var args: [String]
    var envKeys: [String]
    var toolsFilter: McpToolsFilter?
    var tools: [McpTool]?
    var lastTest: McpLastTest?
}

struct McpTestResult: Decodable, Equatable, Sendable {
    var ok: Bool
    var errorKind: String?
    var error: String?
    var tools: [McpTool]
    var needsLogin: Bool
}

struct McpCreateResult: Decodable, Equatable, Sendable {
    /// 저장은 됐지만 서버가 상세를 못 읽으면 nil — 화면이 상세를 다시 받는다.
    var server: McpDetail?
    var test: McpTestResult?
    var reloaded: Bool
}

struct McpMutation: Decodable, Equatable, Sendable {
    /// 저장은 됐지만 서버가 상세를 못 읽으면 nil — 화면이 상세를 다시 받는다.
    var server: McpDetail?
    var reloaded: Bool
}

struct NewMcpServer: Equatable, Sendable {
    var name: String
    var transport: McpTransport
    var url: String?
    var bearerToken: String?
    var command: String?
    var args: [String] = []
    var env: [String: String] = [:]

    /// 서버 본문. 비어 있는 값은 키째 뺀다(`enabled`는 서버가 정한다).
    var body: [String: Any] {
        var b: [String: Any] = ["name": name, "transport": transport.rawValue]
        if let url { b["url"] = url }
        if let bearerToken, !bearerToken.isEmpty { b["bearer_token"] = bearerToken }
        if let command { b["command"] = command }
        if transport == .stdio {
            b["args"] = args
            b["env"] = env
        }
        return b
    }
}

enum PluginActivation: String, Decodable, Equatable, Sendable {
    case now, partial, restart
    case nextChat = "next_chat"

    /// 모르는 값은 가장 보수적인 `.restart`.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = PluginActivation(rawValue: raw) ?? .restart
    }
}

struct PluginEnvSpec: Decodable, Equatable, Sendable {
    var name: String
    var description: String?
    var url: String?
    var set: Bool
}

struct PluginItem: Decodable, Equatable, Sendable {
    var key: String
    var name: String
    var version: String?
    var description: String?
    var source: String
    var status: String
    var protected: Bool
    var removable: Bool
    var env: [PluginEnvSpec]
}

struct PluginToggleResult: Decodable, Equatable, Sendable {
    /// 바뀐 뒤 플러그인을 못 찾으면 nil — 화면이 목록을 다시 받는다.
    var plugin: PluginItem?
    var activation: PluginActivation?
    var unchanged: Bool
}

struct CatalogEntry: Decodable, Equatable, Sendable {
    var name: String
    var title: String?
    var description: String?
    var version: String?
    var tier: String?
    var installed: Bool
    var requiresEnv: [String]
    var missingEnv: [String]
    var expectedActivation: PluginActivation
}

struct CatalogPage: Decodable, Equatable, Sendable {
    var total: Int
    var entries: [CatalogEntry]
}

struct PluginInstallResult: Decodable, Equatable, Sendable {
    /// 설치 뒤 플러그인을 못 찾으면 nil.
    var plugin: PluginItem?
    var activation: PluginActivation?
    var missingEnv: [String]
    /// 파일은 놓였지만 켜기가 거절된 경우의 사유(설치는 된 상태, 꺼짐).
    var enableRefused: String?
}

protocol ToolConnectionsAPI: Sendable {
    func mcpServers(profile: String) async throws -> McpList
    func mcpDetail(profile: String, server: String) async throws -> McpDetail
    func addMcpServer(profile: String, _ new: NewMcpServer) async throws -> McpCreateResult
    func setMcpEnabled(profile: String, server: String, enabled: Bool) async throws -> McpMutation
    /// nil은 JSON null로 보낸다(서버가 그 필터를 지운다).
    func setMcpTools(profile: String, server: String, include: [String]?, exclude: [String]?) async throws -> McpMutation
    func testMcpServer(profile: String, server: String) async throws -> McpTestResult
    func deleteMcpServer(profile: String, server: String) async throws
    func plugins(profile: String) async throws -> [PluginItem]
    func setPluginEnabled(profile: String, key: String, enabled: Bool) async throws -> PluginToggleResult
    /// 저장 뒤 플러그인을 못 찾으면 nil.
    func savePluginEnv(profile: String, key: String, values: [String: String]) async throws -> PluginItem?
    func removePlugin(profile: String, key: String) async throws -> PluginActivation?
    func pluginCatalog(profile: String, query: String, limit: Int) async throws -> CatalogPage
    func installPlugin(profile: String, catalogName: String, env: [String: String]) async throws -> PluginInstallResult
}

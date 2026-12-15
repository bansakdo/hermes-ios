// 구현 목적: 도구 연결 목록의 부제·상태 점·플러그인 출처·적용 문구가 시안 문구(명사형)와 같은지 검증한다.
import XCTest
@testable import Hermes

private func mcp(_ transport: McpTransport = .http, name: String = "github", status: McpStatus,
                 enabled: Bool = true, errorKind: String? = nil, tools: Int = 0) -> McpSummary {
    McpSummary(name: name, transport: transport, source: "config", plugin: nil, enabled: enabled, status: status,
               errorKind: errorKind, toolCount: tools, auth: "none")
}

private func plugin(_ name: String, source: String = "catalog", version: String? = "1.2.0", status: String = "enabled",
                    protected: Bool = false, env: [PluginEnvSpec] = []) -> PluginItem {
    PluginItem(key: name, name: name, version: version, description: "", source: source, status: status,
               protected: protected, removable: !protected, env: env)
}

final class ToolPresentationTests: XCTestCase {
    func testMcpSubtitles() {
        XCTAssertEqual(ToolPresentation.subtitle(mcp(status: .connected, tools: 26)), "주소형 · 연결됨 · 도구 26개")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(.stdio, name: "browser", status: .failed, errorKind: "timeout")),
                       "명령형 · 연결 실패 · 시간 초과")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(status: .failed, errorKind: "auth")), "주소형 · 연결 실패 · 인증 실패")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(status: .failed, errorKind: "other")), "주소형 · 연결 실패")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(name: "notion", status: .needsLogin)), "로그인 필요 · 맥에서 로그인")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(name: "weather", status: .disabled, enabled: false)), "주소형 · 꺼짐")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(status: .lazy)), "주소형 · 사용할 때 연결")
        XCTAssertEqual(ToolPresentation.subtitle(mcp(.stdio, status: .connecting)), "명령형 · 연결 중")
    }

    func testMcpDots() {
        XCTAssertEqual(ToolPresentation.dot(mcp(status: .connected)), .ok)
        XCTAssertEqual(ToolPresentation.dot(mcp(status: .lazy)), .ok)
        XCTAssertEqual(ToolPresentation.dot(mcp(status: .failed)), .warn)
        XCTAssertEqual(ToolPresentation.dot(mcp(status: .needsLogin)), .warn)
        XCTAssertNil(ToolPresentation.dot(mcp(status: .disabled, enabled: false)))
        XCTAssertNil(ToolPresentation.dot(mcp(status: .connecting)))
    }

    /// 실패 점은 warn(주황)이고 빨강 토큰이 아니다.
    func testWarnDotIsNotRed() {
        XCTAssertEqual(ToolDot.warn.token, .warn)
        XCTAssertEqual(ToolDot.ok.token, .connected)
    }

    func testPluginSubtitles() {
        XCTAssertEqual(ToolPresentation.subtitle(plugin("google")), "공식 카탈로그 · v1.2.0")
        XCTAssertEqual(ToolPresentation.subtitle(plugin("browser-use", source: "bundled", version: "1.0.0")),
                       "기본 포함 · v1.0.0")
        XCTAssertEqual(ToolPresentation.subtitle(plugin("hermes-app", source: "user", version: "0.3.0", protected: true)),
                       "직접 설치 · 이 앱의 서버 (끌 수 없음)")
        let weixin = plugin("weixin", status: "not_enabled",
                            env: [PluginEnvSpec(name: "WEIXIN_TOKEN", description: "", url: "", set: false)])
        XCTAssertEqual(ToolPresentation.subtitle(weixin), "꺼짐 · 키 필요 (WEIXIN_TOKEN 없음)")
        XCTAssertEqual(ToolPresentation.subtitle(plugin("x", source: "user", status: "disabled")), "꺼짐 · 직접 설치")
        // 서버는 버전이 없으면 ""를 보낸다.
        XCTAssertEqual(ToolPresentation.subtitle(plugin("y", version: "")), "공식 카탈로그")
        XCTAssertEqual(ToolPresentation.subtitle(plugin("z", version: nil)), "공식 카탈로그")
    }

    func testSourceLabels() {
        XCTAssertEqual(ToolPresentation.sourceLabel("catalog"), "공식 카탈로그")
        XCTAssertEqual(ToolPresentation.sourceLabel("bundled"), "기본 포함")
        XCTAssertEqual(ToolPresentation.sourceLabel("user"), "직접 설치")
        XCTAssertEqual(ToolPresentation.sourceLabel("entrypoint"), "직접 설치")
    }

    func testActivationTexts() {
        XCTAssertEqual(ToolPresentation.activationText(.now), "지금 적용")
        XCTAssertEqual(ToolPresentation.activationText(.partial), "명령·훅 바로 적용, 도구는 다음 대화부터")
        XCTAssertEqual(ToolPresentation.activationText(.nextChat), "다음 대화부터")
        XCTAssertEqual(ToolPresentation.activationText(.restart), "게이트웨이 재시작 필요")
    }

    func testBanner() {
        XCTAssertEqual(ToolPresentation.banner(name: "google", enabled: true, activation: .partial),
                       "google 켜짐 · 명령·훅 바로 적용, 도구는 다음 대화부터")
        XCTAssertEqual(ToolPresentation.banner(name: "weixin", enabled: false, activation: nil), "weixin 꺼짐")
    }

    func testInstalledBanner() {
        let entry = CatalogEntry(name: "notion", title: "Notion", description: nil, version: nil, tier: nil,
                                 installed: false, requiresEnv: [], missingEnv: [], expectedActivation: .now)
        let on = PluginItem(key: "notion", name: "notion", version: nil, description: nil, source: "catalog",
                            status: "enabled", protected: false, removable: true, env: [])
        XCTAssertEqual(ToolPresentation.installedBanner(
            entry: entry, result: PluginInstallResult(plugin: on, activation: .now, missingEnv: [])),
                       "notion 켜짐 · 지금 적용")
        XCTAssertEqual(ToolPresentation.installedBanner(
            entry: entry, result: PluginInstallResult(plugin: nil, activation: nil, missingEnv: [],
                                                      enableRefused: "enable refused: x")),
                       "Notion 설치됨 · 켜기 거절")
        XCTAssertEqual(ToolPresentation.installedBanner(
            entry: entry, result: PluginInstallResult(plugin: nil, activation: .nextChat, missingEnv: [])),
                       "Notion 켜짐 · 다음 대화부터")
    }

    func testProfileLabel() {
        func profile(_ name: String, _ display: String, isDefault: Bool) -> ProfileSummary {
            ProfileSummary(name: name, displayName: display, description: "", isDefault: isDefault, model: nil,
                           provider: nil, standalone: false, parked: false, served: true, skillCount: 0, cronCount: 0,
                           alias: nil)
        }
        XCTAssertEqual(ToolPresentation.profileLabel(profile("default", "Sarah", isDefault: true)), "Sarah (기본)")
        XCTAssertEqual(ToolPresentation.profileLabel(profile("work", "업무", isDefault: false)), "업무")
        XCTAssertEqual(ToolPresentation.profileLabel(profile("work", "", isDefault: false)), "work")
    }

    func testNoPoliteEnding() {
        var texts: [String] = []
        for status in [McpStatus.connected, .connecting, .failed, .disabled, .lazy, .configured, .needsLogin] {
            for t in [McpTransport.http, .stdio] {
                texts.append(ToolPresentation.subtitle(mcp(t, status: status, enabled: status != .disabled,
                                                           errorKind: "timeout", tools: 3)))
            }
        }
        for a in [PluginActivation.now, .partial, .nextChat, .restart] {
            texts.append(ToolPresentation.activationText(a))
            texts.append(ToolPresentation.banner(name: "p", enabled: true, activation: a))
        }
        texts.append(ToolPresentation.subtitle(plugin("w", status: "disabled",
                                                      env: [PluginEnvSpec(name: "K", description: nil, url: nil, set: false)])))
        texts += [ToolPresentation.mcpFootnote, ToolPresentation.noMcpInAppChats]
        for t in texts { XCTAssertFalse(t.contains("해요"), t) }
    }
}

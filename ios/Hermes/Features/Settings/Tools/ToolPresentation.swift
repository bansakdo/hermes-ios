// 구현 목적: 도구 연결 목록(시안 Main/Plugins)의 부제·상태 점·출처·적용 문구를 만든다. 문구는 명사형(시안 그대로).
// 디자인 패턴: 순수 함수 모음. 화면과 스토어는 문구를 직접 만들지 않고 여기서 받는다.
import SwiftUI

/// MCP 행의 상태 점. 연결됨·사용할 때 연결은 초록, 실패·로그인 필요는 warn(빨강 아님).
enum ToolDot: Equatable {
    case ok, warn

    var token: Theme.Token { self == .ok ? .connected : .warn }
    var color: Color { self == .ok ? Theme.connected : Theme.warn }
}

enum ToolPresentation {
    static let mcpFootnote = "바뀐 내용은 게이트웨이 재시작 없이 바로 반영. 플러그인이 넣은 MCP는 켜고 끄기만 가능."
    static let noMcpInAppChats = "이 프로필의 앱 대화는 MCP 도구를 쓰지 않음"

    // MARK: MCP

    static func subtitle(_ s: McpSummary) -> String {
        let kind = s.transport == .http ? "주소형" : "명령형"
        if !s.enabled || s.status == .disabled { return "\(kind) · 꺼짐" }
        switch s.status {
        case .needsLogin:
            return "로그인 필요 · 맥에서 로그인"
        case .connected:
            return "\(kind) · 연결됨 · 도구 \(s.toolCount)개"
        case .failed:
            switch s.errorKind {
            case "timeout": return "\(kind) · 연결 실패 · 시간 초과"
            case "auth": return "\(kind) · 연결 실패 · 인증 실패"
            default: return "\(kind) · 연결 실패"
            }
        case .connecting:
            return "\(kind) · 연결 중"
        case .lazy:
            return "\(kind) · 사용할 때 연결"
        case .configured, .disabled:
            // 런타임 상태를 모르는 켜진 서버.
            return "\(kind) · 켜짐"
        }
    }

    /// 상세 상태 줄(시안 McpDetail): 부제에서 종류 앞말만 뺀 것(`연결됨 · 도구 26개`).
    static func statusLine(_ s: McpSummary) -> String {
        let sub = subtitle(s)
        let prefix = (s.transport == .http ? "주소형" : "명령형") + " · "
        return sub.hasPrefix(prefix) ? String(sub.dropFirst(prefix.count)) : sub
    }

    static func dot(_ s: McpSummary) -> ToolDot? {
        guard s.enabled else { return nil }
        switch s.status {
        case .connected, .lazy: return .ok
        case .failed, .needsLogin: return .warn
        case .connecting, .configured, .disabled: return nil
        }
    }

    // MARK: 플러그인

    static func sourceLabel(_ source: String) -> String {
        switch source {
        case "catalog": "공식 카탈로그"
        case "bundled": "기본 포함"
        // user(깃 주소 설치)·entrypoint(pip 패키지)·모르는 값은 모두 직접 설치.
        default: "직접 설치"
        }
    }

    static func subtitle(_ p: PluginItem) -> String {
        let source = sourceLabel(p.source)
        if p.protected { return "\(source) · 이 앱의 서버 (끌 수 없음)" }
        if p.status != "enabled" {
            let missing = p.env.filter { !$0.set }.map(\.name)
            if !missing.isEmpty { return "꺼짐 · 키 필요 (\(missing.joined(separator: ", ")) 없음)" }
            return "꺼짐 · \(source)"
        }
        guard let version = present(p.version) else { return source }
        return "\(source) · \(version.hasPrefix("v") ? version : "v" + version)"
    }

    static func isOff(_ p: PluginItem) -> Bool { p.status != "enabled" && !p.protected }

    /// 키·이름·설명 중 하나에 검색어가 들어 있으면 맞음(대소문자 무시, 앞뒤 공백 무시). 빈 검색어는 모두 맞음.
    static func matches(_ p: PluginItem, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return true }
        return [p.key, p.name, p.description ?? ""].contains { $0.range(of: q, options: .caseInsensitive) != nil }
    }

    /// 미설치 목록 위 한 줄. 받은 페이지(limit 50)가 카탈로그 전체보다 적으면 앞부분만 본 것임을 밝힌다.
    static func notInstalledCountText(shown: Int, fetched: Int, total: Int) -> String {
        guard fetched < total else { return "미설치 \(shown)개" }
        return "카탈로그 앞 \(fetched)개 중 미설치 \(shown)개 · 나머지는 검색으로"
    }

    /// 플러그인 목록이 비었을 때 문구. 검색 중이면 `검색 결과 없음`.
    static func pluginEmptyText(filter: PluginFilter, query: String) -> String {
        if !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "검색 결과 없음" }
        switch filter {
        case .all: return "플러그인 없음"
        case .installed: return "설치한 플러그인 없음"
        case .bundled: return "기본 포함 플러그인 없음"
        case .notInstalled: return "미설치 플러그인 없음"
        }
    }

    static func activationText(_ a: PluginActivation) -> String {
        switch a {
        case .now: "지금 적용"
        case .partial: "명령·훅 바로 적용, 도구는 다음 대화부터"
        case .nextChat: "다음 대화부터"
        case .restart: "게이트웨이 재시작 필요"
        }
    }

    static func banner(name: String, enabled: Bool, activation: PluginActivation?) -> String {
        let head = "\(name) \(enabled ? "켜짐" : "꺼짐")"
        guard let activation else { return head }
        return "\(head) · \(activationText(activation))"
    }

    /// 설치 배너: 켜졌으면 `<이름> 켜짐 · <적용 문구>`, 켜기가 거절됐으면 `<이름> 설치됨 · 켜기 거절`.
    /// 응답에 플러그인이 없으면 카탈로그 제목을 쓴다.
    static func installedBanner(entry: CatalogEntry, result: PluginInstallResult) -> String {
        let name = result.plugin?.name ?? entry.title ?? entry.name
        if result.enableRefused != nil { return "\(name) 설치됨 · 켜기 거절" }
        return banner(name: name, enabled: result.plugin.map { $0.status == "enabled" } ?? (result.activation != nil),
                      activation: result.activation)
    }

    /// 삭제 배너: `<이름> 삭제됨 · <적용 문구>`.
    static func removedBanner(name: String, activation: PluginActivation?) -> String {
        guard let activation else { return "\(name) 삭제됨" }
        return "\(name) 삭제됨 · \(activationText(activation))"
    }

    // MARK: 프로필

    /// `<표시 이름> (기본)`. 표시 이름이 없으면 영문 이름.
    static func profileLabel(_ p: ProfileSummary) -> String {
        let name = p.displayName.isEmpty ? p.name : p.displayName
        return p.isDefault ? "\(name) (기본)" : name
    }

    /// 서버는 없는 값을 ""로 보낸다.
    static func present(_ text: String?) -> String? {
        guard let text, !text.isEmpty else { return nil }
        return text
    }
}

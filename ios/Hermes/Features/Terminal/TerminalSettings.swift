// 구현 목적: 터미널 설정(접속 대상·tmux·마지막 세션·글자 크기·자주 쓰는 명령)을 UserDefaults에 저장한다.
import Foundation
import Observation

struct QuickCommand: Codable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var command: String
}

@Observable
final class TerminalSettings {
    static let defaultCommands: [QuickCommand] = [
        QuickCommand(name: "게이트웨이 재시작", command: "hermes gateway restart"),
        QuickCommand(name: "게이트웨이 로그", command: "tail -f ~/.hermes/logs/gateway.log"),
        QuickCommand(name: "Hermes 상태", command: "hermes gateway status"),
        QuickCommand(name: "프로세스", command: "htop"),
        QuickCommand(name: "디스크", command: "df -h /"),
    ]
    static let fontSizeRange = 11...17
    static let portRange = 1...65535

    private enum Key {
        static let host = "terminal.host", port = "terminal.port", user = "terminal.user"
        static let tmux = "terminal.useTmux", font = "terminal.fontSize", commands = "terminal.commands"
        static let lastSession = "terminal.lastSession"
        static let lastSessionID = "terminal.lastSessionID", lastSessionCreated = "terminal.lastSessionCreated"
        static let lastConnected = "terminal.lastConnected"
    }

    /// 기본 호스트는 지금 저장된 서버 연결 주소를 따른다(서버 주소를 바꾸면 함께 바뀐다).
    convenience init(defaults: UserDefaults = .standard, app: AppSettings) {
        self.init(defaults: defaults, defaultHost: { app.serverURL.host ?? "" })
    }

    convenience init(defaults: UserDefaults = .standard, serverURL: URL) {
        self.init(defaults: defaults, defaultHost: { serverURL.host ?? "" })
    }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let defaultHost: () -> String

    /// 사용자가 직접 쓴 호스트. 비어 있으면 서버 연결 주소의 호스트로 접속한다(화면에는 채우지 않는다, 설정 정리 리뷰 I1).
    var host: String { didSet { defaults.set(host, forKey: Key.host) } }
    /// 실제로 접속할 호스트: 쓴 호스트(앞뒤 공백 제거), 비었으면 서버 연결 주소의 호스트.
    var effectiveHost: String {
        let typed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        return typed.isEmpty ? defaultHost() : typed
    }
    var port: Int { didSet { defaults.set(port, forKey: Key.port) } }
    /// 서버 URL로는 알 수 없어 기본은 빈 칸이다.
    var user: String { didSet { defaults.set(user, forKey: Key.user) } }
    var useTmux: Bool { didSet { defaults.set(useTmux, forKey: Key.tmux) } }
    /// 마지막으로 붙은 tmux 세션. 터미널을 열면 이 세션에 붙는다(기본 `hermes`).
    var lastSession: String { didSet { defaults.set(lastSession, forKey: Key.lastSession) } }
    /// 마지막 세션의 ID·만든 시각. 맥에서 이름을 바꿔도 다음 접속이 같은 세션으로 이어진다. 모르면 nil.
    var lastSessionRef: TmuxSessionRef? {
        didSet {
            defaults.set(lastSessionRef?.id, forKey: Key.lastSessionID)
            defaults.set(lastSessionRef?.created, forKey: Key.lastSessionCreated)
        }
    }
    /// 터미널이 마지막으로 연결돼 있던 시각(연결될 때와 연결을 닫을 때 적음). 12시간 넘게 지나면 들어올 때
    /// 마지막 세션을 정리한다(`TmuxStaleSession`). 없으면 오래되지 않은 것으로 본다.
    var lastConnected: Date? { didSet { defaults.set(lastConnected, forKey: Key.lastConnected) } }
    var fontSize: Int {
        didSet {
            let clamped = min(max(fontSize, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
            if clamped != fontSize { fontSize = clamped; return }
            defaults.set(fontSize, forKey: Key.font)
        }
    }
    var commands: [QuickCommand] {
        didSet { if let d = try? JSONEncoder().encode(commands) { defaults.set(d, forKey: Key.commands) } }
    }

    /// 접속에 필요한 사용자 이름과 호스트가 모두 있다.
    var isReadyToConnect: Bool {
        !user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !effectiveHost.isEmpty
            && Self.portRange.contains(port)
    }

    /// defaultHost: 저장된 host가 비어 있을 때 접속에 쓸 호스트(서버 연결 주소의 host).
    init(defaults: UserDefaults = .standard, defaultHost: @escaping () -> String) {
        self.defaults = defaults
        self.defaultHost = defaultHost
        host = defaults.string(forKey: Key.host) ?? ""
        port = defaults.object(forKey: Key.port) as? Int ?? 22
        user = defaults.string(forKey: Key.user) ?? ""
        useTmux = defaults.object(forKey: Key.tmux) as? Bool ?? true
        let saved = defaults.string(forKey: Key.lastSession)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        lastSession = saved.isEmpty ? TmuxSessionName.fallback : saved
        let ref = TmuxSessionRef(id: defaults.string(forKey: Key.lastSessionID) ?? "",
                                 created: defaults.object(forKey: Key.lastSessionCreated) as? Int ?? 0)
        lastSessionRef = ref.isValid ? ref : nil
        lastConnected = defaults.object(forKey: Key.lastConnected) as? Date
        let size = defaults.object(forKey: Key.font) as? Int ?? 13
        fontSize = min(max(size, Self.fontSizeRange.lowerBound), Self.fontSizeRange.upperBound)
        commands = defaults.data(forKey: Key.commands).flatMap { try? JSONDecoder().decode([QuickCommand].self, from: $0) }
            ?? Self.defaultCommands
    }
}

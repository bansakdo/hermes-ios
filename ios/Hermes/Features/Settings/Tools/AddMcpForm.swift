// 구현 목적: MCP 서버 추가 입력(시안 AddMcp)의 값·검증·요청 본문·확인 시트용 명령 줄.
// 설계: 값 타입. 상한은 서버와 같은 값을 미리 보여 주는 용도이고, 강제는 서버가 한다.
import Foundation

struct AddMcpForm: Equatable {
    /// 환경 변수 한 줄. 값은 SecureField로만 받는다.
    struct EnvRow: Identifiable, Equatable {
        let id = UUID()
        var key: String
        var value: String

        init(key: String = "", value: String = "") {
            self.key = key
            self.value = value
        }

        var isBlank: Bool { key.trimmingCharacters(in: .whitespaces).isEmpty && value.isEmpty }
    }

    var transport: McpTransport = .http
    var name = ""
    var url = ""
    var token = ""
    var command = ""
    var argsText = ""
    var envRows: [EnvRow] = []

    static let maxArgs = 64
    static let maxArgLength = 1024
    static let maxEnv = 32
    static let maxSecretLength = 4096
    static let maxURLLength = 2048

    private var trimmedName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedURL: String { url.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedCommand: String { command.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var trimmedToken: String { token.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var filledEnvRows: [EnvRow] { envRows.filter { !$0.isBlank } }

    /// 줄마다 앞뒤 공백을 지우고 빈 줄은 뺀다.
    var args: [String] {
        argsText.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    var envKeys: [String] { filledEnvRows.map { $0.key.trimmingCharacters(in: .whitespaces) } }

    /// 확인 시트에 보일 명령 줄. 공백이 든 인자는 따옴표로 감싼다.
    var commandLine: String { Self.commandLine(command: trimmedCommand, args: args) }

    static func commandLine(command: String, args: [String]) -> String {
        ([command] + args.map(quoted)).joined(separator: " ")
    }

    private static func quoted(_ arg: String) -> String {
        guard arg.contains(where: { $0.isWhitespace || $0 == "\"" }) else { return arg }
        return "\"" + arg.replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    /// 첫 번째 입력 문제(명사형). 없으면 nil.
    var validationError: String? {
        if trimmedName.isEmpty { return "이름 필요" }
        if trimmedName.range(of: #"^[A-Za-z0-9_-]{1,64}$"#, options: .regularExpression) == nil {
            return "이름은 영문·숫자·_·- 64자까지"
        }
        switch transport {
        case .http:
            let lower = trimmedURL.lowercased()
            guard lower.hasPrefix("http://") || lower.hasPrefix("https://"),
                  let host = URL(string: trimmedURL)?.host, !host.isEmpty else { return "주소는 http(s)://로 시작" }
            if trimmedURL.count > Self.maxURLLength { return "주소가 너무 김" }
            if trimmedToken.count > Self.maxSecretLength { return "토큰이 너무 김" }
        case .stdio:
            if trimmedCommand.isEmpty { return "명령 필요" }
            let list = args
            if list.count > Self.maxArgs { return "인자는 \(Self.maxArgs)개까지" }
            if list.contains(where: { $0.count > Self.maxArgLength }) { return "인자가 너무 김" }
            let rows = filledEnvRows
            if rows.count > Self.maxEnv { return "환경 변수는 \(Self.maxEnv)개까지" }
            var seen = Set<String>()
            for row in rows {
                let key = row.key.trimmingCharacters(in: .whitespaces)
                if key.range(of: #"^[A-Za-z_][A-Za-z0-9_]{0,63}$"#, options: .regularExpression) == nil {
                    return "환경 변수 이름 확인 필요: \(key.isEmpty ? "(빈 이름)" : key)"
                }
                if !seen.insert(key).inserted { return "환경 변수 이름 중복: \(key)" }
                if row.value.isEmpty { return "환경 변수 값 필요: \(key)" }
                if row.value.count > Self.maxSecretLength { return "환경 변수 값이 너무 김: \(key)" }
            }
        }
        return nil
    }

    /// 서버 요청. `enabled`는 넣지 않는다(http는 서버 기본 켜짐, stdio는 서버가 꺼진 채 저장).
    func request() -> NewMcpServer {
        switch transport {
        case .http:
            return NewMcpServer(name: trimmedName, transport: .http, url: trimmedURL,
                                bearerToken: trimmedToken.isEmpty ? nil : trimmedToken, command: nil)
        case .stdio:
            var env: [String: String] = [:]
            for row in filledEnvRows { env[row.key.trimmingCharacters(in: .whitespaces)] = row.value }
            return NewMcpServer(name: trimmedName, transport: .stdio, url: nil, bearerToken: nil,
                                command: trimmedCommand, args: args, env: env)
        }
    }
}

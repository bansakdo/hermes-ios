// 구현 목적: 맥의 tmux 세션 여러 개(설계 2026-11-30)의 순수 로직. 목록 해석, 이름 정리·검증, 셸 인용, tmux 명령, 줄 문구.
// 설계: Foundation만 쓴다. 명령은 모두 `zsh -lc '<안쪽>'` 한 줄이고, 사용자·맥에서 온 이름은 작은따옴표로만 감싼다.
// tmux 3.8에서 확인: `-F`는 `\t`를 풀지 않고(진짜 탭을 보냄), `-t name`은 앞부분 일치라 `=name`(정확히 일치)을 쓴다.
import Foundation

/// SSH exec 채널 하나의 결과. 채널이 종료 코드 없이 닫히면 `exitStatus`가 nil이다.
struct SSHExecResult: Equatable, Sendable {
    var stdout: String
    var stderr: String
    var exitStatus: Int?

    var succeeded: Bool { exitStatus == 0 }
}

/// `tmux list-sessions` 한 줄.
struct TmuxSession: Equatable, Identifiable, Sendable {
    /// tmux 세션 ID(`$3`). 이름이 바뀌어도 같다.
    var id: String
    var name: String
    var windows: Int
    var activity: Date
    /// 붙어 있는 클라이언트 수(이 앱 포함).
    var attached: Int
    /// 만든 시각(초). 서버를 다시 띄우면 ID가 되풀이되므로 ID와 함께 같은 세션인지 확인하는 데 쓴다. 모르면 0.
    var created: Int = 0

    var ref: TmuxSessionRef? { created > 0 ? TmuxSessionRef(id: id, created: created) : nil }
}

/// 이름이 바뀌어도 같은 세션을 가리키는 표시: 세션 ID와 만든 시각. 서버가 다시 떠서 ID가 겹쳐도 만든 시각이 다르다.
struct TmuxSessionRef: Equatable, Sendable {
    var id: String
    var created: Int

    /// `$숫자` 형식이고 시각이 있을 때만 명령에 쓴다.
    var isValid: Bool { id.count > 1 && id.hasPrefix("$") && id.dropFirst().allSatisfy(\.isNumber) && created > 0 }
}

enum TmuxSessionListError: Error, Equatable {
    case commandFailed
}

enum TmuxSessionList {
    /// ID·이름·창 수·마지막 사용(초)·붙은 클라이언트 수를 진짜 탭으로 나눈다.
    static let format = ["#{session_id}", "#{session_name}", "#{session_windows}", "#{session_activity}", "#{session_attached}",
                         "#{session_created}"]
        .joined(separator: "\t")

    /// 서버가 없으면(`no server running`·소켓 없음) 세션 0개다. 그 밖의 실패는 오류다.
    static func parse(_ result: SSHExecResult) -> Result<[TmuxSession], TmuxSessionListError> {
        guard result.succeeded else {
            return isNoServer(result.stderr) ? .success([]) : .failure(.commandFailed)
        }
        let sessions = result.stdout.split(omittingEmptySubsequences: true) { $0 == "\n" || $0 == "\r\n" }
            .compactMap { parseLine(String($0)) }
        return .success(sessions)
    }

    static func isNoServer(_ stderr: String) -> Bool {
        stderr.contains("no server running")
            || (stderr.contains("error connecting to") && stderr.contains("No such file or directory"))
    }

    /// 첫 칸은 `$`로 시작하는 ID, 끝 칸들은 숫자(창·마지막 사용·붙은 수, 있으면 만든 시각), 그 사이는 이름. 맞지 않으면 nil.
    private static func parseLine(_ raw: String) -> TmuxSession? {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        var fields = line.components(separatedBy: "\t")
        guard fields.count >= 5, fields[0].hasPrefix("$") else { return nil }
        var created = 0
        if fields.count >= 6, fields.suffix(4).allSatisfy({ Int($0) != nil }), let c = Int(fields[fields.count - 1]) {
            created = c
            fields.removeLast()
        }
        guard let windows = Int(fields[fields.count - 3]),
              let activity = TimeInterval(fields[fields.count - 2]),
              let attached = Int(fields[fields.count - 1]) else { return nil }
        let name = fields[1..<(fields.count - 3)].joined(separator: "\t")
        guard !name.isEmpty else { return nil }
        return TmuxSession(id: fields[0], name: name, windows: windows,
                           activity: Date(timeIntervalSince1970: activity), attached: attached, created: created)
    }

    /// 시트에 보일 줄: 지금 세션을 맨 위에, 나머지는 마지막 사용이 최근인 순서. 지금 세션이 목록에 없으면 그 줄을 만든다
    /// (서버에 세션이 없어도 빈 목록이 아니라 지금 세션만 보인다. 붙는 순간 만들어지므로).
    static func rows(_ sessions: [TmuxSession], current: String, now: Date = Date()) -> [TmuxSession] {
        let others = sessions.filter { $0.name != current }.sorted { $0.activity > $1.activity }
        let mine = sessions.first { $0.name == current }
            ?? TmuxSession(id: "", name: current, windows: 1, activity: now, attached: 1)
        return [mine] + others
    }

    /// 지금 세션 찾기: 전에 본 ID가 있으면 그것(맥에서 이름을 바꾼 경우), 없으면 이름이 같은 것. 둘 다 없으면 nil.
    /// ID를 먼저 본다: 지금 세션을 맥에서 바꾸고 같은 이름을 새로 만들었으면, 이름이 아니라 실제로 붙은 쪽이 지금 세션이다.
    /// `created`를 알면 ID와 만든 시각이 둘 다 맞아야 같은 세션이다(서버를 다시 띄워 ID가 되풀이된 경우를 거름).
    static func resolveCurrent(name: String, id: String?, created: Int? = nil,
                               in sessions: [TmuxSession]) -> TmuxSession? {
        if let id, !id.isEmpty,
           let byID = sessions.first(where: { $0.id == id && (created == nil || created == 0 || $0.created == created) }) {
            return byID
        }
        return sessions.first { $0.name == name }
    }
}

enum TmuxSessionName {
    static let maxLength = 32
    static let fallback = "hermes"

    /// 글자·숫자·`-`·`_`·띄어쓰기만 남긴다(대상 구분자로 읽히는 `.`·`:`과 셸·tmux 형식 문자 `#`·`$`·따옴표 등은 뺌).
    /// 앞뒤 공백을 지우고 32자로 자른 뒤 다시 끝 공백을 지운다.
    static func sanitize(_ raw: String) -> String {
        let kept = raw.filter { c in c.isLetter || c.isNumber || c == "-" || c == "_" || c == " " }
        let trimmed = kept.trimmingCharacters(in: .whitespaces)
        return String(trimmed.prefix(maxLength)).trimmingCharacters(in: .whitespaces)
    }

    enum Validation: Equatable {
        case valid(String)
        case empty
        case duplicate

        /// 알림창 아래에 보일 문구.
        var message: String? {
            switch self {
            case .valid: nil
            case .empty: "이름 필요"
            case .duplicate: "이미 있는 이름"
            }
        }
    }

    /// `renaming`: 이름을 바꾸는 세션의 지금 이름(자기 이름은 겹침으로 보지 않음).
    static func validate(_ raw: String, existing: [String], renaming: String? = nil) -> Validation {
        let name = sanitize(raw)
        guard !name.isEmpty else { return .empty }
        if name != renaming, existing.contains(name) { return .duplicate }
        return .valid(name)
    }

    /// 다시 접속(`new-session -A -s`)으로 붙을 수 있는 이름인가. 맥에서 만든 이름의 `:`·`.`은 tmux 3.8이 받지만
    /// `-A`가 대상으로 해석해 실패하므로(`can't find window`), 이런 이름은 제자리 이동만 하고 마지막 세션으로 저장하지 않는다.
    static func canReattach(_ name: String) -> Bool { !name.contains(":") && !name.contains(".") }

    /// `session-2`부터 겹치지 않는 첫 이름.
    static func defaultNewName(existing: [String]) -> String {
        var n = 2
        while existing.contains("session-\(n)") { n += 1 }
        return "session-\(n)"
    }
}

enum ShellQuote {
    /// POSIX 작은따옴표 인용. 안의 `'`는 `'\''`로 바꾼다. 어떤 문자열도 한 낱말이 되고 펼쳐지지 않는다.
    static func single(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

enum TmuxCommand {
    /// 이 앱의 tmux 클라이언트 tty를 `<nonce> <tty>`로 적어 두는 전역 사용자 옵션.
    static let clientOption = "@hermes-app-client"

    /// 로그인 셸로 돌린다(`/opt/homebrew/bin`이 PATH에 들어감).
    static func login(_ inner: String) -> String { "zsh -lc " + ShellQuote.single(inner) }

    /// nonce는 영문·숫자만 쓴다(명령에 따옴표 없이 들어감).
    static func safeNonce(_ nonce: String) -> String { nonce.filter { $0.isASCII && ($0.isLetter || $0.isNumber) } }

    /// `-s`·새 이름처럼 tmux가 형식으로 펼치는 자리에 넣는 이름: `#`을 `##`로 바꾼다
    /// (맥에서 만든 `w#{session_windows}` 같은 이름이 `w`로 바뀌어 다른 세션이 생기지 않게, 3.8에서 확인).
    static func formatEscaped(_ name: String) -> String { name.replacingOccurrences(of: "#", with: "##") }

    /// `-t` 대상: 세션 ID(`$3`)를 알면 ID, 모르면 `=이름`(정확히 일치). 맥에서 만든 이름의 `:`·`.`은 `=이름`에서도
    /// 창·패널 구분자로 읽히므로 ID가 더 튼튼하다(3.8에서 확인). `-t`는 형식으로 펼치지 않는다.
    static func target(_ name: String, id: String? = nil) -> String {
        if let id, id.hasPrefix("$"), id.dropFirst().allSatisfy(\.isNumber), id.count > 1 { return id }
        return "=" + name
    }

    /// 터미널 연결: 세션에 붙고(없으면 만듦) 붙은 클라이언트 tty를 nonce와 함께 적는다(이어지는 명령은 그 클라이언트 문맥에서 돈다).
    /// `ref`가 있으면 그 세션(ID와 만든 시각이 맞을 때)에 먼저 붙는다. 맥에서 이름을 바꿨어도 같은 세션으로 이어지고,
    /// 없거나 서버가 다시 떠서 다른 세션이면 이름으로 붙는다(옛 이름의 빈 세션을 만들지 않게).
    /// `killing`이 있으면(12시간 넘게 쉰 뒤 정리, `TmuxStaleSession`) 그 세션을 끝내고 이름으로 붙는다.
    /// 끝내기 직전에 같은 세션(만든 시각)·붙은 클라이언트 없음·모든 패널 조용함을 다시 보고, 하나라도 어긋나면 끝내지 않는다.
    /// 만든 시각을 모르면 끝내지 않는다.
    static func attach(session: String, ref: TmuxSessionRef? = nil, killing: TmuxSession? = nil, nonce: String) -> String {
        let tag = " \\; set -gF \(clientOption) " + ShellQuote.single("\(safeNonce(nonce)) #{client_tty}")
        let byName = "tmux new-session -A -s \(ShellQuote.single(formatEscaped(session)))" + tag
        if let killing, killing.created > 0, killing.id.count > 1, killing.id.hasPrefix("$"),
           killing.id.dropFirst().allSatisfy(\.isNumber) {
            let id = ShellQuote.single(killing.id)
            // 확인과 접속 사이에 바뀌었을 수 있어 끝내기 직전에 다시 본다: 같은 세션(만든 시각), 붙은 클라이언트 0, 모든 패널 조용함.
            let same = #"[ "$(tmux display -p -t \#(id) '#{session_created} #{session_attached}' 2>/dev/null)" = "\#(killing.created) 0" ]"#
            // 패널 목록을 다시 읽지 못하거나 비어 있으면 바쁜 것으로 본다.
            let quiet = "pp=$(tmux list-panes -s -t \(id) -F '#{pane_pid}' 2>/dev/null) && [ -n \"$pp\" ] && "
                + "! printf '%s\\n' \"$pp\" | while read -r p; do hq \"$p\" || echo busy; done | grep -q ."
            // 하나뿐인 세션을 끝내면 tmux 서버가 내려가므로 새 세션을 임시 이름으로 먼저 만들고, 끝낸 뒤 이름을 맞춘다.
            let temp = ShellQuote.single("hermes-new-\(safeNonce(nonce))")
            // 끝내기나 이름 바꾸기가 실패하면 임시 세션을 지운다(목록에 남지 않게).
            let tempTarget = ShellQuote.single("=hermes-new-\(safeNonce(nonce))")
            let swap = "tmux new-session -d -s \(temp) && { tmux kill-session -t \(id)"
                + " && tmux rename-session -t \(tempTarget) -- \(ShellQuote.single(formatEscaped(session)))"
                + " || tmux kill-session -t \(tempTarget); }"
            return login("\(TmuxStaleSession.quietFunction) if \(same) && \(quiet); then \(swap); fi; \(byName)")
        }
        guard let ref, ref.isValid else { return login(byName) }
        let id = ShellQuote.single(ref.id)
        let check = #"[ "$(tmux display -p -t \#(id) '#{session_created}' 2>/dev/null)" = \#(ref.created) ]"#
        return login("if \(check); then tmux attach-session -t \(id)\(tag); else \(byName); fi")
    }

    static var list: String { login("tmux list-sessions -F " + ShellQuote.single(TmuxSessionList.format)) }

    static func create(_ name: String) -> String {
        login("tmux new-session -d -s \(ShellQuote.single(formatEscaped(name)))")
    }

    static func rename(_ old: String, id: String? = nil, to new: String) -> String {
        login("tmux rename-session -t \(ShellQuote.single(target(old, id: id))) -- \(ShellQuote.single(formatEscaped(new)))")
    }

    static func kill(_ name: String, id: String? = nil) -> String {
        login("tmux kill-session -t \(ShellQuote.single(target(name, id: id)))")
    }

    /// 없을 때만 만든다(지금 세션을 끝낼 때 옮겨 갈 `hermes`).
    static func ensure(_ name: String) -> String {
        let q = ShellQuote.single(formatEscaped(name))
        return login("tmux has-session -t \(ShellQuote.single(target(name))) 2>/dev/null || tmux new-session -d -s \(q)")
    }

    /// 이 연결의 클라이언트만 옮긴다. 적어 둔 nonce가 이번 연결 것이 아니면(다른 기기·지난 연결) 실패(1)로 끝난다.
    static func switchClient(to name: String, id: String? = nil, nonce: String) -> String {
        let check = #"v=$(tmux show -gqv \#(clientOption)); [ "${v%% *}" = \#(safeNonce(nonce)) ]"#
        return login(check + #" && tmux switch-client -c "${v#* }" -t "# + ShellQuote.single(target(name, id: id)))
    }
}

/// 터미널에 12시간 넘게 들어오지 않았다가 들어올 때, 다시 붙을 마지막 세션만 본다.
/// 모든 패널이 빈 셸이면 끝내고 새 세션을, 하나라도 명령이 돌고 있거나 다른 곳(맥)에 붙어 있으면 그 세션은 두고
/// (목록에 남음) 새 세션을 연다.
/// 다른 세션은 건드리지 않는다. 확인은 세션을 열기 전 같은 SSH 연결의 exec 채널 한 번(`probe`)이고,
/// 끝내기는 접속 명령 앞에 붙인다(`TmuxCommand.attach(killing:)`). 그래서 화면이 깜빡이거나 다시 접속하지 않는다.
/// 정리 확인에서 본 패널 하나.
struct TmuxPane: Equatable, Sendable {
    /// `pane_current_command`.
    var command: String
    /// 서버에서 본 결과: 패널 셸이 터미널의 포그라운드 프로세스 그룹이고 자식 프로세스가 없다
    /// (스크립트 실행·`cmd &`·Ctrl-Z로 멈춘 작업이 없다). 모르면 false.
    var quiet: Bool
}

enum TmuxStaleSession {
    static let threshold: TimeInterval = 12 * 60 * 60
    /// 세션 목록과 패널 목록 사이의 줄. 세션 줄은 `$`로 시작하므로 섞이지 않는다.
    static let panesMarker = "hermes-panes"
    /// 빈 셸로 보는 `pane_current_command`(로그인 셸의 `-zsh`, 경로가 붙은 `/bin/sh`도 같음).
    static let shells: Set<String> = ["sh", "bash", "zsh", "fish", "dash", "ksh", "mksh", "tcsh", "csh"]

    /// 마지막 연결 기록이 없거나(업데이트 직후) 미래(시계가 바뀜)면 오래되지 않은 것으로 본다(오늘처럼 붙음).
    static func isStale(lastConnected: Date?, now: Date) -> Bool {
        guard let lastConnected else { return false }
        return now.timeIntervalSince(lastConnected) > threshold
    }

    static func isShell(_ command: String) -> Bool {
        var name = Substring(command)
        if let slash = name.lastIndex(of: "/") { name = name[name.index(after: slash)...] }
        if name.hasPrefix("-") { name = name.dropFirst() }
        return shells.contains(String(name))
    }

    /// 모든 패널이 빈 셸일 때만 비어 있다. 패널을 하나도 못 읽었으면 지우지 않는다(false).
    /// 셸 함수 `hq <pid>`: 그 프로세스가 터미널의 포그라운드 프로세스 그룹(`tpgid`)이고 자식 프로세스가 없으면 성공.
    /// 패널 명령 이름만으로는 `bash deploy.sh`·`sh -c …`·백그라운드(`cmd &`)·멈춘 작업(Ctrl-Z)을 빈 셸과 구별하지 못한다.
    static let quietFunction = #"hq() { [ "$(ps -o tpgid= -p "$1" 2>/dev/null | tr -d ' ')" = "$1" ] && ! pgrep -P "$1" >/dev/null 2>&1; };"#

    /// 모든 패널이 셸이고 서버가 조용하다고 본 경우에만 비어 있다. 패널을 하나도 못 읽었으면 지우지 않는다(false).
    static func isIdle(_ panes: [TmuxPane]) -> Bool {
        !panes.isEmpty && panes.allSatisfy { $0.quiet && isShell($0.command) }
    }

    /// 세션 목록, 구분 줄, 모든 패널의 `세션ID<탭>명령`. 서버가 없으면 첫 명령에서 멈춘다(`no server running`).
    /// 세션 목록, 구분 줄, 모든 패널의 `세션ID<탭>명령<탭>idle|busy`(서버에서 `hq`로 판단).
    /// 서버가 없으면 첫 명령에서 멈추고(`no server running`), 패널 목록이 실패하면 pipefail로 실패한다.
    static var probe: String {
        TmuxCommand.login(quietFunction + " set -o pipefail; "
                          + "tmux list-sessions -F " + ShellQuote.single(TmuxSessionList.format)
                          + " && echo \(panesMarker) && tmux list-panes -a -F "
                          + ShellQuote.single("#{pane_pid} #{session_id}\t#{pane_current_command}")
                          + #" | while read -r p rest; do if hq "$p"; then f=idle; else f=busy; fi; "#
                          + #"printf '%s\t%s\n' "$rest" "$f"; done"#)
    }

    enum Plan: Equatable {
        /// 정리할 것이 없거나 확인하지 못했다. 오늘처럼 마지막 세션에 붙는다.
        case reattach
        /// 마지막 세션이 비어 있다. 끝내고 `fresh`를 새로 연다.
        case replace(old: TmuxSession, fresh: String)
        /// 마지막 세션에서 명령이 돌고 있다. 그대로 두고 `fresh`를 새로 연다.
        case keep(busy: TmuxSession, fresh: String)

        var fresh: String? {
            switch self {
            case .reattach: nil
            case .replace(_, let fresh), .keep(_, let fresh): fresh
            }
        }

        /// 다시 연결 알약 자리에 잠깐 보일 문구(명사형).
        var notice: String? {
            switch self {
            case .reattach: nil
            case .replace: "오래된 세션 정리 · 새 세션"
            case .keep: "실행 중인 세션 유지 · 새 세션"
            }
        }
    }

    /// `probe` 결과로 마지막 세션(`name`, 아는 경우 `ref`)을 어떻게 할지 정한다.
    /// 서버 없음·마지막 세션 없음·패널 목록 실패·알 수 없는 출력은 `.reattach`(아무것도 끝내지 않음).
    static func plan(_ result: SSHExecResult, name: String, ref: TmuxSessionRef?) -> Plan {
        guard result.succeeded else { return .reattach }
        let lines = result.stdout.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        guard let split = lines.firstIndex(of: panesMarker) else { return .reattach }
        let listed = SSHExecResult(stdout: lines[..<split].joined(separator: "\n"), stderr: "", exitStatus: 0)
        guard case .success(let sessions) = TmuxSessionList.parse(listed),
              let last = TmuxSessionList.resolveCurrent(name: name, id: ref?.id, created: ref?.created, in: sessions)
        else { return .reattach }
        // 만든 시각을 모르면 끝내기 직전에 같은 세션인지 확인할 수 없으므로 건드리지 않는다.
        guard last.created > 0 else { return .reattach }
        let panes = lines[(split + 1)...].compactMap { line -> TmuxPane? in
            let fields = line.components(separatedBy: "\t")
            guard fields.count >= 2, fields[0] == last.id else { return nil }
            // 끝 칸이 idle|busy가 아니면 판단이 없는 줄(조용하지 않은 것으로 봄).
            let flagged = fields.count >= 3 && (fields.last == "idle" || fields.last == "busy")
            let command = fields[1..<(flagged ? fields.count - 1 : fields.count)].joined(separator: "\t")
            return TmuxPane(command: command, quiet: flagged && fields.last == "idle")
        }
        if last.attached == 0, isIdle(panes) {
            return .replace(old: last, fresh: freshName(existing: sessions.filter { $0.id != last.id }.map(\.name)))
        }
        return .keep(busy: last, fresh: freshName(existing: sessions.map(\.name)))
    }

    /// 접속 뒤 목록(`sessions`, 못 읽었으면 nil)으로 실제로 일어난 일에 맞는 알림을 고른다.
    /// `.replace`인데 끝내기 직전 확인에 막혀 지난 세션이 남았으면: 그 세션에 다시 붙었으면 알림 없음,
    /// 다른 새 세션이 열렸으면 유지 문구. 목록을 못 읽으면 알 수 없으므로 알림 없음.
    static func outcomeNotice(_ plan: Plan, sessions: [TmuxSession]?, currentID: String?) -> String? {
        guard case .replace(let old, _) = plan else { return plan.notice }
        guard let sessions else { return nil }
        guard sessions.contains(where: { $0.id == old.id && $0.created == old.created }) else { return plan.notice }
        return currentID == old.id ? nil : Plan.keep(busy: old, fresh: "").notice
    }

    /// 기본 이름(`hermes`)이 비어 있으면 그것, 아니면 시트의 새 세션과 같은 `session-N`.
    static func freshName(existing: [String]) -> String {
        existing.contains(TmuxSessionName.fallback) ? TmuxSessionName.defaultNewName(existing: existing) : TmuxSessionName.fallback
    }
}

enum TmuxSessionChoice {
    /// 지금 세션을 끝낸 뒤 옮겨 갈 세션: 남은 것 중 마지막 사용이 가장 최근인 것. 없으면 nil(`hermes`를 새로 만듦).
    static func next(afterKilling name: String, in sessions: [TmuxSession]) -> String? {
        sessions.filter { $0.name != name }.max { $0.activity < $1.activity }?.name
    }
}

enum TmuxSessionText {
    /// `창 N개 · <지금 연결 | 마지막 사용>`, 다른 클라이언트가 붙어 있으면 ` · 맥에서 사용 중`.
    static func detail(_ session: TmuxSession, isCurrent: Bool, now: Date = Date(), calendar: Calendar = .current) -> String {
        var parts = ["창 \(session.windows)개", isCurrent ? "지금 연결" : lastUsed(session.activity, now: now, calendar: calendar)]
        if session.attached > (isCurrent ? 1 : 0) { parts.append("맥에서 사용 중") }
        return parts.joined(separator: " · ")
    }

    static func lastUsed(_ date: Date, now: Date, calendar: Calendar) -> String {
        let seconds = now.timeIntervalSince(date)
        if seconds < 60 { return "방금" }
        if seconds < 3600 { return "\(Int(seconds / 60))분 전" }
        let days = calendar.dateComponents([.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)).day ?? 0
        if days <= 0 { return "\(Int(seconds / 3600))시간 전" }
        if days == 1 { return "어제" }
        return "\(days)일 전"
    }
}

import XCTest
@testable import Hermes

/// 셸 낱말 나누기(테스트용 최소 구현): 작은따옴표·큰따옴표·백슬래시만 안다.
/// 따옴표 밖의 셸 메타 문자나, 큰따옴표 안의 `$`·백틱을 만나면 nil(명령으로 해석될 수 있는 입력).
private enum ShellWords {
    static func split(_ s: String) -> [String]? {
        var words: [String] = []
        var current = ""
        var inWord = false
        var chars = Array(s)[...]
        while let c = chars.popFirst() {
            switch c {
            case "'":
                inWord = true
                guard let end = chars.firstIndex(of: "'") else { return nil }
                current += String(chars[chars.startIndex..<end])
                chars = chars[(end + 1)...]
            case "\"":
                inWord = true
                guard let end = chars.firstIndex(of: "\"") else { return nil }
                let body = chars[chars.startIndex..<end]
                if body.contains("$") || body.contains("`") || body.contains("\\") { return nil }
                current += String(body)
                chars = chars[(end + 1)...]
            case "\\":
                guard let next = chars.popFirst() else { return nil }
                inWord = true
                current.append(next)
            case " ", "\t":
                if inWord { words.append(current); current = ""; inWord = false }
            case ";", "&", "|", "$", "`", "(", ")", "<", ">", "\n", "*", "?", "[", "#", "~", "{", "}":
                return nil
            default:
                inWord = true
                current.append(c)
            }
        }
        if inWord { words.append(current) }
        return words
    }

    /// `zsh -lc '<inner>'`를 풀어 안쪽 명령의 낱말을 돌려준다.
    static func inner(_ command: String) -> [String]? {
        guard let outer = split(command), outer.count == 3, outer[0] == "zsh", outer[1] == "-lc" else { return nil }
        return split(outer[2])
    }
}

final class TerminalSessionsTests: XCTestCase {
    private let tab = "\t"

    // MARK: - list-sessions 해석

    func testParseTabSeparatedLines() throws {
        let out = "$0\thermes\t2\t1796009008\t1\n$3\tbuild\t1\t1796008800\t0\n"
        let sessions = try TmuxSessionList.parse(SSHExecResult(stdout: out, stderr: "", exitStatus: 0)).get()
        XCTAssertEqual(sessions, [
            TmuxSession(id: "$0", name: "hermes", windows: 2, activity: Date(timeIntervalSince1970: 1796009008), attached: 1),
            TmuxSession(id: "$3", name: "build", windows: 1, activity: Date(timeIntervalSince1970: 1796008800), attached: 0),
        ])
    }

    func testParseEmptyOutputIsNoSessions() throws {
        XCTAssertEqual(try TmuxSessionList.parse(SSHExecResult(stdout: "", stderr: "", exitStatus: 0)).get(), [])
    }

    func testNoServerIsNoSessions() throws {
        // tmux 3.8: 소켓이 없으면 `error connecting to … (No such file or directory)`, 죽은 소켓이면 `no server running on …`.
        let missing = SSHExecResult(stdout: "", stderr: "error connecting to /private/tmp/tmux-501/default (No such file or directory)\n", exitStatus: 1)
        let dead = SSHExecResult(stdout: "", stderr: "no server running on /private/tmp/tmux-501/default\n", exitStatus: 1)
        XCTAssertEqual(try TmuxSessionList.parse(missing).get(), [])
        XCTAssertEqual(try TmuxSessionList.parse(dead).get(), [])
    }

    func testOtherFailureIsError() {
        let r = SSHExecResult(stdout: "", stderr: "zsh:1: command not found: tmux\n", exitStatus: 127)
        XCTAssertThrowsError(try TmuxSessionList.parse(r).get())
        XCTAssertThrowsError(try TmuxSessionList.parse(SSHExecResult(stdout: "$0\ta\t1\t1\t0", stderr: "", exitStatus: nil)).get())
    }

    func testOddLinesAreSkippedAndNamesKeepTabs() throws {
        // 로그인 셸이 찍은 줄, 칸이 모자란 줄, 숫자가 아닌 칸은 건너뛴다. 이름 안의 탭은 이름으로 둔다.
        let out = "Last login: today\n$1\tbad\tx\t1\t0\n$2\tshort\n\n$4\tweird\(tab)name\t3\t1796000000\t2\r\n"
        let sessions = try TmuxSessionList.parse(SSHExecResult(stdout: out, stderr: "", exitStatus: 0)).get()
        XCTAssertEqual(sessions.map(\.name), ["weird\tname"])
        XCTAssertEqual(sessions.first?.windows, 3)
        XCTAssertEqual(sessions.first?.attached, 2)
    }

    func testListCommandUsesRealTabs() throws {
        // tmux -F는 `\t`를 풀지 않는다(3.8에서 확인). 진짜 탭 문자를 보내야 한다.
        let words = try XCTUnwrap(ShellWords.inner(TmuxCommand.list))
        XCTAssertEqual(Array(words.prefix(3)), ["tmux", "list-sessions", "-F"])
        XCTAssertEqual(words.last?.components(separatedBy: "\t").count, 6)
        XCTAssertFalse(TmuxCommand.list.contains("\\t"))
    }

    // MARK: - 이름 정리·검증

    func testSanitizeStripsDotColonAndTrims() {
        XCTAssertEqual(TmuxSessionName.sanitize("  my.app:dev  "), "myappdev")
        XCTAssertEqual(TmuxSessionName.sanitize("빌드 로그"), "빌드 로그")
        XCTAssertEqual(TmuxSessionName.sanitize("a;b'c\"d$(e)`f`\\g#h"), "abcdefgh")
        XCTAssertEqual(TmuxSessionName.sanitize("snake_case-1"), "snake_case-1")
        XCTAssertEqual(TmuxSessionName.sanitize(" . : "), "")
    }

    func testSanitizeLimitsTo32Characters() {
        let long = String(repeating: "가", count: 40)
        XCTAssertEqual(TmuxSessionName.sanitize(long).count, 32)
        XCTAssertEqual(TmuxSessionName.sanitize(String(repeating: "a", count: 30) + " b"), String(repeating: "a", count: 30) + " b")
        // 잘린 뒤 끝 공백도 지운다.
        XCTAssertEqual(TmuxSessionName.sanitize(String(repeating: "a", count: 31) + " b"), String(repeating: "a", count: 31))
    }

    func testValidate() {
        let existing = ["hermes", "build"]
        XCTAssertEqual(TmuxSessionName.validate("  ", existing: existing), .empty)
        XCTAssertEqual(TmuxSessionName.validate("..", existing: existing), .empty)
        XCTAssertEqual(TmuxSessionName.validate("build", existing: existing), .duplicate)
        XCTAssertEqual(TmuxSessionName.validate("bu.ild", existing: existing), .duplicate)
        XCTAssertEqual(TmuxSessionName.validate(" notes ", existing: existing), .valid("notes"))
        // 이름 바꾸기: 자기 이름은 겹침이 아니다.
        XCTAssertEqual(TmuxSessionName.validate("build", existing: existing, renaming: "build"), .valid("build"))
        XCTAssertEqual(TmuxSessionName.Validation.empty.message, "이름 필요")
        XCTAssertEqual(TmuxSessionName.Validation.duplicate.message, "이미 있는 이름")
        XCTAssertNil(TmuxSessionName.Validation.valid("x").message)
    }

    func testDefaultNewName() {
        XCTAssertEqual(TmuxSessionName.defaultNewName(existing: ["hermes"]), "session-2")
        XCTAssertEqual(TmuxSessionName.defaultNewName(existing: []), "session-2")
        XCTAssertEqual(TmuxSessionName.defaultNewName(existing: ["hermes", "session-2", "session-3"]), "session-4")
        XCTAssertEqual(TmuxSessionName.defaultNewName(existing: ["session-3"]), "session-2")
    }

    // MARK: - 셸 인용

    func testQuoteSurvivesHostileInput() throws {
        let hostile = ["a'; touch /tmp/pwn; echo '", "$(touch /tmp/pwn)", "`id`", "x\"y", "a\\'b", "; rm -rf ~", "'", "''", "#{session_name}"]
        for name in hostile {
            // 정리하지 않은 이름도 인용만으로 한 낱말로 남는다.
            XCTAssertEqual(ShellWords.split(ShellQuote.single(name)), [name], name)
            XCTAssertEqual(try XCTUnwrap(ShellWords.inner(TmuxCommand.create(name)), name),
                           ["tmux", "new-session", "-d", "-s", TmuxCommand.formatEscaped(name)])
            XCTAssertEqual(try XCTUnwrap(ShellWords.inner(TmuxCommand.kill(name)), name),
                           ["tmux", "kill-session", "-t", "=" + name])
            XCTAssertEqual(try XCTUnwrap(ShellWords.inner(TmuxCommand.rename(name, to: name + "2")), name),
                           ["tmux", "rename-session", "-t", "=" + name, "--", TmuxCommand.formatEscaped(name + "2")])
        }
    }

    func testAttachCommandFromLastSession() throws {
        XCTAssertNil(TerminalCommand.exec(useTmux: false, session: "hermes", nonce: "ab12"))
        let command = try XCTUnwrap(TerminalCommand.exec(useTmux: true, session: "build", nonce: "ab12"))
        XCTAssertEqual(command, #"zsh -lc 'tmux new-session -A -s '\''build'\'' \; set -gF @hermes-app-client '\''ab12 #{client_tty}'\'''"#)
        let words = try XCTUnwrap(ShellWords.split(command))
        XCTAssertEqual(words.count, 3)
        XCTAssertEqual(ShellWords.split(words[2]),
                       ["tmux", "new-session", "-A", "-s", "build", ";", "set", "-gF", "@hermes-app-client", "ab12 #{client_tty}"])
        // 이름에 따옴표가 있어도 바깥 명령은 세 낱말 그대로이고, 안쪽에서도 이름 한 낱말이다.
        let hostile = try XCTUnwrap(TerminalCommand.exec(useTmux: true, session: "a'; id; '", nonce: "ab12"))
        let outer = try XCTUnwrap(ShellWords.split(hostile))
        XCTAssertEqual(outer.count, 3)
        XCTAssertEqual(Array(try XCTUnwrap(ShellWords.split(outer[2])).prefix(5)), ["tmux", "new-session", "-A", "-s", "a'; id; '"])
    }

    func testSwitchCommandChecksNonceAndQuotesTarget() throws {
        let command = TmuxCommand.switchClient(to: "it's", nonce: "ab12")
        let outer = try XCTUnwrap(ShellWords.split(command))
        XCTAssertEqual(outer.count, 3)
        XCTAssertEqual(outer[2], #"v=$(tmux show -gqv @hermes-app-client); [ "${v%% *}" = ab12 ] && tmux switch-client -c "${v#* }" -t '=it'\''s'"#)
        // 숫자·영문 소문자가 아닌 nonce는 쓰지 않는다.
        XCTAssertTrue(TmuxCommand.switchClient(to: "x", nonce: "a;b $(id)").contains(#"= abid ]"#))
    }

    func testFormatCharactersAreEscapedWhereTmuxExpands() throws {
        // M1: `-s`와 새 이름은 tmux가 형식으로 펼친다. `#`을 `##`로 바꿔 맥에서 만든 이름 그대로 붙게 한다(3.8에서 확인).
        let attach = try XCTUnwrap(ShellWords.split(try XCTUnwrap(TerminalCommand.exec(useTmux: true, session: "w#{session_windows}", nonce: "n1"))))
        XCTAssertEqual(Array(try XCTUnwrap(ShellWords.split(attach[2])).prefix(5)), ["tmux", "new-session", "-A", "-s", "w##{session_windows}"])
        XCTAssertEqual(ShellWords.inner(TmuxCommand.create("p#(id)")), ["tmux", "new-session", "-d", "-s", "p##(id)"])
        XCTAssertTrue(TmuxCommand.ensure("x#y").contains("-s '\\''x##y'\\''"))
        // `-t` 대상은 펼치지 않으므로 그대로 둔다.
        XCTAssertEqual(ShellWords.inner(TmuxCommand.kill("w#{x}")), ["tmux", "kill-session", "-t", "=w#{x}"])
        XCTAssertEqual(ShellWords.inner(TmuxCommand.rename("w#{x}", to: "a#b")), ["tmux", "rename-session", "-t", "=w#{x}", "--", "a##b"])
    }

    func testParseReadsCreatedWhenPresent() throws {
        let out = "$3\tmain\t2\t1796000100\t1\t1796000000\n$4\told\t1\t1796000050\t0\n"
        let sessions = try TmuxSessionList.parse(SSHExecResult(stdout: out, stderr: "", exitStatus: 0)).get()
        XCTAssertEqual(sessions.map(\.name), ["main", "old"])
        XCTAssertEqual(sessions[0].ref, TmuxSessionRef(id: "$3", created: 1_796_000_000))
        XCTAssertEqual(sessions[0].windows, 2)
        XCTAssertNil(sessions[1].ref)
    }

    func testAttachByRememberedIDFallsBackToName() throws {
        // M4: ID와 만든 시각이 맞는 세션이 있으면 그 세션에, 없으면 이름으로 붙는다. 어느 쪽이든 nonce 표시를 남긴다.
        let ref = TmuxSessionRef(id: "$3", created: 1_796_000_000)
        let command = TmuxCommand.attach(session: "w#{x}", ref: ref, nonce: "n1")
        let outer = try XCTUnwrap(ShellWords.split(command))
        XCTAssertEqual(outer.count, 3)
        XCTAssertEqual(outer[2], #"if [ "$(tmux display -p -t '$3' '#{session_created}' 2>/dev/null)" = 1796000000 ]; "#
                       + #"then tmux attach-session -t '$3' \; set -gF @hermes-app-client 'n1 #{client_tty}'; "#
                       + #"else tmux new-session -A -s 'w##{x}' \; set -gF @hermes-app-client 'n1 #{client_tty}'; fi"#)
        // 형식이 틀린 표시는 쓰지 않는다(이름으로만).
        XCTAssertEqual(TmuxCommand.attach(session: "a", ref: TmuxSessionRef(id: "$3; id", created: 1), nonce: "n1"),
                       TmuxCommand.attach(session: "a", nonce: "n1"))
        XCTAssertEqual(TmuxCommand.attach(session: "a", ref: TmuxSessionRef(id: "$3", created: 0), nonce: "n1"),
                       TmuxCommand.attach(session: "a", nonce: "n1"))
        XCTAssertEqual(TerminalCommand.exec(useTmux: true, session: "a", ref: ref, nonce: "n1"),
                       TmuxCommand.attach(session: "a", ref: ref, nonce: "n1"))
    }

    func testResolveCurrentChecksCreatedWithID() {
        let s = [TmuxSession(id: "$3", name: "notes", windows: 1, activity: Date(), attached: 0, created: 200),
                 TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(), attached: 1, created: 201)]
        XCTAssertEqual(TmuxSessionList.resolveCurrent(name: "hermes", id: "$3", created: 100, in: s)?.id, "$0")
        XCTAssertEqual(TmuxSessionList.resolveCurrent(name: "hermes", id: "$3", created: 200, in: s)?.id, "$3")
    }

    func testTargetPrefersSessionID() {
        XCTAssertEqual(TmuxCommand.target("a:b.c", id: "$7"), "$7")
        XCTAssertEqual(TmuxCommand.target("a", id: nil), "=a")
        XCTAssertEqual(TmuxCommand.target("a", id: ""), "=a")
        XCTAssertEqual(TmuxCommand.target("a", id: "$"), "=a")
        XCTAssertEqual(TmuxCommand.target("a", id: "$1; id"), "=a")
        XCTAssertEqual(ShellWords.inner(TmuxCommand.kill("a:b.c", id: "$7")), ["tmux", "kill-session", "-t", "$7"])
        XCTAssertTrue(TmuxCommand.switchClient(to: "a:b.c", id: "$7", nonce: "n1").hasSuffix(#"-t '\''$7'\'''"#))
        XCTAssertFalse(TmuxSessionName.canReattach("a:b.c"))
        XCTAssertFalse(TmuxSessionName.canReattach("a.b"))
        XCTAssertTrue(TmuxSessionName.canReattach("w#{x}"))
    }

    // MARK: - 끝낸 뒤 옮겨 갈 세션

    func testNextSessionAfterKillingCurrent() {
        let s = [
            TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(timeIntervalSince1970: 300), attached: 1),
            TmuxSession(id: "$1", name: "old", windows: 1, activity: Date(timeIntervalSince1970: 100), attached: 0),
            TmuxSession(id: "$2", name: "recent", windows: 1, activity: Date(timeIntervalSince1970: 200), attached: 0),
        ]
        XCTAssertEqual(TmuxSessionChoice.next(afterKilling: "hermes", in: s), "recent")
        XCTAssertEqual(TmuxSessionChoice.next(afterKilling: "recent", in: s), "hermes")
        XCTAssertNil(TmuxSessionChoice.next(afterKilling: "hermes", in: [s[0]]))
        XCTAssertNil(TmuxSessionChoice.next(afterKilling: "hermes", in: []))
    }

    // MARK: - 줄 문구

    func testRowDetailText() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(identifier: "Asia/Seoul"))
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 11, day: 30, hour: 9, minute: 40)))
        func session(_ ago: TimeInterval, windows: Int = 1, attached: Int = 0) -> TmuxSession {
            TmuxSession(id: "$9", name: "x", windows: windows, activity: now.addingTimeInterval(-ago), attached: attached)
        }
        func text(_ s: TmuxSession, current: Bool = false) -> String {
            TmuxSessionText.detail(s, isCurrent: current, now: now, calendar: calendar)
        }
        XCTAssertEqual(text(session(10, windows: 2, attached: 1), current: true), "창 2개 · 지금 연결")
        XCTAssertEqual(text(session(10, windows: 2, attached: 2), current: true), "창 2개 · 지금 연결 · 맥에서 사용 중")
        XCTAssertEqual(text(session(30)), "창 1개 · 방금")
        XCTAssertEqual(text(session(180)), "창 1개 · 3분 전")
        XCTAssertEqual(text(session(3 * 3600)), "창 1개 · 3시간 전")
        XCTAssertEqual(text(session(12 * 3600, attached: 1)), "창 1개 · 어제 · 맥에서 사용 중")
        XCTAssertEqual(text(session(50 * 3600, windows: 3)), "창 3개 · 2일 전")
    }

    func testRowsPutCurrentFirstAndAddItWhenMissing() {
        let s = [
            TmuxSession(id: "$1", name: "old", windows: 1, activity: Date(timeIntervalSince1970: 100), attached: 0),
            TmuxSession(id: "$2", name: "recent", windows: 1, activity: Date(timeIntervalSince1970: 200), attached: 0),
            TmuxSession(id: "$0", name: "hermes", windows: 2, activity: Date(timeIntervalSince1970: 50), attached: 1),
        ]
        XCTAssertEqual(TmuxSessionList.rows(s, current: "hermes").map(\.name), ["hermes", "recent", "old"])
        // 서버에 세션이 없으면 빈 목록이 아니라 지금 세션만 보인다.
        let rows = TmuxSessionList.rows([], current: "hermes", now: Date(timeIntervalSince1970: 9))
        XCTAssertEqual(rows.map(\.name), ["hermes"])
        XCTAssertEqual(rows.first?.windows, 1)
    }

    func testCurrentFollowsRenameBySessionID() {
        let s = [TmuxSession(id: "$0", name: "renamed", windows: 1, activity: Date(), attached: 1)]
        XCTAssertEqual(TmuxSessionList.resolveCurrent(name: "hermes", id: "$0", in: s), s[0])
        XCTAssertEqual(TmuxSessionList.resolveCurrent(name: "renamed", id: nil, in: s), s[0])
        XCTAssertNil(TmuxSessionList.resolveCurrent(name: "hermes", id: nil, in: s))
        XCTAssertNil(TmuxSessionList.resolveCurrent(name: "hermes", id: "$5", in: s))
        // M3: 지금 세션(`$1`)을 맥에서 `b`로 바꾸고 새 `a`(`$5`)를 만들면, 붙어 있는 `$1`이 지금 세션이다.
        let both = [TmuxSession(id: "$5", name: "a", windows: 1, activity: Date(), attached: 0),
                    TmuxSession(id: "$1", name: "b", windows: 1, activity: Date(), attached: 1)]
        XCTAssertEqual(TmuxSessionList.resolveCurrent(name: "a", id: "$1", in: both)?.id, "$1")
    }

    // MARK: - 마지막 세션 저장

    func testLastSessionPersistsAndDefaultsToHermes() throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "http://my-mac.local:8643"))
        let first = TerminalSettings(defaults: defaults, serverURL: url)
        XCTAssertEqual(first.lastSession, "hermes")
        first.lastSession = "build"
        XCTAssertEqual(TerminalSettings(defaults: defaults, serverURL: url).lastSession, "build")
        XCTAssertNil(first.lastSessionRef)
        first.lastSessionRef = TmuxSessionRef(id: "$3", created: 1_796_000_000)
        XCTAssertEqual(TerminalSettings(defaults: defaults, serverURL: url).lastSessionRef, TmuxSessionRef(id: "$3", created: 1_796_000_000))
        first.lastSessionRef = nil
        XCTAssertNil(TerminalSettings(defaults: defaults, serverURL: url).lastSessionRef)
        defaults.set("   ", forKey: "terminal.lastSession")
        XCTAssertEqual(TerminalSettings(defaults: defaults, serverURL: url).lastSession, "hermes")
    }

    // MARK: - 12시간 넘게 쉰 뒤 들어올 때 마지막 세션 정리

    func testStaleOnlyAfterTwelveHours() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertFalse(TmuxStaleSession.isStale(lastConnected: nil, now: now))   // 기록 없음(업데이트 직후)은 오늘처럼
        XCTAssertFalse(TmuxStaleSession.isStale(lastConnected: now.addingTimeInterval(-12 * 3600), now: now))
        XCTAssertTrue(TmuxStaleSession.isStale(lastConnected: now.addingTimeInterval(-12 * 3600 - 1), now: now))
        XCTAssertFalse(TmuxStaleSession.isStale(lastConnected: now.addingTimeInterval(3600), now: now))  // 시계가 뒤로 감
    }

    func testIdleMeansEveryPaneIsAQuietShell() {
        let quiet = { (c: String) in TmuxPane(command: c, quiet: true) }
        XCTAssertTrue(TmuxStaleSession.isIdle([quiet("zsh")]))
        XCTAssertTrue(TmuxStaleSession.isIdle(["-zsh", "bash", "/bin/sh", "fish", "dash", "tcsh", "ksh", "-csh"].map(quiet)))
        XCTAssertFalse(TmuxStaleSession.isIdle([quiet("zsh"), quiet("vim")]))
        XCTAssertFalse(TmuxStaleSession.isIdle([quiet("zsh"), quiet("")]))     // 알 수 없는 패널은 실행 중
        XCTAssertFalse(TmuxStaleSession.isIdle([]))                           // 패널을 못 읽었으면 지우지 않는다
        // 셸 이름이어도 서버가 조용하지 않다고 본 패널(스크립트 실행·백그라운드·멈춘 작업)은 실행 중이다.
        XCTAssertFalse(TmuxStaleSession.isIdle([quiet("zsh"), TmuxPane(command: "bash", quiet: false)]))
    }

    func testProbeChecksForegroundAndChildrenOnTheServer() throws {
        let inner = try XCTUnwrap(ShellWords.split(TmuxStaleSession.probe)?.last)
        XCTAssertTrue(TmuxStaleSession.probe.hasPrefix("zsh -lc '"))
        XCTAssertTrue(inner.hasPrefix(TmuxStaleSession.quietFunction + " set -o pipefail; "))
        XCTAssertTrue(inner.contains("tmux list-sessions -F '\(TmuxSessionList.format)' && echo \(TmuxStaleSession.panesMarker) && "))
        XCTAssertTrue(inner.contains("tmux list-panes -a -F '#{pane_pid} #{session_id}\t#{pane_current_command}'"))
        XCTAssertTrue(inner.contains(#"if hq "$p"; then f=idle; else f=busy; fi"#))
        // 패널 셸이 터미널의 포그라운드 프로세스 그룹이고 자식 프로세스가 없어야 조용하다.
        XCTAssertTrue(TmuxStaleSession.quietFunction.contains("ps -o tpgid= -p"))
        XCTAssertTrue(TmuxStaleSession.quietFunction.contains("pgrep -P"))
    }

    private func probe(_ sessions: String, panes: String, status: Int = 0) -> SSHExecResult {
        SSHExecResult(stdout: sessions + TmuxStaleSession.panesMarker + "\n" + panes, stderr: "", exitStatus: status)
    }

    func testPlanKillsIdleLastSessionAndReusesDefaultName() {
        let r = probe("$0\thermes\t2\t1\t0\t1796000000\n$1\twork\t1\t1\t0\t1796000001\n",
                      panes: "$0\tzsh\tidle\n$0\t-zsh\tidle\n$1\tvim\tbusy\n")
        guard case .replace(let old, let fresh) = TmuxStaleSession.plan(r, name: "hermes", ref: nil) else {
            return XCTFail("idle session should be replaced")
        }
        XCTAssertEqual(old.id, "$0")
        XCTAssertEqual(fresh, "hermes")
    }

    func testPlanKeepsBusyLastSessionAndOpensNextName() {
        let r = probe("$0\thermes\t1\t1\t0\t1796000000\n$1\tsession-2\t1\t1\t0\t1796000001\n",
                      panes: "$0\tzsh\tidle\n$0\tsleep\tbusy\n$1\tzsh\tidle\n")
        XCTAssertEqual(TmuxStaleSession.plan(r, name: "hermes", ref: nil),
                       .keep(busy: TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(timeIntervalSince1970: 1),
                                               attached: 0, created: 1_796_000_000), fresh: "session-3"))
    }

    func testPlanKeepsShellPanesTheServerSawWorking() {
        let s = "$0\thermes\t1\t1\t0\t1796000000\n"
        // `bash deploy.sh`(패널 명령은 bash), `sleep 600 &`, Ctrl-Z로 멈춘 vim: 이름은 셸이지만 서버가 busy로 본다.
        for pane in ["$0\tbash\tbusy\n", "$0\tzsh\tbusy\n", "$0\t-zsh\tbusy\n", "$0\tzsh\n"] {
            XCTAssertEqual(TmuxStaleSession.plan(probe(s, panes: pane), name: "hermes", ref: nil).fresh, "session-2", pane)
            guard case .keep = TmuxStaleSession.plan(probe(s, panes: pane), name: "hermes", ref: nil) else {
                return XCTFail("busy shell pane must be kept: \(pane)")
            }
        }
    }

    func testPlanKeepsSessionAttachedElsewhere() {
        // 맥에서 보고 있는 세션(붙은 클라이언트 1)은 비어 있어도 두고 새 세션을 연다.
        let r = probe("$0\thermes\t1\t1\t1\t1796000000\n", panes: "$0\tzsh\tidle\n")
        guard case .keep(let busy, let fresh) = TmuxStaleSession.plan(r, name: "hermes", ref: nil) else {
            return XCTFail("attached session must be kept")
        }
        XCTAssertEqual(busy.id, "$0")
        XCTAssertEqual(fresh, "session-2")
    }

    func testPlanFindsLastSessionByRefAndOtherNames() {
        // 지난번 `hermes`를 맥에서 `main`으로 바꿨다. 정리 대상은 ID로 찾고, 새 세션은 비어 있는 `hermes`.
        let r = probe("$3\tmain\t1\t1\t0\t1796000000\n", panes: "$3\tbash\tidle\n")
        guard case .replace(let old, let fresh) = TmuxStaleSession.plan(r, name: "hermes",
                                                                        ref: TmuxSessionRef(id: "$3", created: 1_796_000_000)) else {
            return XCTFail("idle session should be replaced")
        }
        XCTAssertEqual(old.name, "main")
        XCTAssertEqual(fresh, "hermes")
        // 바쁜 `work`를 두고 새로 열 때 `hermes`가 비어 있으면 `hermes`.
        let busy = probe("$1\twork\t1\t1\t0\t1796000001\n", panes: "$1\tnode\tbusy\n")
        XCTAssertEqual(TmuxStaleSession.plan(busy, name: "work", ref: nil).fresh, "hermes")
    }

    func testPlanLeavesThingsAloneWhenNothingToClean() {
        // 서버 없음·마지막 세션 없음·패널을 못 읽음·이상한 출력·만든 시각 모름이면 오늘처럼 이름으로 붙는다.
        let noServer = SSHExecResult(stdout: "", stderr: "no server running on /tmp/tmux-501/default\n", exitStatus: 1)
        XCTAssertEqual(TmuxStaleSession.plan(noServer, name: "hermes", ref: nil), .reattach)
        let missing = probe("$1\twork\t1\t1\t0\t1796000001\n", panes: "$1\tzsh\tidle\n")
        XCTAssertEqual(TmuxStaleSession.plan(missing, name: "hermes", ref: nil), .reattach)
        let panesFailed = probe("$0\thermes\t1\t1\t0\t1796000000\n", panes: "", status: 1)
        XCTAssertEqual(TmuxStaleSession.plan(panesFailed, name: "hermes", ref: nil), .reattach)
        XCTAssertEqual(TmuxStaleSession.plan(SSHExecResult(stdout: "", stderr: "", exitStatus: 0), name: "hermes", ref: nil),
                       .reattach)
        XCTAssertEqual(TmuxStaleSession.plan(SSHExecResult(stdout: "", stderr: "boom", exitStatus: 1), name: "hermes", ref: nil),
                       .reattach)
        let noCreated = probe("$0\thermes\t1\t1\t0\n", panes: "$0\tzsh\tidle\n")
        XCTAssertEqual(TmuxStaleSession.plan(noCreated, name: "hermes", ref: nil), .reattach)
    }

    func testPlanNotices() {
        let s = TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(), attached: 0)
        XCTAssertNil(TmuxStaleSession.Plan.reattach.notice)
        XCTAssertEqual(TmuxStaleSession.Plan.replace(old: s, fresh: "hermes").notice, "오래된 세션 정리 · 새 세션")
        XCTAssertEqual(TmuxStaleSession.Plan.keep(busy: s, fresh: "session-2").notice, "실행 중인 세션 유지 · 새 세션")
    }

    func testAttachRechecksThenCreatesBeforeKilling() throws {
        let old = TmuxSession(id: "$3", name: "hermes", windows: 1, activity: Date(), attached: 0, created: 1_796_000_000)
        let outer = try XCTUnwrap(ShellWords.split(TmuxCommand.attach(session: "hermes", killing: old, nonce: "n1")))
        XCTAssertEqual(outer.count, 3)
        let inner = outer[2]
        XCTAssertTrue(inner.hasPrefix(TmuxStaleSession.quietFunction + " "))
        // 끝내기 직전에 같은 세션인지(만든 시각), 다른 곳에 붙지 않았는지, 모든 패널이 조용한지 다시 본다.
        XCTAssertTrue(inner.contains(#"[ "$(tmux display -p -t '$3' '#{session_created} #{session_attached}' 2>/dev/null)" = "1796000000 0" ]"#))
        XCTAssertTrue(inner.contains(#"tmux list-panes -s -t '$3' -F '#{pane_pid}'"#))
        // 하나뿐인 세션을 끝내도 서버가 내려가지 않게, 새 세션을 먼저 만들고 끝낸 뒤 이름을 맞춘다.
        let create = try XCTUnwrap(inner.range(of: "tmux new-session -d -s 'hermes-new-n1'"))
        let kill = try XCTUnwrap(inner.range(of: "tmux kill-session -t '$3'"))
        let rename = try XCTUnwrap(inner.range(of: "tmux rename-session -t '=hermes-new-n1' -- 'hermes'"))
        let attach = try XCTUnwrap(inner.range(of: #"tmux new-session -A -s 'hermes' \; set -gF @hermes-app-client 'n1 #{client_tty}'"#))
        XCTAssertTrue(create.lowerBound < kill.lowerBound && kill.lowerBound < rename.lowerBound && rename.lowerBound < attach.lowerBound)
        // 만든 시각을 모르거나 ID 형식이 틀리면 끝내지 않는다(이름으로만 붙음).
        let noCreated = TmuxSession(id: "$3", name: "hermes", windows: 1, activity: Date(), attached: 0)
        XCTAssertEqual(TmuxCommand.attach(session: "x", killing: noCreated, nonce: "n1"), TmuxCommand.attach(session: "x", nonce: "n1"))
        let bad = TmuxSession(id: "$3; id", name: "hermes", windows: 1, activity: Date(), attached: 0, created: 5)
        XCTAssertEqual(TmuxCommand.attach(session: "x", killing: bad, nonce: "n1"), TmuxCommand.attach(session: "x", nonce: "n1"))
    }

    func testSwapRemovesTempOnFailureAndNeedsPanes() throws {
        let old = TmuxSession(id: "$3", name: "hermes", windows: 1, activity: Date(), attached: 0, created: 1_796_000_000)
        let inner = try XCTUnwrap(ShellWords.split(TmuxCommand.attach(session: "hermes", killing: old, nonce: "n1"))?.last)
        // 끝내기·이름 바꾸기가 실패하면 임시 세션을 지운다(목록에 남지 않게).
        XCTAssertTrue(inner.contains("tmux new-session -d -s 'hermes-new-n1' && { tmux kill-session -t '$3' && "
                                     + "tmux rename-session -t '=hermes-new-n1' -- 'hermes' || tmux kill-session -t '=hermes-new-n1'; }"))
        // 패널 목록을 다시 읽지 못하거나 비어 있으면 바쁜 것으로 본다.
        XCTAssertTrue(inner.contains(#"pp=$(tmux list-panes -s -t '$3' -F '#{pane_pid}' 2>/dev/null) && [ -n "$pp" ] && "#))
    }

    func testCleanupNoticeFollowsWhatHappened() {
        let old = TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(), attached: 0, created: 100)
        let replace = TmuxStaleSession.Plan.replace(old: old, fresh: "hermes")
        let gone = [TmuxSession(id: "$2", name: "hermes", windows: 1, activity: Date(), attached: 1, created: 200)]
        XCTAssertEqual(TmuxStaleSession.outcomeNotice(replace, sessions: gone, currentID: "$2"), "오래된 세션 정리 · 새 세션")
        // 끝내지 못하고 지난 세션에 다시 붙음: 알림 없음.
        XCTAssertNil(TmuxStaleSession.outcomeNotice(replace, sessions: [old], currentID: "$0"))
        // 끝내지 못했지만 다른 새 세션이 열림: 유지 문구.
        XCTAssertEqual(TmuxStaleSession.outcomeNotice(replace, sessions: [old] + gone, currentID: "$2"), "실행 중인 세션 유지 · 새 세션")
        // 목록을 못 읽음: 알 수 없으므로 알림 없음. 서버가 다시 떠 ID만 같으면(만든 시각 다름) 사라진 것.
        XCTAssertNil(TmuxStaleSession.outcomeNotice(replace, sessions: nil, currentID: nil))
        let reused = [TmuxSession(id: "$0", name: "hermes", windows: 1, activity: Date(), attached: 1, created: 300)]
        XCTAssertEqual(TmuxStaleSession.outcomeNotice(replace, sessions: reused, currentID: "$0"), "오래된 세션 정리 · 새 세션")
        // 정리가 없던 경우는 계획 그대로.
        XCTAssertNil(TmuxStaleSession.outcomeNotice(.reattach, sessions: [], currentID: nil))
        XCTAssertEqual(TmuxStaleSession.outcomeNotice(.keep(busy: old, fresh: "session-2"), sessions: nil, currentID: nil),
                       "실행 중인 세션 유지 · 새 세션")
    }
}

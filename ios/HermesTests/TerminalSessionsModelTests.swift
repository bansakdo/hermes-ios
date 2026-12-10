import XCTest
@testable import Hermes

/// 명령 문자열마다 정해 둔 결과를 돌려주는 가짜 연결.
@MainActor
private final class FakeSessionHost: TerminalSessionHost {
    var sessionName = "hermes"
    var sessionID: String?
    var sessionCreated: Int?
    var results: [String: SSHExecResult] = [:]
    var listResult = SSHExecResult(stdout: "", stderr: "", exitStatus: 0)
    var listError: Error?
    var switchWorks = true
    var isConnected = true
    /// 이동을 부를 때 실행(그때의 모델 상태를 보려고).
    var onSwitch: (() -> Void)?
    private(set) var switchIDs: [String?] = []
    /// 목록 읽기를 잠시 붙잡아 `불러오는 중`을 확인한다.
    var listGate: CheckedContinuation<Void, Never>?
    var holdList = false
    private(set) var ran: [String] = []
    private(set) var events: [String] = []

    func runTmux(_ command: String) async throws -> SSHExecResult {
        ran.append(command)
        if command == TmuxCommand.list {
            if holdList { await withCheckedContinuation { listGate = $0 } }
            if let listError { throw listError }
            return listResult
        }
        return results[command] ?? SSHExecResult(stdout: "", stderr: "", exitStatus: 0)
    }

    func switchInPlace(to name: String, id: String?) async -> Bool {
        events.append("switch \(name)")
        switchIDs.append(id)
        onSwitch?()
        if switchWorks { sessionName = name; sessionID = id }
        return switchWorks
    }

    func reattach(to name: String) {
        events.append("reattach \(name)")
        sessionName = name
    }

    func noteCurrentSession(_ session: TmuxSession) {
        sessionName = session.name
        sessionID = session.id
    }

    func currentSessionRenamed(to name: String) {
        events.append("renamed \(name)")
        sessionName = name
    }
}

@MainActor
final class TerminalSessionsModelTests: XCTestCase {
    private var host: FakeSessionHost!
    private var model: TerminalSessionsModel!
    private let now = Date(timeIntervalSince1970: 1_796_009_000)

    override func setUp() async throws {
        host = FakeSessionHost()
        model = TerminalSessionsModel(host: host, now: { [now] in now })
    }

    private func list(_ rows: [(String, String, Int, Int, Int)]) -> SSHExecResult {
        let out = rows.map { "\($0.0)\t\($0.1)\t\($0.2)\t\(1_796_009_000 - $0.3)\t\($0.4)" }.joined(separator: "\n")
        return SSHExecResult(stdout: out + "\n", stderr: "", exitStatus: 0)
    }

    private var three: SSHExecResult {
        list([("$0", "hermes", 2, 5, 1), ("$1", "old", 1, 900, 0), ("$2", "recent", 1, 60, 0)])
    }

    // MARK: - 불러오기 상태

    func testLoadingThenLoaded() async {
        host.listResult = three
        host.holdList = true
        let loading = Task { await model.load() }
        for _ in 0..<200 where host.listGate == nil { await Task.yield() }
        XCTAssertEqual(model.phase, .loading)
        host.listGate?.resume()
        await loading.value
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.rows.map(\.name), ["hermes", "recent", "old"])
        XCTAssertEqual(model.detail(model.rows[0]), "창 2개 · 지금 연결")
        XCTAssertEqual(host.sessionID, "$0")
    }

    func testFailureThenRetry() async {
        host.listError = SSHTransportError.closed
        await model.load()
        XCTAssertEqual(model.phase, .failed)
        host.listError = nil
        host.listResult = SSHExecResult(stdout: "", stderr: "zsh:1: command not found: tmux", exitStatus: 127)
        await model.load()
        XCTAssertEqual(model.phase, .failed)
        host.listResult = three
        await model.load()   // 다시 시도
        XCTAssertEqual(model.phase, .loaded)
    }

    func testNoServerShowsOnlyCurrent() async {
        host.listResult = SSHExecResult(stdout: "", stderr: "no server running on /tmp/tmux-501/default", exitStatus: 1)
        await model.load()
        XCTAssertEqual(model.phase, .loaded)
        XCTAssertEqual(model.rows.map(\.name), ["hermes"])
    }

    func testRenamedOnMacIsFollowedByID() async {
        host.listResult = three
        await model.load()
        host.listResult = list([("$0", "main", 2, 5, 1), ("$2", "recent", 1, 60, 0)])
        await model.load()
        XCTAssertEqual(host.sessionName, "main")
        XCTAssertEqual(model.rows.first?.name, "main")
    }

    // MARK: - 이동·만들기

    func testSelectCurrentOnlyDismisses() async {
        host.listResult = three
        await model.load()
        let outcome = await model.select("hermes")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events, [])
    }

    func testSelectSwitchesInPlaceOrReattaches() async {
        host.listResult = three
        await model.load()
        var outcome = await model.select("recent")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events, ["switch recent"])
        host.switchWorks = false
        outcome = await model.select("old")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events, ["switch recent", "switch old", "reattach old"])
    }

    func testCreateUsesSanitizedNameAndMoves() async {
        host.listResult = three
        await model.load()
        XCTAssertEqual(model.defaultNewName, "session-2")
        XCTAssertEqual(model.validateNew("recent").message, "이미 있는 이름")
        XCTAssertEqual(model.validateNew(" .: ").message, "이름 필요")
        let ignored = await model.create("recent")
        XCTAssertEqual(ignored, .stay)
        let outcome = await model.create(" my.app ")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertTrue(host.ran.contains(TmuxCommand.create("myapp")))
        XCTAssertEqual(host.events, ["switch myapp"])
    }

    func testCreateFailureStays() async {
        host.listResult = three
        await model.load()
        host.results[TmuxCommand.create("session-2")] = SSHExecResult(stdout: "", stderr: "duplicate session", exitStatus: 1)
        let outcome = await model.create("session-2")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(model.actionError, "세션 만들기 실패")
        XCTAssertEqual(host.events, [])
    }

    // MARK: - 이름 바꾸기

    func testRenameCurrentUpdatesHostAndReloads() async {
        host.listResult = three
        await model.load()
        XCTAssertNil(model.validateRename("hermes", from: "hermes").message)
        XCTAssertEqual(model.validateRename("old", from: "hermes").message, "이미 있는 이름")
        await model.rename("hermes", to: "main")
        XCTAssertTrue(host.ran.contains(TmuxCommand.rename("hermes", id: "$0", to: "main")))
        XCTAssertEqual(host.events, ["renamed main"])
        XCTAssertEqual(host.ran.last, TmuxCommand.list)
    }

    func testRenameOtherFailureShowsError() async {
        host.listResult = three
        await model.load()
        host.results[TmuxCommand.rename("old", id: "$1", to: "older")] = SSHExecResult(stdout: "", stderr: "x", exitStatus: 1)
        await model.rename("old", to: "older")
        XCTAssertEqual(model.actionError, "이름 바꾸기 실패")
        XCTAssertEqual(host.events, [])
    }

    // MARK: - 끝내기

    func testKillOtherReloads() async {
        host.listResult = three
        await model.load()
        let outcome = await model.kill("old")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(Array(host.ran.suffix(2)), [TmuxCommand.kill("old", id: "$1"), TmuxCommand.list])
        XCTAssertEqual(host.events, [])
    }

    func testKillCurrentMovesToMostRecentFirst() async {
        host.listResult = three
        await model.load()
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(host.events, ["switch recent"])
        XCTAssertEqual(Array(host.ran.suffix(2)), [TmuxCommand.kill("hermes", id: "$0"), TmuxCommand.list])
    }

    func testKillCurrentWhenSwitchFailsKillsThenReattaches() async {
        host.listResult = three
        await model.load()
        host.switchWorks = false
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events, ["switch recent", "reattach recent"])
        XCTAssertEqual(host.ran.last, TmuxCommand.kill("hermes", id: "$0"))
    }

    func testKillOnlySessionMakesHermes() async {
        host.sessionName = "solo"
        host.listResult = list([("$5", "solo", 1, 5, 1)])
        await model.load()
        let outcome = await model.kill("solo")
        XCTAssertEqual(outcome, .stay)
        XCTAssertTrue(host.ran.contains(TmuxCommand.ensure("hermes")))
        XCTAssertEqual(host.events, ["switch hermes"])
    }

    func testKillOnlyHermesReattachesToNewHermes() async {
        host.listResult = list([("$0", "hermes", 1, 5, 1)])
        await model.load()
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events, ["reattach hermes"])
        XCTAssertEqual(host.ran.last, TmuxCommand.kill("hermes", id: "$0"))
    }

    // MARK: - 리뷰 반영

    func testKillCurrentFailureStaysWithoutReattach() async {
        // I2: 제자리 이동이 안 되고 kill도 실패 코드면, 실패 문구를 보이고 머문다(다시 접속하지 않음).
        host.listResult = three
        await model.load()
        host.switchWorks = false
        host.results[TmuxCommand.kill("hermes", id: "$0")] = SSHExecResult(stdout: "", stderr: "can't find session", exitStatus: 1)
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(model.actionError, "세션 끝내기 실패")
        XCTAssertEqual(host.events, ["switch recent"])
    }

    func testKillCurrentWhileDisconnectedStays() async {
        host.listResult = three
        await model.load()
        host.switchWorks = false
        host.isConnected = false
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(model.actionError, "세션 끝내기 실패")
        XCTAssertFalse(host.ran.contains(TmuxCommand.kill("hermes", id: "$0")))
        XCTAssertFalse(host.events.contains { $0.hasPrefix("reattach") })
    }

    func testKillCurrentDroppingConnectionStillReattaches() async {
        // 끝내면서 클라이언트가 떨어져 exec 채널이 종료 코드 없이 닫힌 경우.
        host.listResult = three
        await model.load()
        host.switchWorks = false
        host.results[TmuxCommand.kill("hermes", id: "$0")] = SSHExecResult(stdout: "", stderr: "", exitStatus: nil)
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .dismiss)
        XCTAssertEqual(host.events.last, "reattach recent")
    }

    func testSyntheticCurrentRowCannotBeKilled() async {
        // M6: 서버에 세션이 없어 대신 보인 지금 줄.
        host.listResult = SSHExecResult(stdout: "", stderr: "no server running on x", exitStatus: 1)
        await model.load()
        let row = model.rows[0]
        XCTAssertFalse(model.canKill(row))
        let outcome = await model.kill("hermes")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(host.ran, [TmuxCommand.list])
        XCTAssertEqual(host.events, [])
    }

    func testTargetsUseSessionIDs() async {
        // M2: 맥에서 만든 `a:b.c`는 `=이름`으로는 대상이 깨지므로 ID로 옮긴다. 다시 접속은 할 수 없어 실패 문구.
        host.listResult = list([("$0", "hermes", 1, 5, 1), ("$7", "a:b.c", 1, 60, 0)])
        await model.load()
        host.switchWorks = false
        let outcome = await model.select("a:b.c")
        XCTAssertEqual(outcome, .stay)
        XCTAssertEqual(host.switchIDs, ["$7"])
        XCTAssertEqual(model.actionError, "세션 이동 실패")
        XCTAssertEqual(host.events, ["switch a:b.c"])
        _ = await model.kill("a:b.c")
        XCTAssertTrue(host.ran.contains(TmuxCommand.kill("a:b.c", id: "$7")))
    }

    func testRenameKeepsMacNameWhenUnchanged() async {
        // M9: `a.b`를 그대로 저장하면 `ab`로 바꾸지 않는다.
        host.listResult = list([("$0", "hermes", 1, 5, 1), ("$7", "a.b", 1, 60, 0)])
        await model.load()
        await model.rename("a.b", to: "a.b")
        XCTAssertEqual(host.ran, [TmuxCommand.list])
    }

    func testBusyRowShownWhileSwitching() async {
        // M7: 동작 중에는 그 줄에 진행 표시, 목록은 막힘.
        host.listResult = three
        await model.load()
        var seen: (Bool, String?) = (false, nil)
        host.onSwitch = { [unowned self] in seen = (self.model.busy, self.model.busyName) }
        _ = await model.select("recent")
        XCTAssertEqual(seen.0, true)
        XCTAssertEqual(seen.1, "recent")
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.busyName)
    }

    func testSettingsFooterMentionsSessionsOnlyWhenTmuxOff() {
        XCTAssertFalse(TerminalSettingsView.sessionFooter(useTmux: true).contains("세션 여러 개"))
        XCTAssertTrue(TerminalSettingsView.sessionFooter(useTmux: false).hasSuffix("tmux를 켜면 세션 여러 개 사용."))
    }
}

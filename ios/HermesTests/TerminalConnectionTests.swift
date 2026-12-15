import XCTest
import CryptoKit
import NIOCore
import NIOPosix
@testable import Hermes

/// 네트워크 없이 `TerminalConnection`을 몰기 위한 가짜 전송. 실제 전송처럼 서버 지문 확인이 거절되면 접속이 실패한다.
@MainActor
private final class FakeTransport: SSHTransport {
    var onOutput: ([UInt8]) -> Void = { _ in }
    var onClose: (Error?) -> Void = { _ in }

    let number: Int
    let log: EventLog
    var presented: StoredHostKey
    var connectError: Error?
    /// false면 서버 지문 확인을 건너뛴다(잘못된 전송을 흉내 냄).
    var asksHostKey = true
    private(set) var written: [[UInt8]] = []
    private(set) var startedCommand: String??
    /// 세션을 열 때까지 돌린 exec 명령.
    private(set) var ranBeforeStart: [String] = []

    init(number: Int, log: EventLog, presented: StoredHostKey) {
        self.number = number
        self.log = log
        self.presented = presented
    }

    func connect(host: String, port: Int, user: String, identity: SSHIdentity,
                 hostKeyCheck: @escaping @MainActor @Sendable (StoredHostKey) async -> Bool) async throws {
        log.add("connect#\(number)")
        if let connectError { throw connectError }
        if asksHostKey {
            guard await hostKeyCheck(presented) else { throw SSHTransportError.hostKeyRejected }
        }
    }

    func startSession(cols: Int, rows: Int, command: String?) async throws {
        log.add("start#\(number)")
        startedCommand = .some(command)
        ranBeforeStart = ran
    }

    func write(_ bytes: [UInt8]) { written.append(bytes) }
    func resize(cols: Int, rows: Int) { log.add("resize#\(number) \(cols)x\(rows)") }
    var runResult = SSHExecResult(stdout: "", stderr: "", exitStatus: 0)
    private(set) var ran: [String] = []
    /// true면 `releaseRun()`까지 결과를 붙잡는다(느린 망 흉내).
    var holdRun = false
    private var runWaiter: CheckedContinuation<Void, Never>?
    /// 명령마다 결과를 다르게 줄 때(없으면 `runResult`).
    var respond: ((String) -> SSHExecResult)?
    var runError: Error?
    func run(_ command: String, timeout: Duration) async throws -> SSHExecResult {
        ran.append(command)
        if let runError { throw runError }
        if let respond { return respond(command) }
        if holdRun, command != TmuxCommand.list { await withCheckedContinuation { runWaiter = $0 } }
        return runResult
    }
    func releaseRun() { runWaiter?.resume(); runWaiter = nil }
    /// 접속 뒤 이름 맞추기용 목록 읽기를 뺀 명령.
    var actions: [String] { ran.filter { $0 != TmuxCommand.list } }
    func close() { log.add("close#\(number)") }
}

@MainActor
private final class EventLog {
    private(set) var entries: [String] = []
    func add(_ e: String) { entries.append(e) }
}

@MainActor
final class TerminalConnectionTests: XCTestCase {
    private let keyA = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:aaa")
    private let keyB = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:bbb")

    private var blob: KeychainBlob!
    private var log: EventLog!
    private var transports: [FakeTransport] = []
    private var settings: TerminalSettings!

    override func setUp() async throws {
        blob = KeychainBlob(service: "com.bansakdo.hermes.tests.\(UUID().uuidString)")
        log = EventLog()
        transports = []
        let defaults = try XCTUnwrap(UserDefaults(suiteName: "TerminalConnectionTests.\(UUID().uuidString)"))
        settings = TerminalSettings(defaults: defaults, serverURL: URL(string: "https://mac.example.test/app")!)
        settings.user = "me"
    }

    override func tearDown() async throws {
        try? blob.delete("host-keys")
    }

    private var hostKeys: HostKeyStore { HostKeyStore(blob: blob) }

    private var clock = Date(timeIntervalSince1970: 1_800_000_000)

    private func makeConnection(presenting key: StoredHostKey? = nil,
                                configure: @escaping (FakeTransport) -> Void = { _ in }) -> TerminalConnection {
        let presented = key ?? keyA
        return TerminalConnection(
            settings: settings,
            hostKeys: hostKeys,
            loadIdentity: { SSHKeyStore.identity(software: P256.Signing.PrivateKey()) },
            makeTransport: { [unowned self] in
                let t = FakeTransport(number: self.transports.count + 1, log: self.log, presented: presented)
                configure(t)
                self.transports.append(t)
                return t
            },
            now: { [unowned self] in self.clock })
    }

    /// 메인 액터의 대기 중 작업이 돌 기회를 주며 조건을 기다린다.
    private func waitUntil(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                           _ condition: () -> Bool) async {
        for _ in 0..<500 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 2_000_000)
        }
        XCTFail("timed out waiting for \(what)", file: file, line: line)
    }

    /// 남은 작업을 흘려보낸다(아무 일도 일어나지 않아야 하는 경우 확인용).
    private func settle() async {
        for _ in 0..<20 { try? await Task.sleep(nanoseconds: 1_000_000) }
    }

    private func openTrusted(_ c: TerminalConnection) async throws {
        try hostKeys.trust(keyA, host: settings.effectiveHost, port: settings.port)
        c.open()
        await waitUntil("connected") { c.state == .connected }
    }

    // MARK: - 서버 지문

    func testHostKeyRejectedWhenChanged() async throws {
        try hostKeys.trust(keyA, host: settings.effectiveHost, port: settings.port)
        let c = makeConnection(presenting: keyB)
        c.open()
        await waitUntil("hostKeyChanged") { c.state == .hostKeyChanged(stored: keyA, presented: keyB) }
        await settle()
        XCTAssertEqual(c.state, .hostKeyChanged(stored: keyA, presented: keyB))
        XCTAssertFalse(log.entries.contains("start#1"))
        XCTAssertTrue(log.entries.contains("close#1"))
        XCTAssertEqual(try hostKeys.stored(host: settings.effectiveHost, port: settings.port), keyA)  // 저장값은 그대로
    }

    func testUnknownHostWaitsForTrust() async throws {
        let c = makeConnection()
        c.open()
        await waitUntil("needsTrust") { c.state == .needsTrust(keyA) }
        await settle()
        XCTAssertEqual(c.state, .needsTrust(keyA))
        XCTAssertFalse(log.entries.contains("start#1"))
        XCTAssertNil(try hostKeys.stored(host: settings.effectiveHost, port: settings.port))

        c.trustAndContinue()
        await waitUntil("connected") { c.state == .connected }
        XCTAssertEqual(try hostKeys.stored(host: settings.effectiveHost, port: settings.port), keyA)
        XCTAssertEqual(log.entries, ["connect#1", "start#1"])
        XCTAssertTrue(try XCTUnwrap(transports.first?.startedCommand ?? nil)
            .hasPrefix(#"zsh -lc 'tmux new-session -A -s '\''hermes'\'' \; set -gF @hermes-app-client "#))
        XCTAssertNil(c.notice)  // 처음 접속은 알약이 없다
    }

    func testCancelTrustClosesAndDisconnects() async throws {
        let c = makeConnection()
        c.open()
        await waitUntil("needsTrust") { c.state == .needsTrust(keyA) }
        c.cancelTrust()
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        await settle()
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        XCTAssertEqual(log.entries, ["connect#1", "close#1"])
        XCTAssertNil(try hostKeys.stored(host: settings.effectiveHost, port: settings.port))
        // 취소한 뒤에는 앱으로 돌아와도 저절로 다시 묻지 않는다.
        c.scenePhaseBecameActive()
        await settle()
        XCTAssertEqual(transports.count, 1)
    }

    func testTrustNewFingerprintAfterChangeReconnects() async throws {
        try hostKeys.trust(keyA, host: settings.effectiveHost, port: settings.port)
        let c = makeConnection(presenting: keyB)
        c.open()
        await waitUntil("hostKeyChanged") { c.state == .hostKeyChanged(stored: keyA, presented: keyB) }
        c.trustAndContinue()
        await waitUntil("connected") { c.state == .connected }
        XCTAssertEqual(try hostKeys.stored(host: settings.effectiveHost, port: settings.port), keyB)
        XCTAssertEqual(log.entries, ["connect#1", "close#1", "connect#2", "start#2"])
    }

    func testHostKeyStoreErrorFailsClosed() async throws {
        try blob.set(Data("junk".utf8), for: "host-keys")
        let c = makeConnection()
        c.open()
        await waitUntil("disconnected") { if case .disconnected = c.state { true } else { false } }
        await settle()
        XCTAssertEqual(c.state, .disconnected(reason: "접속 실패 · 서버 지문을 읽을 수 없음"))
        XCTAssertFalse(log.entries.contains("start#1"))
        XCTAssertTrue(log.entries.contains("close#1"))
    }

    func testTrustSaveErrorFailsClosed() async throws {
        let c = makeConnection()
        c.open()
        await waitUntil("needsTrust") { c.state == .needsTrust(keyA) }
        try blob.set(Data("junk".utf8), for: "host-keys")  // 저장이 실패하게 만든다
        c.trustAndContinue()
        await settle()
        XCTAssertEqual(c.state, .disconnected(reason: "접속 실패 · 서버 지문을 읽을 수 없음"))
        XCTAssertFalse(log.entries.contains("start#1"))
        XCTAssertTrue(log.entries.contains("close#1"))
    }

    func testSessionNeverStartsWithoutHostKeyApproval() async throws {
        let c = makeConnection { $0.asksHostKey = false }
        c.open()
        await waitUntil("disconnected") { if case .disconnected = c.state { true } else { false } }
        await settle()
        XCTAssertFalse(log.entries.contains("start#1"))
        XCTAssertTrue(log.entries.contains("close#1"))
    }

    // MARK: - 다시 연결

    func testReconnectReplacesSessionOnce() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.reconnect()
        c.reconnect()
        c.reconnect()
        XCTAssertEqual(c.state, .reconnecting)
        await waitUntil("reconnected") { c.state == .connected }
        await settle()
        XCTAssertEqual(log.entries, ["connect#1", "start#1", "close#1", "connect#2", "start#2"])
        XCTAssertEqual(transports.count, 2)
        XCTAssertEqual(c.notice, "hermes 세션에 다시 연결됨")
    }

    func testReconnectNoticeWithoutTmux() async throws {
        settings.useTmux = false
        let c = makeConnection()
        try await openTrusted(c)
        XCTAssertEqual(transports.first?.startedCommand, .some(nil))  // shell 요청
        c.reconnect()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        XCTAssertEqual(c.notice, "다시 연결됨")
    }

    func testScenePhaseRoundTripReconnectsOnce() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.scenePhaseLeftActive()
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        XCTAssertEqual(log.entries.last, "close#1")
        c.scenePhaseBecameActive()
        c.scenePhaseBecameActive()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        await settle()
        XCTAssertEqual(transports.count, 2)
        XCTAssertEqual(c.notice, "hermes 세션에 다시 연결됨")
    }

    func testCloseStopsAutoReconnect() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.close()
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        XCTAssertEqual(log.entries.last, "close#1")
        c.scenePhaseLeftActive()
        c.scenePhaseBecameActive()
        await settle()
        XCTAssertEqual(transports.count, 1)
        XCTAssertEqual(c.state, .disconnected(reason: nil))
    }

    func testRemoteCloseDisconnects() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        transports[0].onClose(IOError(errnoCode: ECONNRESET, reason: "read"))
        XCTAssertEqual(c.state, .disconnected(reason: "연결 끊김"))
        XCTAssertEqual(c.state, .disconnected(reason: TerminalConnection.droppedReason))
        XCTAssertEqual(log.entries.last, "close#1")
    }

    func testLateCloseFromReplacedTransportIgnored() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.reconnect()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        let before = log.entries
        transports[0].onClose(nil)
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(log.entries, before)
    }

    func testBackgroundDuringFirstConnectShowsNoReconnectPill() async throws {
        let c = makeConnection()
        c.open()
        await waitUntil("needsTrust") { c.state == .needsTrust(keyA) }
        c.scenePhaseLeftActive()
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        c.scenePhaseBecameActive()
        XCTAssertEqual(c.state, .connecting)  // 연결된 적이 없으니 "다시 연결 중"이 아니다
        await waitUntil("needsTrust again") { c.state == .needsTrust(keyA) && transports.count == 2 }
        c.trustAndContinue()
        await waitUntil("connected") { c.state == .connected }
        XCTAssertNil(c.notice)
    }

    func testNoticeClearedWhenNewAttemptStarts() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.reconnect()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        XCTAssertEqual(c.notice, "hermes 세션에 다시 연결됨")
        c.reconnect()
        XCTAssertNil(c.notice)
    }

    func testDeinitClosesTransport() async throws {
        var c: TerminalConnection? = makeConnection()
        c?.open()
        await waitUntil("needsTrust") { c?.state == .needsTrust(keyA) }
        c = nil
        await waitUntil("closed by deinit") { log.entries.contains("close#1") }
        XCTAssertFalse(log.entries.contains("start#1"))
    }

    func testConnectFailureShowsMappedReason() async throws {
        let c = makeConnection { $0.connectError = SSHTransportError.authenticationFailed }
        c.open()
        await waitUntil("disconnected") { if case .disconnected = c.state { true } else { false } }
        XCTAssertEqual(c.state, .disconnected(reason: "접속 실패 · 키 등록 필요"))
        XCTAssertTrue(log.entries.contains("close#1"))
    }

    func testUnreadableKeyFailsWithoutConnecting() async throws {
        let c = TerminalConnection(settings: settings, hostKeys: hostKeys,
                                   loadIdentity: { throw SSHKeyStoreError.storedKeyUnreadable },
                                   makeTransport: { [unowned self] in
                                       let t = FakeTransport(number: 1, log: self.log, presented: self.keyA)
                                       self.transports.append(t)
                                       return t
                                   })
        c.open()
        await waitUntil("disconnected") { if case .disconnected = c.state { true } else { false } }
        XCTAssertEqual(c.state, .disconnected(reason: "접속 실패 · 접속 키를 읽을 수 없음"))
        XCTAssertFalse(log.entries.contains("connect#1"))
    }

    // MARK: - 입력·명령

    func testTypeExecuteAppendsReturn() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.type("ls", execute: true)
        c.type("ls", execute: false)
        c.send([0x1b])
        XCTAssertEqual(transports[0].written, [Array("ls\r".utf8), Array("ls".utf8), [0x1b]])
    }

    func testTypeWithoutExecuteNeverEmitsLineBreaks() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        c.type("ls\nrm -rf x\r\n", execute: false)
        c.type("a\u{03}b\u{1B}c\tD", execute: false)
        c.type("\r\n", execute: false)
        c.type("ls", execute: false, bracketedPaste: true)
        XCTAssertEqual(transports[0].written, [Array("lsrm -rf x".utf8), Array("abc\tD".utf8),
                                               Array("\u{1B}[200~ls\u{1B}[201~".utf8)])
        for chunk in transports[0].written { XCTAssertFalse(chunk.contains(0x0d) || chunk.contains(0x0a)) }
    }

    func testSafeCommand() {
        XCTAssertEqual(TerminalInput.safeCommand("ls -la\n"), "ls -la")
        XCTAssertEqual(TerminalInput.safeCommand("ls\t-la  \r\n\n"), "ls\t-la")
        XCTAssertNil(TerminalInput.safeCommand("echo a\necho b"))
        XCTAssertNil(TerminalInput.safeCommand("echo a\r"+"b"))
        XCTAssertNil(TerminalInput.safeCommand("echo \u{03}"))
        XCTAssertNil(TerminalInput.safeCommand("echo \u{1B}[31m"))
        XCTAssertNil(TerminalInput.safeCommand(" \n"))
    }

    func testOutputForwardedOnlyFromCurrentTransport() async throws {
        let c = makeConnection()
        var received: [[UInt8]] = []
        c.onOutput = { received.append($0) }
        try await openTrusted(c)
        transports[0].onOutput([1])
        c.reconnect()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        transports[0].onOutput([2])  // 이전 전송의 늦은 출력은 버린다
        transports[1].onOutput([3])
        XCTAssertEqual(received, [[1], [3]])
    }

    func testExecCommand() {
        XCTAssertEqual(TerminalCommand.exec(useTmux: true, nonce: "n1"),
                       #"zsh -lc 'tmux new-session -A -s '\''hermes'\'' \; set -gF @hermes-app-client '\''n1 #{client_tty}'\'''"#)
        XCTAssertNil(TerminalCommand.exec(useTmux: false, nonce: "n1"))
    }

    // MARK: - tmux 세션

    /// 접속 명령에 적힌 nonce(`'\''<nonce> #{client_tty}`).
    private func nonce(in command: String??) throws -> String {
        let text = try XCTUnwrap(command ?? nil)
        let marker = try XCTUnwrap(text.range(of: #"@hermes-app-client '\''"#))
        return String(text[marker.upperBound...].prefix { $0 != " " })
    }

    func testConnectsToLastSessionAndSavesIt() async throws {
        settings.lastSession = "build"
        let c = makeConnection()
        XCTAssertEqual(c.sessionName, "build")
        try await openTrusted(c)
        XCTAssertTrue(try XCTUnwrap(transports[0].startedCommand ?? nil).contains(#"-s '\''build'\''"#))
        XCTAssertEqual(settings.lastSession, "build")
    }

    func testSwitchInPlaceRunsSwitchWithThisConnectionsNonce() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        let n = try nonce(in: transports[0].startedCommand)
        XCTAssertFalse(n.isEmpty)
        let moved = await c.switchInPlace(to: "build", id: "$2")
        XCTAssertTrue(moved)
        XCTAssertEqual(transports[0].actions, [TmuxCommand.switchClient(to: "build", id: "$2", nonce: n)])
        XCTAssertEqual(c.sessionID, "$2")
        XCTAssertEqual(c.sessionName, "build")
        XCTAssertEqual(settings.lastSession, "build")
        XCTAssertEqual(c.state, .connected)
        XCTAssertEqual(transports.count, 1)  // 다시 접속하지 않음
    }

    func testSwitchFailureLeavesSessionAndReattachReconnects() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        transports[0].runResult = SSHExecResult(stdout: "", stderr: "", exitStatus: 1)  // nonce가 맞지 않음
        let moved = await c.switchInPlace(to: "build", id: nil)
        XCTAssertFalse(moved)
        XCTAssertEqual(c.sessionName, "hermes")
        XCTAssertEqual(settings.lastSession, "hermes")

        c.reattach(to: "build")
        XCTAssertEqual(c.sessionName, "build")
        await waitUntil("reattached") { c.state == .connected && transports.count == 2 }
        XCTAssertTrue(try XCTUnwrap(transports[1].startedCommand ?? nil).contains(#"-s '\''build'\''"#))
        XCTAssertNotEqual(try nonce(in: transports[1].startedCommand), try nonce(in: transports[0].startedCommand))
        XCTAssertEqual(settings.lastSession, "build")
        XCTAssertEqual(c.notice, "build 세션에 다시 연결됨")
    }

    func testRunTmuxNeedsConnectionAndSwitchIsOffWithoutTmux() async throws {
        let c = makeConnection()
        do {
            _ = try await c.runTmux(TmuxCommand.list)
            XCTFail("연결 전에는 실패해야 함")
        } catch {
            XCTAssertEqual(error as? SSHTransportError, .closed)
        }
        settings.useTmux = false
        try await openTrusted(c)
        let moved = await c.switchInPlace(to: "build", id: nil)
        XCTAssertFalse(moved)
        XCTAssertEqual(transports[0].ran, [])
    }

    // MARK: - 리뷰 반영

    func testReattachDoesNothingAfterUserClosed() async throws {
        // I1: 연결 끊기·화면 닫기 뒤에는 다시 접속하지 않는다.
        let c = makeConnection()
        try await openTrusted(c)
        c.close()
        c.reattach(to: "build")
        await settle()
        XCTAssertEqual(transports.count, 1)
        XCTAssertEqual(c.state, .disconnected(reason: nil))
        XCTAssertEqual(c.sessionName, "hermes")
        c.scenePhaseBecameActive()   // 앱 복귀 자동 재연결도 켜지지 않는다
        await settle()
        XCTAssertEqual(transports.count, 1)
    }

    func testPendingSwitchIsDroppedAfterClose() async throws {
        // I1: 이동이 기다리는 동안 연결을 끊으면, 늦게 온 성공도 버린다.
        let c = makeConnection()
        try await openTrusted(c)
        transports[0].holdRun = true
        let pending = Task { await c.switchInPlace(to: "build", id: nil) }
        await waitUntil("switch sent") { !transports[0].actions.isEmpty }
        c.close()
        transports[0].releaseRun()
        let moved = await pending.value
        XCTAssertFalse(moved)
        XCTAssertEqual(c.sessionName, "hermes")
        XCTAssertEqual(settings.lastSession, "hermes")
        c.reattach(to: "build")   // 시트가 이어서 부르는 다시 접속도 무시
        await settle()
        XCTAssertEqual(transports.count, 1)
    }

    func testTmuxModeFollowsTheConnectionNotTheToggle() async throws {
        // M5: 연결 중에 설정을 바꿔도 칩·이동은 지금 연결을 따른다(설정은 다음 접속부터).
        settings.useTmux = false
        let c = makeConnection()
        try await openTrusted(c)
        settings.useTmux = true
        XCTAssertFalse(c.usesTmux)
        let moved = await c.switchInPlace(to: "build", id: nil)
        XCTAssertFalse(moved)
        c.reconnect()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        XCTAssertTrue(c.usesTmux)
    }

    func testMacOnlyNamesAreNotRemembered() {
        // M2: `:`·`.` 이름은 다시 접속으로 붙을 수 없어 마지막 세션으로 남기지 않는다.
        let c = makeConnection()
        c.noteCurrentSession(TmuxSession(id: "$7", name: "a:b.c", windows: 1, activity: Date(), attached: 1))
        XCTAssertEqual(c.sessionName, "a:b.c")
        XCTAssertEqual(settings.lastSession, "hermes")
    }

    // MARK: - 맥에서 바꾼 이름 따라가기(M4)

    func testReconnectAttachesByRememberedIDAndFollowsRename() async throws {
        // 지난번 `hermes`($3, 1796000000)를 맥에서 `main`으로 바꿨다. 접속은 ID로 붙고, 목록을 읽어 이름을 맞춘다.
        settings.lastSessionRef = TmuxSessionRef(id: "$3", created: 1_796_000_000)
        let c = makeConnection { t in
            t.runResult = SSHExecResult(stdout: "$3\tmain\t1\t1796000100\t1\t1796000000\n$4\thermes\t1\t1796000050\t0\t1796000050\n",
                                        stderr: "", exitStatus: 0)
        }
        try await openTrusted(c)
        let command = try XCTUnwrap(transports[0].startedCommand ?? nil)
        XCTAssertTrue(command.contains(#"tmux attach-session -t '\''$3'\''"#))
        XCTAssertTrue(command.contains(#"else tmux new-session -A -s '\''hermes'\''"#))
        await waitUntil("renamed") { c.sessionName == "main" }
        XCTAssertEqual(settings.lastSession, "main")
        XCTAssertEqual(settings.lastSessionRef, TmuxSessionRef(id: "$3", created: 1_796_000_000))
    }

    func testStaleIDAfterServerRestartFallsBackToName() async throws {
        // 서버가 다시 떠서 `$3`이 다른 세션(만든 시각이 다름)이면 ID를 믿지 않고 이름으로 맞춘다.
        settings.lastSessionRef = TmuxSessionRef(id: "$3", created: 1_796_000_000)
        let c = makeConnection { t in
            t.runResult = SSHExecResult(stdout: "$3\tnotes\t1\t1\t0\t1797000000\n$0\thermes\t1\t1\t1\t1797000001\n",
                                        stderr: "", exitStatus: 0)
        }
        try await openTrusted(c)
        await waitUntil("synced") { c.sessionID == "$0" }
        XCTAssertEqual(c.sessionName, "hermes")
        XCTAssertEqual(settings.lastSessionRef, TmuxSessionRef(id: "$0", created: 1_797_000_001))
    }

    func testRenameAndListSync() {
        let c = makeConnection()
        c.currentSessionRenamed(to: "main")
        XCTAssertEqual(c.sessionName, "main")
        XCTAssertEqual(settings.lastSession, "main")
        c.noteCurrentSession(TmuxSession(id: "$4", name: "mac-renamed", windows: 1, activity: Date(), attached: 1))
        XCTAssertEqual(c.sessionName, "mac-renamed")
        XCTAssertEqual(c.sessionID, "$4")
        XCTAssertEqual(settings.lastSession, "mac-renamed")
    }

    // MARK: - 실패 문구

    func testErrorMapping() {
        let unreachable = "접속 실패 · 서버에 닿지 않음"
        XCTAssertEqual(TerminalErrorText.message(for: IOError(errnoCode: ECONNREFUSED, reason: "connect")), unreachable)
        XCTAssertEqual(TerminalErrorText.message(for: IOError(errnoCode: ETIMEDOUT, reason: "connect")), unreachable)
        XCTAssertEqual(TerminalErrorText.message(for: ChannelError.connectTimeout(.seconds(10))), unreachable)
        XCTAssertEqual(TerminalErrorText.message(for: NSError(domain: NSPOSIXErrorDomain, code: Int(ECONNREFUSED))), unreachable)
        XCTAssertEqual(TerminalErrorText.message(for: SSHTransportError.authenticationFailed), "접속 실패 · 키 등록 필요")

        struct Weird: LocalizedError {
            var errorDescription: String? {
                "first line of a very long and detailed diagnostic message that goes on\nsecond line with secrets"
            }
        }
        // 매핑이 없는 오류는 원문을 버리고 정해 둔 문구만 보인다.
        XCTAssertEqual(TerminalErrorText.message(for: Weird()), "접속 실패 · 알 수 없는 오류")
        XCTAssertEqual(TerminalErrorText.message(for: NSError(domain: "x", code: 1)), "접속 실패 · 알 수 없는 오류")
        XCTAssertEqual(TerminalErrorText.message(for: SSHTransportError.closed), "접속 실패 · 연결 끊김")
    }

    /// NIO가 실제로 만드는 오류(공개 생성자가 없음)를 로컬에서 얻어 확인한다.
    func testErrorMappingForRealNIOErrors() async throws {
        let unreachable = "접속 실패 · 서버에 닿지 않음"
        XCTAssertThrowsError(try SocketAddress.makeAddressResolvingHost("no-such-host.invalid", port: 22)) {
            XCTAssertTrue($0 is SocketAddressError.UnknownHost, "\(type(of: $0))")
            XCTAssertEqual(TerminalErrorText.message(for: $0), unreachable)
        }
        // 닫힌 로컬 포트: Happy Eyeballs가 NIOConnectionError로 감싼다.
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        defer { group.shutdownGracefully { _ in } }
        do {
            _ = try await ClientBootstrap(group: group).connect(host: "127.0.0.1", port: 1).get()
            XCTFail("port 1 should refuse")
        } catch {
            XCTAssertTrue(error is NIOConnectionError, "\(type(of: error))")
            XCTAssertEqual(TerminalErrorText.message(for: error), unreachable)
        }
    }

    // MARK: - 12시간 넘게 쉰 뒤 들어올 때

    private let hours: TimeInterval = 3600

    /// `after`: 접속 뒤 목록 읽기(`TmuxCommand.list`)가 돌려줄 세션 줄.
    private func staleTransport(sessions: String, panes: String, after: String = "") -> (FakeTransport) -> Void {
        { t in
            t.respond = { command in
                command == TmuxStaleSession.probe
                    ? SSHExecResult(stdout: sessions + TmuxStaleSession.panesMarker + "\n" + panes, stderr: "", exitStatus: 0)
                    : SSHExecResult(stdout: command == TmuxCommand.list ? after : "", stderr: "", exitStatus: 0)
            }
        }
    }

    func testStaleIdleSessionIsReplacedBeforeAttaching() async throws {
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)
        settings.lastSessionRef = TmuxSessionRef(id: "$0", created: 1_796_000_000)
        let c = makeConnection(configure: staleTransport(sessions: "$0\thermes\t1\t1\t0\t1796000000\n",
                                                         panes: "$0\t-zsh\tidle\n$0\tzsh\tidle\n"))
        try await openTrusted(c)
        XCTAssertEqual(transports[0].ran.first, TmuxStaleSession.probe)
        // 확인은 세션을 열기 전에 한 번만, 같은 연결에서(화면 깜빡임·다시 접속 없음).
        XCTAssertEqual(transports[0].ranBeforeStart, [TmuxStaleSession.probe])
        XCTAssertEqual(transports.count, 1)
        let command = try XCTUnwrap(transports[0].startedCommand ?? nil)
        XCTAssertTrue(command.contains(#"tmux kill-session -t '\''$0'\''"#))
        XCTAssertTrue(command.contains(#"tmux new-session -A -s '\''hermes'\''"#))
        XCTAssertTrue(command.contains(#"tmux new-session -d -s '\''hermes-new-"#))   // 하나뿐인 세션이어도 서버 유지
        XCTAssertFalse(command.contains("attach-session"))   // 지운 세션의 ID로 붙지 않는다
        // 알림은 접속 뒤 목록에서 지난 세션이 실제로 사라졌는지 보고 정한다.
        await waitUntil("cleanup notice") { c.notice == "오래된 세션 정리 · 새 세션" }
        XCTAssertEqual(settings.lastSession, "hermes")
        XCTAssertEqual(settings.lastConnected, clock)
    }

    func testBlockedKillShowsNoCleanupNotice() async throws {
        // 확인 뒤 접속 직전에 바빠져 끝내지 못하고 같은 이름의 지난 세션($0)에 다시 붙었다: 정리 알림을 보이지 않는다.
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)
        let c = makeConnection(configure: staleTransport(sessions: "$0\thermes\t1\t1\t0\t1796000000\n",
                                                         panes: "$0\tzsh\tidle\n",
                                                         after: "$0\thermes\t1\t1\t1\t1796000000\n"))
        try await openTrusted(c)
        await waitUntil("synced") { c.sessionID == "$0" }
        await settle()
        XCTAssertNil(c.notice)
    }

    func testBlockedKillThatOpenedAnotherSessionShowsKeepNotice() async throws {
        // 지난 세션 `work`($1)를 끝내지 못했고 새 `hermes`($2)가 열렸다: 실제로 일어난 일(유지·새 세션)을 보인다.
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)
        settings.lastSession = "work"
        let c = makeConnection(configure: staleTransport(sessions: "$1\twork\t1\t1\t0\t1796000001\n",
                                                         panes: "$1\tzsh\tidle\n",
                                                         after: "$1\twork\t1\t1\t0\t1796000001\n$2\thermes\t1\t1\t1\t1796000002\n"))
        try await openTrusted(c)
        await waitUntil("keep notice") { c.notice == "실행 중인 세션 유지 · 새 세션" }
        XCTAssertEqual(c.sessionName, "hermes")
    }

    func testStaleBusySessionIsKeptAndNewSessionOpens() async throws {
        settings.lastConnected = clock.addingTimeInterval(-30 * hours)
        let c = makeConnection(configure: staleTransport(sessions: "$0\thermes\t1\t1\t0\t1796000000\n",
                                                         panes: "$0\tzsh\tidle\n$0\tsleep\tbusy\n"))
        try await openTrusted(c)
        let command = try XCTUnwrap(transports[0].startedCommand ?? nil)
        XCTAssertFalse(command.contains("kill-session"))
        XCTAssertTrue(command.contains(#"tmux new-session -A -s '\''session-2'\''"#))
        XCTAssertEqual(c.sessionName, "session-2")
        XCTAssertEqual(settings.lastSession, "session-2")
        XCTAssertEqual(c.notice, "실행 중인 세션 유지 · 새 세션")
    }

    func testRecentOrUnknownLastConnectionAttachesAsBefore() async throws {
        // 기록 없음(업데이트 직후)과 12시간 이내는 확인 없이 지난 세션에 붙는다.
        let c = makeConnection()
        try await openTrusted(c)
        XCTAssertFalse(transports[0].ran.contains(TmuxStaleSession.probe))
        XCTAssertEqual(settings.lastConnected, clock)
        c.close()
        clock = clock.addingTimeInterval(11 * hours)
        c.open()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        XCTAssertFalse(transports[1].ran.contains(TmuxStaleSession.probe))
        XCTAssertNil(c.notice)
    }

    func testLastConnectedRecordedWhenLeavingTheTerminal() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        clock = clock.addingTimeInterval(5 * hours)   // 5시간 동안 열어 둠
        c.scenePhaseLeftActive()
        XCTAssertEqual(settings.lastConnected, clock)
        // 백그라운드에서 12시간 넘게 지난 뒤 돌아오면 같은 확인을 거친다.
        clock = clock.addingTimeInterval(13 * hours)
        c.scenePhaseBecameActive()
        await waitUntil("reconnected") { c.state == .connected && transports.count == 2 }
        XCTAssertEqual(transports[1].ran.first, TmuxStaleSession.probe)
    }

    func testStaleCheckSkippedWithoutTmuxAndFallsBackOnFailure() async throws {
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)
        settings.useTmux = false
        let plain = makeConnection()
        try await openTrusted(plain)
        XCTAssertEqual(transports[0].ran, [])
        XCTAssertEqual(transports[0].startedCommand, .some(nil))
        plain.close()

        settings.useTmux = true
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)
        settings.lastSession = "build"
        let c = makeConnection { t in t.runError = SSHTransportError.closed }
        c.open()
        await waitUntil("connected") { c.state == .connected }
        XCTAssertTrue(try XCTUnwrap(transports[1].startedCommand ?? nil).contains(#"-s '\''build'\''"#))
        XCTAssertNil(c.notice)
        XCTAssertEqual(settings.lastSession, "build")
    }

    func testReattachToChosenSessionNeverRunsStaleCheck() async throws {
        let c = makeConnection()
        try await openTrusted(c)
        settings.lastConnected = clock.addingTimeInterval(-13 * hours)   // 강제로 오래된 기록
        c.reattach(to: "build")
        await waitUntil("reattached") { c.state == .connected && transports.count == 2 }
        XCTAssertFalse(transports[1].ran.contains(TmuxStaleSession.probe))
        XCTAssertEqual(c.sessionName, "build")
    }

}

/// 실제 NIO 루프로 전송의 정리 경로를 확인한다. 실제 서버에는 접속하지 않는다(라우팅되지 않는 주소·닫힌 포트).
@MainActor
final class NIOSSHTransportLifecycleTests: XCTestCase {
    private func identity() -> SSHIdentity { SSHKeyStore.identity(software: P256.Signing.PrivateKey()) }

    /// TCP 접속 도중 `close()`해도 connect가 끝나야 한다(이벤트 루프를 먼저 내리면 영원히 멈춤).
    func testCloseDuringTCPConnectDoesNotHang() async throws {
        let t = NIOSSHTransport(connectTimeout: .seconds(1))
        let done = expectation(description: "connect finished")
        var caught: Error?
        Task { @MainActor in
            do {
                try await t.connect(host: "10.255.255.1", port: 22, user: "x", identity: identity(),
                                    hostKeyCheck: { _ in false })
            } catch {
                caught = error
            }
            done.fulfill()
        }
        try await Task.sleep(nanoseconds: 100_000_000)
        t.close()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertNotNil(caught)
    }

    func testRefusedPortMapsToUnreachable() async throws {
        let t = NIOSSHTransport()
        defer { t.close() }
        do {
            try await t.connect(host: "127.0.0.1", port: 1, user: "x", identity: identity(), hostKeyCheck: { _ in false })
            XCTFail("port 1 should refuse")
        } catch {
            XCTAssertEqual(TerminalErrorText.message(for: error), "접속 실패 · 서버에 닿지 않음")
        }
    }
}

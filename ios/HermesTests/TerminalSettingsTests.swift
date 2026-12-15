import XCTest
@testable import Hermes

final class TerminalSettingsTests: XCTestCase {
    private let line = "ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBNw3k8Yq1f= hermes-iphone"

    func testKeyRequestTextContainsOnlyPublicKey() {
        let text = HermesKeyRequest.text(publicKeyLine: line)
        XCTAssertEqual(text, "이 아이폰의 SSH 공개키를 맥의 `~/.ssh/authorized_keys`에 추가해줘. 이미 같은 줄이 있으면 그대로 두고, `~/.ssh`는 700, 파일은 600 권한을 유지해줘.\n`\(line)`")
        // 공개키 줄 말고 base64 덩어리(20자 이상 연속)가 없다.
        let stripped = text.replacingOccurrences(of: line, with: "")
        XCTAssertNil(stripped.range(of: "[A-Za-z0-9+/=]{20,}", options: .regularExpression))
        XCTAssertFalse(text.contains("PRIVATE"))
    }

    func testKeyRequestGoesToNewConversationWithoutRouting() {
        let request = HermesKeyRequest.request(publicKeyLine: line)
        XCTAssertEqual(request.target, .newConversation)
        XCTAssertEqual(request.text, HermesKeyRequest.text(publicKeyLine: line))
    }

    func testTerminalCommandFromToolArgs() {
        XCTAssertEqual(ToolCallPresentation.terminalCommand(ToolCall(name: "terminal", args: #"{"command":"ls -la"}"#)), "ls -la")
        XCTAssertNil(ToolCallPresentation.terminalCommand(ToolCall(name: "read_file", args: #"{"command":"ls -la"}"#)))
        XCTAssertNil(ToolCallPresentation.terminalCommand(ToolCall(name: "terminal", args: #"{"path":"x"}"#)))
        XCTAssertNil(ToolCallPresentation.terminalCommand(ToolCall(name: "terminal", args: #"{"command":"  "}"#)))
        XCTAssertNil(ToolCallPresentation.terminalCommand(ToolCall(name: "terminal", args: nil)))
        XCTAssertNil(ToolCallPresentation.terminalCommand(ToolCall(name: "terminal", args: "not json")))
    }

    func testQuickCommandAddDeletePersist() throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "http://my-mac.local:8643"))
        let first = TerminalSettings(defaults: defaults, serverURL: url)
        let count = first.commands.count
        first.commands.append(QuickCommand(name: "업타임", command: "uptime"))
        first.commands.remove(atOffsets: [0])
        let second = TerminalSettings(defaults: defaults, serverURL: url)
        XCTAssertEqual(second.commands.count, count)
        XCTAssertEqual(second.commands.last?.command, "uptime")
        XCTAssertFalse(second.commands.contains { $0.command == "hermes gateway restart" })
    }

    func testHostKeyForgetRemovesOnlyThatHost() throws {
        let store = HostKeyStore(blob: KeychainBlob(service: "com.bansakdo.hermes.tests.\(UUID().uuidString)"))
        let key = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:abc")
        try store.trust(key, host: "a.local", port: 22)
        try store.trust(key, host: "b.local", port: 22)
        try store.forget(host: "A.local", port: 22)
        XCTAssertNil(try store.stored(host: "a.local", port: 22))
        XCTAssertEqual(try store.stored(host: "b.local", port: 22), key)
        XCTAssertNoThrow(try store.forget(host: "none", port: 22))
    }

    func testResetAllClearsEverythingEvenIfCorrupted() throws {
        let blob = KeychainBlob(service: "com.bansakdo.hermes.tests.\(UUID().uuidString)")
        let store = HostKeyStore(blob: blob)
        try blob.set(Data("not json".utf8), for: "host-keys")
        XCTAssertThrowsError(try store.stored(host: "a", port: 22))
        try store.resetAll()
        XCTAssertNil(try store.stored(host: "a", port: 22))
        XCTAssertNoThrow(try store.resetAll())
    }

    @MainActor
    func testReadyToConnectValidatesPortAndTrimsHost() {
        let s = TerminalSettings(defaults: UserDefaults(suiteName: "t.\(UUID().uuidString)")!, serverURL: URL(string: "https://h.local/app")!)
        s.user = "me"
        XCTAssertTrue(s.isReadyToConnect)
        s.host = " \n "  // 빈 호스트는 서버 연결 주소의 호스트로 접속한다.
        XCTAssertTrue(s.isReadyToConnect)
        XCTAssertEqual(s.effectiveHost, "h.local")
        s.user = " "
        XCTAssertFalse(s.isReadyToConnect)
        s.user = "me"
        s.host = "h.local"
        s.port = 0
        XCTAssertFalse(s.isReadyToConnect)
        s.port = 65536
        XCTAssertFalse(s.isReadyToConnect)
        s.port = 65535
        XCTAssertTrue(s.isReadyToConnect)
    }

    func testTerminalInputCommandRejectsMultilineAndTrimsTrailingNewline() {
        func call(_ cmd: String) -> ToolCall {
            let args = String(data: try! JSONSerialization.data(withJSONObject: ["command": cmd]), encoding: .utf8)
            return ToolCall(name: "terminal", args: args)
        }
        XCTAssertEqual(ToolCallPresentation.terminalInputCommand(call("ls -la\n")), "ls -la")
        XCTAssertNil(ToolCallPresentation.terminalInputCommand(call("a\nb")))
        XCTAssertNil(ToolCallPresentation.terminalInputCommand(call("a\u{03}")))
        XCTAssertEqual(ToolCallPresentation.terminalCommand(call("a\nb")), "a\nb")
    }

    func testShortFingerprint() {
        XCTAssertEqual(HostKeyDisplay.shortFingerprint("SHA256:q3VxJ0b7mWc2aT1sKp9yRZ8eH4uLfN6dGo5iX9Lk"), "SHA256:q3Vx…9Lk")
        XCTAssertEqual(HostKeyDisplay.shortFingerprint("SHA256:abc"), "SHA256:abc")
    }

    func testLastConnectedPersistsAndStartsEmpty() throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = try XCTUnwrap(URL(string: "http://mac.example.test:8643"))
        let first = TerminalSettings(defaults: defaults, serverURL: url)
        XCTAssertNil(first.lastConnected)
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        first.lastConnected = when
        XCTAssertEqual(TerminalSettings(defaults: defaults, serverURL: url).lastConnected, when)
    }

}

@MainActor
private final class ProbeTransport: SSHTransport {
    var onOutput: ([UInt8]) -> Void = { _ in }
    var onClose: (Error?) -> Void = { _ in }
    enum Mode { case succeed, fail(Error), askHostKey(StoredHostKey), hang }
    var mode: Mode
    private(set) var closed = false
    private(set) var startedCommand: String??
    init(_ mode: Mode) { self.mode = mode }

    func connect(host: String, port: Int, user: String, identity: SSHIdentity,
                 hostKeyCheck: @escaping @MainActor @Sendable (StoredHostKey) async -> Bool) async throws {
        switch mode {
        case .succeed: _ = await hostKeyCheck(StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:ok"))
        case .fail(let e): throw e
        case .askHostKey(let key): if !(await hostKeyCheck(key)) { throw SSHTransportError.hostKeyRejected }
        case .hang: try await Task.sleep(for: .seconds(60))
        }
    }
    func startSession(cols: Int, rows: Int, command: String?) async throws { startedCommand = .some(command) }
    func write(_ bytes: [UInt8]) {}
    func resize(cols: Int, rows: Int) {}
    func close() { closed = true }
}

@MainActor
final class RegistrationCheckTests: XCTestCase {
    private var blob: KeychainBlob!
    private var transport: ProbeTransport!

    override func setUp() async throws {
        blob = KeychainBlob(service: "com.bansakdo.hermes.tests.\(UUID().uuidString)")
    }
    override func tearDown() async throws { try? blob.delete("host-keys") }

    private func settings(user: String = "me") throws -> TerminalSettings {
        let d = try XCTUnwrap(UserDefaults(suiteName: "reg.\(UUID().uuidString)"))
        let s = TerminalSettings(defaults: d, serverURL: URL(string: "http://mac.test")!)
        s.user = user
        return s
    }

    private func check(_ mode: ProbeTransport.Mode, trusted: StoredHostKey? = nil,
                       timeout: Duration = .seconds(5)) throws -> RegistrationCheck {
        let s = try settings()
        let hostKeys = HostKeyStore(blob: blob)
        if let trusted { try hostKeys.trust(trusted, host: s.effectiveHost, port: s.port) }
        let t = ProbeTransport(mode)
        transport = t
        return RegistrationCheck(timeout: timeout, makeConnection: {
            TerminalConnection(settings: s, hostKeys: hostKeys,
                               loadIdentity: { SSHKeyStore.identity(software: .init()) },
                               makeTransport: { t })
        })
    }

    func testSuccessClosesConnection() async throws {
        let key = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:ok")
        let c = try check(.succeed, trusted: key)
        await c.run()
        XCTAssertEqual(c.phase, .success)
        XCTAssertTrue(transport.closed)
    }

    func testFailureShowsMappedTextAndCloses() async throws {
        let c = try check(.fail(SSHTransportError.authenticationFailed))
        await c.run()
        XCTAssertEqual(c.phase, .failed(TerminalErrorText.keyNotRegistered))
        XCTAssertTrue(transport.closed)
    }

    func testNeedsTrustMapsToFingerprintTextAndCloses() async throws {
        let c = try check(.askHostKey(StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:new")))
        await c.run()
        XCTAssertEqual(c.phase, .failed("접속 실패 · 서버 지문 확인 필요 · 터미널에서 먼저 접속"))
        XCTAssertTrue(transport.closed)
    }

    func testHostKeyChangedMapsAndCloses() async throws {
        let c = try check(.askHostKey(StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:new")),
                          trusted: StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:old"))
        await c.run()
        XCTAssertEqual(c.phase, .failed("접속 실패 · 서버 키 변경됨"))
        XCTAssertTrue(transport.closed)
    }

    func testTimeoutClosesConnection() async throws {
        let c = try check(.hang, timeout: .milliseconds(300))
        await c.run()
        XCTAssertEqual(c.phase, .failed(TerminalErrorText.unreachable))
        XCTAssertTrue(transport.closed)
    }

    func testCancelClosesPromptlyAndReturnsToIdle() async throws {
        let c = try check(.hang, timeout: .seconds(20))
        c.start()
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(c.phase, .checking)
        c.cancel()
        for _ in 0..<50 where c.phase == .checking { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(c.phase, .idle)
        XCTAssertTrue(transport.closed)
    }

    func testProbeSettingsDisableTmuxAndCopyTarget() throws {
        let s = try settings()
        s.host = "h.test"; s.port = 2222; s.useTmux = true
        let p = RegistrationCheck.probeSettings(from: s)
        XCTAssertEqual([p.host, p.user, "\(p.port)"], ["h.test", "me", "2222"])
        XCTAssertFalse(p.useTmux)
        XCTAssertTrue(s.useTmux)
    }

    func testPresenterWithoutUserDoesNotOpenAndRequestsSetup() throws {
        let s = try settings(user: "")
        var made = 0, setup = 0
        let presenter = TerminalPresenter(isReady: { s.isReadyToConnect }, makeConnection: {
            made += 1
            return TerminalConnection(settings: s)
        })
        presenter.onSetupRequired = { setup += 1 }
        presenter.open(initialInput: "ls")
        XCTAssertFalse(presenter.isPresented)
        XCTAssertEqual(made, 0)
        XCTAssertEqual(setup, 1)
        s.user = "me"
        presenter.open(initialInput: "ls")
        XCTAssertTrue(presenter.isPresented)
        XCTAssertEqual(made, 1)
        presenter.dismissed()
    }
}

// 구현 목적: swift-nio-ssh로 SSH 접속·PTY 세션을 연다. SwiftTerm 샘플(UIKitSshTerminalView.swift)의 클라이언트 구성을 따르되,
// 인증은 공개키만 쓰고 서버 지문은 `hostKeyCheck`로 호출자에게 묻는다(모두 받아들이는 delegate 금지).
// 디자인 패턴: `SSHTransport` 프로토콜이 경계다. 테스트는 가짜 전송을 끼운다.
import Foundation
import NIOCore
import NIOPosix
import NIOSSH

/// SSH 연결 하나. 메서드와 콜백은 모두 메인 액터에서 불린다. 한 번 `close()`하면 다시 쓰지 않는다(다시 연결은 새 전송).
@MainActor
protocol SSHTransport: AnyObject {
    /// 세션 출력 바이트(stdout·stderr).
    var onOutput: ([UInt8]) -> Void { get set }
    /// 소유자가 `close()`하지 않았는데 연결이 닫혔을 때 한 번 불린다.
    var onClose: (Error?) -> Void { get set }

    /// TCP 접속 → 서버 지문 확인(`hostKeyCheck`가 true를 돌려줄 때만 진행) → 공개키 인증까지 마친다.
    func connect(host: String, port: Int, user: String, identity: SSHIdentity,
                 hostKeyCheck: @escaping @MainActor @Sendable (StoredHostKey) async -> Bool) async throws
    /// PTY 요청 → `LANG` → `command`가 있으면 exec, 없으면 shell(D5).
    func startSession(cols: Int, rows: Int, command: String?) async throws
    func write(_ bytes: [UInt8])
    func resize(cols: Int, rows: Int)
    /// 같은 연결(같은 인증·같은 지문 확인을 거친 연결)에 PTY 없는 exec 채널을 하나 더 열어 `command`를 돌리고 결과를 모은다.
    /// 터미널 세션은 그대로 둔다(세션을 열기 전에도 쓸 수 있다). 접속(`connect`) 전이거나 닫혔으면 `.closed`.
    func run(_ command: String, timeout: Duration) async throws -> SSHExecResult
    func close()
}

extension SSHTransport {
    /// 기본: exec 채널을 지원하지 않는 전송(테스트용 가짜 등)은 닫힌 것으로 본다.
    func run(_ command: String, timeout: Duration) async throws -> SSHExecResult { throw SSHTransportError.closed }
}

enum SSHTransportError: Error, Equatable {
    /// 서버 지문을 받아들이지 않았다.
    case hostKeyRejected
    /// 공개키가 거절됐거나 서버가 공개키 인증을 받지 않는다.
    case authenticationFailed
    /// 연결이 닫혔다.
    case closed
}

enum HostKeyDescription {
    /// `ssh-ed25519 AAAA…` 형태에서 키 종류와 wire bytes 지문을 만든다.
    static func stored(from key: NIOSSHPublicKey) -> StoredHostKey? {
        let parts = String(openSSHPublicKey: key).split(separator: " ")
        guard parts.count >= 2, let wire = Data(base64Encoded: String(parts[1])) else { return nil }
        return StoredHostKey(algorithm: String(parts[0]),
                             fingerprint: HostKeyFingerprint.sha256(wireBytes: [UInt8](wire)))
    }
}

/// 세션 요청 값(D5·D6).
enum SSHSessionDefaults {
    /// D6: 유휴 15초 뒤부터 TCP keepalive.
    static let keepAliveIdleSeconds: Int32 = 15
    static let term = "xterm-256color"
    static let environment = ["LANG": "ko_KR.UTF-8"]
}

@MainActor
final class NIOSSHTransport: SSHTransport {
    var onOutput: ([UInt8]) -> Void = { _ in }
    var onClose: (Error?) -> Void = { _ in }

    private let connectTimeout: TimeAmount
    private var group: MultiThreadedEventLoopGroup?
    /// 진행 중인 DNS·TCP 접속. 끝나기 전에는 루프를 내리지 않는다.
    private var connecting: EventLoopFuture<Channel>?
    private var channel: Channel?
    private var session: Channel?
    /// 공개키 인증까지 끝났다. 그 뒤에만 exec 채널(`run`)을 연다(세션을 열기 전에도).
    private var isAuthenticated = false
    /// `close()` 뒤에는 이벤트 루프에 일을 넣지 않는다(종료 중인 루프에 넣으면 NIO가 경고·충돌).
    private var closed = false

    init(connectTimeout: TimeAmount = .seconds(10)) {
        self.connectTimeout = connectTimeout
    }

    func connect(host: String, port: Int, user: String, identity: SSHIdentity,
                 hostKeyCheck: @escaping @MainActor @Sendable (StoredHostKey) async -> Bool) async throws {
        guard !closed, group == nil else { throw SSHTransportError.closed }
        let group = MultiThreadedEventLoopGroup(numberOfThreads: 1)
        self.group = group

        // 결정은 메인 액터에서 기다리고, 결과는 그 채널의 이벤트 루프에서 promise에 넣는다.
        let ask: @Sendable (HostKeyGate, StoredHostKey) -> Void = { [weak self] gate, presented in
            Task { @MainActor in
                // 닫혔으면 채널이 닫히며 gate가 스스로 실패 처리한다.
                guard let transport = self, !transport.closed else { return }
                // Happy Eyeballs에서 진 채널은 사용자에게 묻지 않는다.
                if let winner = transport.channel, ObjectIdentifier(winner) != gate.channelID {
                    gate.loop.execute { gate.resolve(false) }
                    return
                }
                let ok = await hostKeyCheck(presented)
                guard let transport = self, !transport.closed else { return }
                gate.loop.execute { gate.resolve(ok) }
            }
        }
        let closedRemotely: @Sendable (ObjectIdentifier, Error?) -> Void = { [weak self] channelID, error in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.remoteClosed(channelID, error) } }
        }
        let privateKey = identity.privateKey

        let bootstrap = ClientBootstrap(group: group)
            .connectTimeout(connectTimeout)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_KEEPALIVE),
                           value: SocketOptionValue(SSHSessionDefaults.keepAliveIdleSeconds))
            .channelInitializer { channel in
                // Happy Eyeballs로 여러 번 불릴 수 있어 채널마다 상태를 따로 만든다.
                channel.eventLoop.makeCompletedFuture {
                    let id = ObjectIdentifier(channel)
                    let gate = HostKeyGate(loop: channel.eventLoop, channelID: id, ask: ask)
                    let ssh = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: PublicKeyOnlyAuth(user: user, key: privateKey),
                                            serverAuthDelegate: gate)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil)
                    let watcher = ConnectionWatcher(
                        authenticated: channel.eventLoop.makePromise(of: Void.self), gate: gate,
                        onClosed: { error in closedRemotely(id, error) })
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(watcher)
                    // NIOSSHHandler는 channelInactive를 뒤로 넘기지 않으므로 닫힘은 closeFuture로 본다.
                    channel.closeFuture.whenComplete { _ in watcher.channelClosed() }
                }
            }

        let connecting = bootstrap.connect(host: host, port: port)
        self.connecting = connecting
        let channel = try await connecting.get()
        self.connecting = nil
        guard !closed else { throw SSHTransportError.closed }
        self.channel = channel
        let authenticated = channel.eventLoop.flatSubmit { () -> EventLoopFuture<Void> in
            guard let watcher = try? channel.pipeline.syncOperations.handler(type: ConnectionWatcher.self) else {
                return channel.eventLoop.makeFailedFuture(SSHTransportError.closed)  // 이미 닫힘
            }
            return watcher.authenticated.futureResult
        }
        try await authenticated.get()
        guard !closed else { throw SSHTransportError.closed }
        isAuthenticated = true
    }

    func startSession(cols: Int, rows: Int, command: String?) async throws {
        guard !closed, let channel else { throw SSHTransportError.closed }
        let ready = channel.eventLoop.makePromise(of: Channel.self)
        let output: @Sendable ([UInt8]) -> Void = { [weak self] bytes in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.deliver(bytes) } }
        }
        channel.eventLoop.execute {
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(ready, channelType: .session) { child, type in
                    guard type == .session else { return child.eventLoop.makeFailedFuture(SSHTransportError.closed) }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(
                            SessionHandler(cols: cols, rows: rows, command: command, onOutput: output))
                    }
                }
            } catch {
                ready.fail(error)
            }
        }
        let child = try await ready.futureResult.get()
        guard !closed else { throw SSHTransportError.closed }
        session = child
    }

    func write(_ bytes: [UInt8]) {
        guard !closed, let session, !bytes.isEmpty else { return }
        session.eventLoop.execute {
            var buffer = session.allocator.buffer(capacity: bytes.count)
            buffer.writeBytes(bytes)
            session.writeAndFlush(SSHChannelData(type: .channel, data: .byteBuffer(buffer)), promise: nil)
        }
    }

    func resize(cols: Int, rows: Int) {
        guard !closed, cols > 0, rows > 0, let session else { return }
        session.eventLoop.execute {
            let event = SSHChannelRequestEvent.WindowChangeRequest(
                terminalCharacterWidth: cols, terminalRowHeight: rows, terminalPixelWidth: 0, terminalPixelHeight: 0)
            session.triggerUserOutboundEvent(event, promise: nil)
        }
    }

    func run(_ command: String, timeout: Duration) async throws -> SSHExecResult {
        // 인증이 끝난 연결(`connect`가 돌아온 뒤)에서만 연다. 새 연결을 만들지 않으므로 지문 확인을 건너뛸 길이 없다.
        guard !closed, let channel, isAuthenticated else { throw SSHTransportError.closed }
        let opened = channel.eventLoop.makePromise(of: Channel.self)
        let finished = channel.eventLoop.makePromise(of: SSHExecResult.self)
        let nanos = Int64(timeout.components.seconds) * 1_000_000_000 + timeout.components.attoseconds / 1_000_000_000
        channel.eventLoop.execute {
            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                ssh.createChannel(opened, channelType: .session) { child, type in
                    guard type == .session else { return child.eventLoop.makeFailedFuture(SSHTransportError.closed) }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(
                            ExecHandler(command: command, timeout: .nanoseconds(nanos), result: finished))
                    }
                }
            } catch {
                opened.fail(error)
            }
        }
        // 채널을 열지 못하면 결과 promise도 끝낸다(끝나지 않은 promise 금지).
        opened.futureResult.whenFailure { finished.fail($0) }
        let result = try await finished.futureResult.get()
        guard !closed else { throw SSHTransportError.closed }
        return result
    }

    /// 채널을 닫고, 닫힘이 끝나면 이벤트 루프 스레드를 정리한다. 여러 번 불러도 된다.
    /// DNS·TCP 접속 중이면 그 접속이 끝날 때(최대 connectTimeout)까지 기다렸다가 내린다.
    /// 진행 중인 접속 아래에서 루프를 내리면 resolver 결과가 죽은 루프로 가고 connect가 끝나지 않을 수 있다.
    func close() {
        guard !closed else { return }
        closed = true
        let group = group, channel = channel, connecting = connecting
        self.group = nil
        self.channel = nil
        self.connecting = nil
        session = nil
        isAuthenticated = false
        guard let group else { return }
        if let channel {
            Self.close(channel, thenShutDown: group)
        } else if let connecting {
            connecting.whenComplete { result in
                if case .success(let channel) = result {
                    Self.close(channel, thenShutDown: group)
                } else {
                    group.shutdownGracefully { _ in }
                }
            }
        } else {
            group.shutdownGracefully { _ in }
        }
    }

    private nonisolated static func close(_ channel: Channel, thenShutDown group: MultiThreadedEventLoopGroup) {
        channel.close(promise: nil)
        channel.closeFuture.whenComplete { _ in group.shutdownGracefully { _ in } }
    }

    /// 소유자가 `close()`를 빠뜨려도 루프 스레드가 남지 않게 한다(Task 3은 화면을 닫을 때 반드시 `close()`).
    isolated deinit {
        close()
    }

    private func deliver(_ bytes: [UInt8]) {
        guard !closed else { return }
        onOutput(bytes)
    }

    private func remoteClosed(_ channelID: ObjectIdentifier, _ error: Error?) {
        guard !closed, let channel, ObjectIdentifier(channel) == channelID else { return }
        onClose(error)
    }
}

// MARK: - 이벤트 루프 쪽 핸들러(모두 자기 채널의 이벤트 루프에서만 상태를 만진다)

/// 공개키 하나만 한 번 제안한다. 거절되면 더 시도하지 않고 실패한다(비밀번호 인증 없음).
private final class PublicKeyOnlyAuth: NIOSSHClientUserAuthenticationDelegate {
    private let user: String
    private let key: NIOSSHPrivateKey
    private var offered = false

    init(user: String, key: NIOSSHPrivateKey) {
        self.user = user
        self.key = key
    }

    func nextAuthenticationType(availableMethods: NIOSSHAvailableUserAuthenticationMethods,
                                nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>) {
        guard !offered, availableMethods.contains(.publicKey) else {
            nextChallengePromise.fail(SSHTransportError.authenticationFailed)
            return
        }
        offered = true
        nextChallengePromise.succeed(NIOSSHUserAuthenticationOffer(
            username: user, serviceName: "", offer: .privateKey(.init(privateKey: key))))
    }
}

/// 서버 지문 결정을 `ask`로 넘기고, 결정이 올 때까지 promise를 들고 있는다.
/// 채널이 닫히면 `resolve(false)`로 반드시 끝낸다(NIO는 끝나지 않은 promise를 디버그에서 충돌시킨다).
private final class HostKeyGate: NIOSSHClientServerAuthenticationDelegate, @unchecked Sendable {
    let loop: EventLoop
    let channelID: ObjectIdentifier
    private let ask: @Sendable (HostKeyGate, StoredHostKey) -> Void
    private var pending: EventLoopPromise<Void>?

    init(loop: EventLoop, channelID: ObjectIdentifier, ask: @escaping @Sendable (HostKeyGate, StoredHostKey) -> Void) {
        self.loop = loop
        self.channelID = channelID
        self.ask = ask
    }

    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise: EventLoopPromise<Void>) {
        guard pending == nil, let presented = HostKeyDescription.stored(from: hostKey) else {
            validationCompletePromise.fail(SSHTransportError.hostKeyRejected)
            return
        }
        pending = validationCompletePromise
        ask(self, presented)
    }

    func resolve(_ trusted: Bool) {
        loop.assertInEventLoop()
        guard let promise = pending else { return }
        pending = nil
        if trusted { promise.succeed(()) } else { promise.fail(SSHTransportError.hostKeyRejected) }
    }
}

/// 채널 하나의 인증 완료·오류·닫힘을 지켜본다(NIOSSHHandler 뒤에 둠). 자기 채널의 이벤트 루프에서만 상태를 만진다.
private final class ConnectionWatcher: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = Any

    /// 이 채널의 인증 결과. 닫히면 반드시 끝난다.
    let authenticated: EventLoopPromise<Void>
    private let gate: HostKeyGate
    private let onClosed: @Sendable (Error?) -> Void
    private var wasActive = false
    private var firstError: Error?

    init(authenticated: EventLoopPromise<Void>, gate: HostKeyGate, onClosed: @escaping @Sendable (Error?) -> Void) {
        self.authenticated = authenticated
        self.gate = gate
        self.onClosed = onClosed
    }

    func channelActive(context: ChannelHandlerContext) {
        wasActive = true
        context.fireChannelActive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if event is UserAuthSuccessEvent { authenticated.succeed(()) }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if firstError == nil { firstError = error }
        authenticated.fail(error)
        context.close(promise: nil)
    }

    /// 채널 closeFuture에서 불린다. 기다리는 서버 지문 promise와 인증 promise를 반드시 끝낸다.
    func channelClosed() {
        gate.resolve(false)
        authenticated.fail(firstError ?? SSHTransportError.closed)
        if wasActive { onClosed(firstError) }
    }
}

/// 세션 채널: PTY → LANG → exec/shell 순서로 요청하고 출력을 넘긴다. 세션이 끝나면 연결 전체를 닫는다.
private final class SessionHandler: ChannelInboundHandler {
    typealias InboundIn = SSHChannelData

    private let cols: Int
    private let rows: Int
    private let command: String?
    private let onOutput: @Sendable ([UInt8]) -> Void

    init(cols: Int, rows: Int, command: String?, onOutput: @escaping @Sendable ([UInt8]) -> Void) {
        self.cols = cols
        self.rows = rows
        self.command = command
        self.onOutput = onOutput
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let pipeline = context.pipeline
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            pipeline.fireErrorCaught(error)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: false, term: SSHSessionDefaults.term,
            terminalCharacterWidth: cols, terminalRowHeight: rows,
            terminalPixelWidth: 0, terminalPixelHeight: 0,
            terminalModes: SSHTerminalModes([:])), promise: nil)
        for (name, value) in SSHSessionDefaults.environment {
            context.triggerUserOutboundEvent(
                SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: name, value: value), promise: nil)
        }
        if let command {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false),
                                             promise: nil)
        } else {
            context.triggerUserOutboundEvent(SSHChannelRequestEvent.ShellRequest(wantReply: false), promise: nil)
        }
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        guard case .byteBuffer(var buffer) = unwrapInboundIn(data).data,
              let bytes = buffer.readBytes(length: buffer.readableBytes), !bytes.isEmpty else { return }
        onOutput(bytes)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        context.channel.parent?.close(promise: nil)
        context.fireChannelInactive()
    }
}

/// exec 채널: PTY 없이 `LANG` → exec 요청 후 stdout·stderr·종료 코드를 모은다. 닫히면 결과를 한 번만 넘긴다.
/// 터미널 세션과 달리 끝나도 연결(부모 채널)을 닫지 않는다. `timeout`이 지나면 채널을 닫고 실패한다.
private final class ExecHandler: ChannelInboundHandler, @unchecked Sendable {
    typealias InboundIn = SSHChannelData

    private let command: String
    private let timeout: TimeAmount
    private let result: EventLoopPromise<SSHExecResult>
    private var stdout: [UInt8] = []
    private var stderr: [UInt8] = []
    private var exitStatus: Int?
    private var done = false
    private var timer: Scheduled<Void>?
    /// 출력이 지나치게 크면 더 모으지 않는다(목록은 몇 KB).
    private static let limit = 256 * 1024

    init(command: String, timeout: TimeAmount, result: EventLoopPromise<SSHExecResult>) {
        self.command = command
        self.timeout = timeout
        self.result = result
    }

    func handlerAdded(context: ChannelHandlerContext) {
        let pipeline = context.pipeline
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { error in
            pipeline.fireErrorCaught(error)
        }
        let channel = context.channel
        timer = context.eventLoop.scheduleTask(in: timeout) { [weak self] in
            self?.finish(.failure(ChannelError.connectTimeout(self?.timeout ?? .seconds(0))))
            channel.close(promise: nil)
        }
    }

    func channelActive(context: ChannelHandlerContext) {
        // UTF-8 로캘이 없으면 tmux가 한글 이름을 `_`로 바꿔 보인다(3.8에서 확인).
        for (name, value) in SSHSessionDefaults.environment {
            context.triggerUserOutboundEvent(
                SSHChannelRequestEvent.EnvironmentRequest(wantReply: false, name: name, value: value), promise: nil)
        }
        context.triggerUserOutboundEvent(SSHChannelRequestEvent.ExecRequest(command: command, wantReply: false), promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(var buffer) = message.data,
              let bytes = buffer.readBytes(length: buffer.readableBytes) else { return }
        if message.type == .stdErr {
            if stderr.count < Self.limit { stderr += bytes }
        } else if stdout.count < Self.limit {
            stdout += bytes
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let status = event as? SSHChannelRequestEvent.ExitStatus { exitStatus = status.exitStatus }
        context.fireUserInboundEventTriggered(event)
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        finish(.failure(error))
        context.close(promise: nil)
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish(.success(SSHExecResult(stdout: String(decoding: stdout, as: UTF8.self),
                                      stderr: String(decoding: stderr, as: UTF8.self),
                                      exitStatus: exitStatus)))
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish(.failure(SSHTransportError.closed))
    }

    private func finish(_ outcome: Result<SSHExecResult, Error>) {
        guard !done else { return }
        done = true
        timer?.cancel()
        timer = nil
        result.completeWith(outcome)
    }
}

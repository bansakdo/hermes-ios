// 구현 목적: 터미널 화면 하나의 SSH 연결 상태를 관리한다(접속·서버 지문 확인·다시 연결·백그라운드 정리).
// 서버 지문은 저장값과 같을 때만 자동으로 진행하고, 처음 보는 서버는 사용자 결정을 기다리며, 다르거나 읽을 수 없으면 멈춘다.
import Foundation
import Observation
import NIOCore
import NIOPosix
import NIOSSH

/// D9: 입력만 하고 실행은 사용자가 한다. 줄바꿈·제어 문자가 섞인 텍스트는 입력하는 순간 실행되므로 걸러 낸다.
enum TerminalInput {
    private static func isControl(_ s: Unicode.Scalar) -> Bool {
        (s.value < 0x20 && s.value != 0x09) || s.value == 0x7f || (0x80...0x9f).contains(s.value)
    }

    /// 끝의 공백·줄바꿈을 걷어 낸 명령. 남은 안에 줄바꿈이나 (탭 말고) 제어 문자가 있으면 nil.
    static func safeCommand(_ raw: String) -> String? {
        var scalars = Substring(raw).unicodeScalars
        while let last = scalars.last, last.properties.isWhitespace { scalars.removeLast() }
        guard !scalars.isEmpty, !scalars.contains(where: isControl) else { return nil }
        return String(String.UnicodeScalarView(scalars))
    }

    /// 입력만 할 때 보낼 바이트. 제어 문자(CR·LF 포함)는 모두 뺀다. `bracketed`면 원격이 붙여넣기로 받게 감싼다.
    static func typedBytes(_ text: String, bracketed: Bool) -> [UInt8] {
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !isControl($0) })
        let body = Array(String(scalars).utf8)
        guard !body.isEmpty else { return [] }
        return bracketed ? Array("\u{1B}[200~".utf8) + body + Array("\u{1B}[201~".utf8) : body
    }
}

enum TerminalCommand {
    /// D5: tmux가 켜져 있으면 로그인 셸로 `session`에 붙고(`/opt/homebrew/bin`이 PATH에 들어감), 꺼져 있으면 shell 요청(nil).
    /// 붙은 클라이언트 tty를 `nonce`와 함께 적어 두어, 세션 이동 때 이 연결의 클라이언트만 옮긴다.
    static func exec(useTmux: Bool, session: String = TmuxSessionName.fallback, ref: TmuxSessionRef? = nil,
                     nonce: String) -> String? {
        useTmux ? TmuxCommand.attach(session: session, ref: ref, nonce: nonce) : nil
    }
}

enum TerminalNotice {
    /// 다시 연결 알약: tmux면 `<이름> 세션에 다시 연결됨`, 아니면 `다시 연결됨`.
    static func reconnected(session: String?) -> String {
        session.map { "\($0) 세션에 다시 연결됨" } ?? "다시 연결됨"
    }
}

/// 전송 밖에서 접속을 멈추게 한 이유.
enum TerminalFailure: Error, Equatable {
    /// 접속 키를 읽거나 만들 수 없다(`storedKeyUnreadable`·키체인 오류).
    case keyUnavailable
    /// 서버 지문 저장소를 읽거나 쓸 수 없다. 처음 보는 서버로 취급하지 않는다.
    case hostKeyStoreUnavailable
}

enum TerminalErrorText {
    static let prefix = "접속 실패 · "
    static let unreachable = prefix + "서버에 닿지 않음"
    static let keyNotRegistered = prefix + "키 등록 필요"
    static let unknown = prefix + "알 수 없는 오류"

    /// 원문 오류는 보이지 않는다. 모든 결과는 정해 둔 `접속 실패 · <짧은 이유>`(40자 이하, 한 줄, 명사형)다.
    static func message(for error: Error) -> String {
        switch error {
        case let e as SSHTransportError:
            switch e {
            case .authenticationFailed: return keyNotRegistered
            case .hostKeyRejected: return prefix + "서버 지문 거부됨"
            case .closed: return prefix + "연결 끊김"
            }
        case let e as TerminalFailure:
            switch e {
            case .keyUnavailable: return prefix + "접속 키를 읽을 수 없음"
            case .hostKeyStoreUnavailable: return prefix + "서버 지문을 읽을 수 없음"
            }
        case is NIOConnectionError, is SocketAddressError.UnknownHost:
            return unreachable
        case let e as ChannelError:
            switch e {
            case .connectTimeout: return unreachable
            case .eof, .ioOnClosedChannel, .alreadyClosed, .outputClosed, .inputClosed: return prefix + "연결 끊김"
            default: return prefix + "연결 오류"
            }
        case let e as IOError:
            return message(errno: e.errnoCode) ?? prefix + "연결 오류"
        case let e as NIOSSHError:
            switch e.type {
            case .keyExchangeNegotiationFailure: return prefix + "SSH 방식 협상 실패"
            case .channelSetupRejected: return prefix + "세션 거부됨"
            case .tcpShutdown: return prefix + "연결 끊김"
            default: return prefix + "SSH 프로토콜 오류"
            }
        default:
            let ns = error as NSError
            if ns.domain == NSPOSIXErrorDomain, let text = message(errno: Int32(ns.code)) { return text }
            return unknown
        }
    }

    private static func message(errno code: Int32) -> String? {
        switch code {
        case ECONNREFUSED, ETIMEDOUT, EHOSTUNREACH, ENETUNREACH, EHOSTDOWN, ENETDOWN, EADDRNOTAVAIL:
            return unreachable
        case ECONNRESET, EPIPE, ECONNABORTED:
            return prefix + "연결 끊김"
        default:
            return nil
        }
    }
}

@MainActor
@Observable
final class TerminalConnection {
    enum State: Equatable {
        case idle
        case connecting
        case connected
        case reconnecting
        /// reason이 nil이면 사용자·앱이 멈춘 것(`close`·`cancelTrust`·백그라운드 정리),
        /// `TerminalConnection.droppedReason`이면 연결된 뒤 원격에서 끊긴 것, 그 밖은 `접속 실패 · …` 문구다.
        case disconnected(reason: String?)
        case needsTrust(StoredHostKey)
        case hostKeyChanged(stored: StoredHostKey, presented: StoredHostKey)
    }

    /// 연결된 세션이 원격 쪽에서 끊겼을 때의 `.disconnected` reason.
    nonisolated static let droppedReason = "연결 끊김"

    private(set) var state: State = .idle
    /// 다시 연결 알약 문구. 화면이 보여 준 뒤 지운다.
    var notice: String?
    /// 붙어 있는(또는 붙을) tmux 세션 이름. 처음에는 마지막에 쓴 세션이다.
    private(set) var sessionName: String
    /// 지금(또는 다음) 접속이 tmux로 붙는가. 세션 칩·메뉴는 설정 값이 아니라 이 값을 따른다(설정은 다음 접속부터 적용).
    private(set) var usesTmux: Bool
    /// 지금 세션의 tmux ID(`$3`). 맥에서 이름을 바꿔도 목록에서 찾는 데 쓴다. 모르면 nil.
    @ObservationIgnored private(set) var sessionID: String?
    /// 지금 세션을 만든 시각(ID와 함께 같은 세션인지 확인). 모르면 nil.
    @ObservationIgnored private(set) var sessionCreated: Int?
    /// 이번 연결이 tmux 옵션에 적은 표시. 세션 이동은 이 표시가 맞는 클라이언트만 옮긴다.
    @ObservationIgnored private var clientNonce: String?
    /// 현재 세션의 출력(메인 액터). 이전 전송의 늦은 출력은 넘기지 않는다.
    @ObservationIgnored var onOutput: ([UInt8]) -> Void = { _ in }

    @ObservationIgnored private let settings: TerminalSettings
    @ObservationIgnored private let hostKeys: HostKeyStore
    @ObservationIgnored private let loadIdentity: () throws -> SSHIdentity
    @ObservationIgnored private let makeTransport: @MainActor () -> SSHTransport
    @ObservationIgnored private let now: () -> Date

    @ObservationIgnored private var transport: SSHTransport?
    /// 진행 중인 접속 시도. 있는 동안 `reconnect()`는 합쳐진다.
    @ObservationIgnored private var attempt: Task<Void, Never>?
    /// 시도마다 늘린다. 끝난 시도의 늦은 결과는 번호가 달라 버려진다.
    @ObservationIgnored private var attemptID = 0
    /// 서버 지문을 승인받은 시도 번호. 이 번호가 아니면 세션을 시작하지 않는다.
    @ObservationIgnored private var approvedAttempt: Int?
    @ObservationIgnored private var trustWaiter: CheckedContinuation<Bool, Never>?
    /// 화면이 열려 있다(`close()` 전).
    @ObservationIgnored private var isOpen = false
    /// 앱으로 돌아왔을 때 저절로 다시 연결해도 된다. 지문 취소·변경 뒤에는 사용자가 다시 고를 때까지 끈다.
    @ObservationIgnored private var autoReconnect = false
    /// 이번에 화면을 연 뒤 세션이 한 번이라도 연결됐다. 그래야 다음 접속이 "다시 연결"이다(알약·`.reconnecting`).
    @ObservationIgnored private var everConnected = false
    @ObservationIgnored private var cols = 80
    @ObservationIgnored private var rows = 24

    init(settings: TerminalSettings,
         hostKeys: HostKeyStore = HostKeyStore(),
         loadIdentity: @escaping () throws -> SSHIdentity = { try SSHKeyStore.loadOrCreate() },
         makeTransport: @escaping @MainActor () -> SSHTransport = { NIOSSHTransport() },
         now: @escaping () -> Date = Date.init) {
        self.settings = settings
        self.sessionName = settings.lastSession
        self.sessionID = settings.lastSessionRef?.id
        self.sessionCreated = settings.lastSessionRef?.created
        self.usesTmux = settings.useTmux
        self.hostKeys = hostKeys
        self.loadIdentity = loadIdentity
        self.makeTransport = makeTransport
        self.now = now
    }

    /// 화면이 `close()`를 빠뜨려도 기다리던 지문 확인을 끝내고 전송을 닫는다.
    /// Task 3은 화면을 닫을 때 반드시 `close()`를 부른다(이 deinit은 안전망일 뿐이다).
    isolated deinit {
        teardown()
    }

    // MARK: - 화면에서 부르는 동작

    func open() {
        isOpen = true
        autoReconnect = true
        guard attempt == nil, transport == nil else { return }
        everConnected = false
        start(reconnecting: false)
    }

    /// 수동 `다시 연결`과 앱 복귀가 같이 쓴다. 이전 전송을 닫은 뒤 새로 하나만 연다(진행 중이면 합침).
    func reconnect() {
        guard attempt == nil else { return }
        isOpen = true
        autoReconnect = true
        teardown()
        start(reconnecting: everConnected)
    }

    /// `.needsTrust`: 지문을 저장하고 접속을 이어 간다. `.hostKeyChanged`: 새 지문을 저장하고 다시 접속한다.
    /// 저장에 실패하면 접속하지 않는다.
    func trustAndContinue() {
        switch state {
        case .needsTrust(let key):
            guard let waiter = trustWaiter, let target = currentTarget else { return }
            trustWaiter = nil
            do {
                try hostKeys.trust(key, host: target.host, port: target.port)
            } catch {
                waiter.resume(returning: false)
                stop(.disconnected(reason: TerminalErrorText.message(for: TerminalFailure.hostKeyStoreUnavailable)))
                return
            }
            state = target.reconnecting ? .reconnecting : .connecting
            waiter.resume(returning: true)
        case .hostKeyChanged(_, let presented):
            guard let target = currentTarget else { return }
            do {
                try hostKeys.trust(presented, host: target.host, port: target.port)
            } catch {
                state = .disconnected(reason: TerminalErrorText.message(for: TerminalFailure.hostKeyStoreUnavailable))
                return
            }
            isOpen = true
            autoReconnect = true
            teardown()
            start(reconnecting: false)
        default:
            break
        }
    }

    /// 처음 접속 시트의 `취소`·서버 키 변경 화면의 `닫기`. 연결을 끊고 저절로 다시 묻지 않는다.
    func cancelTrust() {
        switch state {
        case .needsTrust, .hostKeyChanged:
            autoReconnect = false
            stop(.disconnected(reason: nil))
        default:
            break
        }
    }

    /// 연결을 끊고 화면이 닫힌 것으로 본다(앱 복귀 때 다시 연결하지 않음).
    func close() {
        isOpen = false
        autoReconnect = false
        stop(.disconnected(reason: nil))
    }

    func send(_ bytes: [UInt8]) {
        guard state == .connected else { return }
        transport?.write(bytes)
    }

    /// 텍스트를 UTF-8로 보낸다. `execute`면 끝에 `\r`을 붙여 실행한다.
    /// `execute`가 아니면 입력만 한다: 줄바꿈·제어 문자는 빼고, `bracketedPaste`면 붙여넣기로 감싼다.
    func type(_ text: String, execute: Bool, bracketedPaste: Bool = false) {
        if execute {
            send(Array(text.utf8) + [0x0d])
        } else {
            let bytes = TerminalInput.typedBytes(text, bracketed: bracketedPaste)
            if !bytes.isEmpty { send(bytes) }
        }
    }

    func resize(cols: Int, rows: Int) {
        guard cols > 0, rows > 0 else { return }
        self.cols = cols
        self.rows = rows
        if state == .connected { transport?.resize(cols: cols, rows: rows) }
    }

    // MARK: - tmux 세션

    /// 같은 SSH 연결의 별도 exec 채널로 명령을 돌린다(같은 인증·같은 지문 확인). 연결돼 있지 않으면 `.closed`.
    func runTmux(_ command: String) async throws -> SSHExecResult {
        guard state == .connected, let transport else { throw SSHTransportError.closed }
        return try await transport.run(command, timeout: .seconds(10))
    }

    var isConnected: Bool { state == .connected }

    /// 연결을 끊지 않고 이 연결의 tmux 클라이언트만 `name`(아는 경우 ID `id`)으로 옮긴다. 성공하면 마지막 세션으로 저장한다.
    /// 이번 연결의 표시가 없거나(다른 기기·지난 연결) 명령이 실패하면 false(호출자가 `reattach`로 다시 붙음).
    /// 기다리는 동안 사용자가 연결을 끊거나 화면을 닫았으면 결과를 버리고 false.
    func switchInPlace(to name: String, id: String?) async -> Bool {
        guard usesTmux, isOpen, state == .connected, let nonce = clientNonce else { return false }
        guard let result = try? await runTmux(TmuxCommand.switchClient(to: name, id: id, nonce: nonce)), result.succeeded,
              isOpen, state == .connected, clientNonce == nonce else { return false }
        setSession(name, id: id)
        remember(name, ref: nil)
        Task { await syncCurrentSession() }   // 만든 시각까지 알아 두어 다음 접속이 ID로 붙게
        return true
    }

    /// 지금 연결을 끊고 `name`에 다시 붙는다(`tmux new-session -A`). 세션 안의 작업은 tmux가 지킨다.
    /// 사용자가 연결을 끊었거나 화면을 닫았으면(`close()` 뒤) 아무것도 하지 않는다.
    func reattach(to name: String) {
        guard isOpen else { return }
        setSession(name, id: nil)
        autoReconnect = true
        teardown()
        start(reconnecting: everConnected, checkStale: false)
    }

    /// 목록에서 지금 세션을 찾았을 때(이름이 바뀌었으면 맞춘다).
    func noteCurrentSession(_ session: TmuxSession) {
        setSession(session.name, id: session.id, created: session.created > 0 ? session.created : sessionCreated)
        remember(session.name, ref: session.ref ?? currentRef)
    }

    /// 접속·제자리 이동 뒤 목록을 한 번 읽어 지금 세션의 이름·ID·만든 시각을 맞춘다(ID로 붙었으면 바뀐 이름을 받는다).
    /// 읽은 목록을 돌려준다(못 읽었으면 nil).
    @discardableResult
    func syncCurrentSession() async -> [TmuxSession]? {
        guard usesTmux, state == .connected,
              let result = try? await runTmux(TmuxCommand.list),
              case .success(let list) = TmuxSessionList.parse(result)
        else { return nil }
        if let mine = TmuxSessionList.resolveCurrent(name: sessionName, id: sessionID, created: sessionCreated, in: list) {
            noteCurrentSession(mine)
        }
        return list
    }

    private var currentRef: TmuxSessionRef? {
        guard let sessionID, let sessionCreated else { return nil }
        let ref = TmuxSessionRef(id: sessionID, created: sessionCreated)
        return ref.isValid ? ref : nil
    }

    /// 시트에서 지금 세션의 이름을 바꿨을 때.
    func currentSessionRenamed(to name: String) {
        setSession(name, id: sessionID, created: sessionCreated)
        remember(name, ref: currentRef)
    }

    /// 다시 접속으로 붙을 수 없는 이름(맥에서 만든 `:`·`.` 이름)은 마지막 세션으로 남기지 않는다.
    private func remember(_ name: String, ref: TmuxSessionRef?) {
        guard TmuxSessionName.canReattach(name) else { return }
        settings.lastSession = name
        settings.lastSessionRef = ref
    }

    private func setSession(_ name: String, id: String?, created: Int? = nil) {
        if sessionName != name { sessionName = name }
        sessionID = id
        sessionCreated = id == nil ? nil : created
    }

    /// 앱이 백그라운드로 가면 연결을 정리한다(D6, 서버 tmux가 상태를 지킴).
    func scenePhaseLeftActive() {
        guard isOpen, transport != nil else { return }
        stop(.disconnected(reason: nil))
    }

    /// 터미널 화면이 열려 있을 때만 다시 연결한다.
    func scenePhaseBecameActive() {
        guard isOpen, autoReconnect, transport == nil, attempt == nil else { return }
        reconnect()
    }

    // MARK: - 접속 시도

    private struct Target {
        var host: String
        var port: Int
        var reconnecting: Bool
    }

    @ObservationIgnored private var currentTarget: Target?

    /// `checkStale`: 12시간 넘게 연결하지 않았으면 세션을 열기 전에 마지막 세션을 확인·정리한다(`TmuxStaleSession`).
    /// 시트에서 고른 세션으로 다시 붙을 때(`reattach`)는 확인하지 않는다.
    private func start(reconnecting: Bool, checkStale: Bool = true) {
        attemptID += 1
        let id = attemptID
        let target = Target(host: settings.effectiveHost, port: settings.port, reconnecting: reconnecting)
        currentTarget = target
        approvedAttempt = nil
        notice = nil
        state = reconnecting ? .reconnecting : .connecting

        let t = makeTransport()
        transport = t
        t.onOutput = { [weak self, weak t] bytes in
            guard let self, let t, self.transport === t else { return }
            self.onOutput(bytes)
        }
        t.onClose = { [weak self, weak t] error in
            guard let self, let t, self.transport === t else { return }
            // 연결된 뒤 끊기면 `연결 끊김`(keepalive 실패 포함), 접속 도중 끊기면 접속 실패 문구다.
            let reason = self.attempt == nil
                ? Self.droppedReason
                : TerminalErrorText.message(for: error ?? SSHTransportError.closed)
            self.stop(.disconnected(reason: reason))
        }
        let user = settings.user
        let nonce = String(UInt64.random(in: 0...UInt64.max), radix: 36)
        clientNonce = settings.useTmux ? nonce : nil
        usesTmux = settings.useTmux
        let command = TerminalCommand.exec(useTmux: settings.useTmux, session: sessionName, ref: currentRef, nonce: nonce)
        let useTmux = settings.useTmux
        let stale = checkStale && useTmux && TmuxStaleSession.isStale(lastConnected: settings.lastConnected, now: now())
        let loadIdentity = loadIdentity
        // 기다리는 동안(접속·지문 결정·세션 시작) self를 강하게 붙잡지 않는다. 화면이 놓으면 deinit이 정리할 수 있게.
        attempt = Task { [weak self] in
            do {
                let identity: SSHIdentity
                do { identity = try loadIdentity() } catch { throw TerminalFailure.keyUnavailable }
                try await t.connect(host: target.host, port: target.port, user: user, identity: identity,
                                    hostKeyCheck: { [weak self] presented in
                                        // 사용자 결정을 기다리는 동안에도 self는 약하게만 잡는다.
                                        switch self?.decideHostKey(presented, id: id) ?? .deny {
                                        case .allow: return true
                                        case .deny: return false
                                        case .ask:
                                            let trusted = await withCheckedContinuation { continuation in
                                                if let owner = self {
                                                    owner.trustWaiter = continuation
                                                } else {
                                                    continuation.resume(returning: false)
                                                }
                                            }
                                            return self?.approveAfterTrust(trusted, id: id) ?? false
                                        }
                                    })
                // 전송이 지문 확인 없이 돌아와도 세션을 열지 않는다(fail closed).
                guard let size = try self?.sessionSize(afterConnecting: id) else { return }
                var command = command
                var plan = TmuxStaleSession.Plan.reattach
                if stale {
                    // 확인에 실패하면(시간 초과·채널 오류) 아무것도 끝내지 않고 오늘처럼 붙는다.
                    let probe = try? await t.run(TmuxStaleSession.probe, timeout: .seconds(5))
                    guard let self, id == self.attemptID else { return }
                    if let probe {
                        plan = TmuxStaleSession.plan(probe, name: self.sessionName, ref: self.currentRef)
                        command = self.applyStalePlan(plan, nonce: nonce) ?? command
                    }
                }
                try await t.startSession(cols: size.cols, rows: size.rows, command: command)
                self?.finishAttempt(id, reconnecting: target.reconnecting, useTmux: useTmux, stalePlan: plan)
            } catch {
                self?.failAttempt(id, error)
            }
        }
    }

    /// 현재 시도이고 지문이 승인됐을 때만 세션 크기를 준다. 무효가 된 시도면 nil.
    private func sessionSize(afterConnecting id: Int) throws -> (cols: Int, rows: Int)? {
        guard id == attemptID else { return nil }
        guard approvedAttempt == id else { throw SSHTransportError.hostKeyRejected }
        return (cols, rows)
    }

    /// 정리하기로 했으면 지금 세션을 새 이름으로 바꾸고 그 접속 명령을 준다(`.replace`면 지난 세션을 먼저 끝냄).
    private func applyStalePlan(_ plan: TmuxStaleSession.Plan, nonce: String) -> String? {
        guard let fresh = plan.fresh else { return nil }
        setSession(fresh, id: nil)
        if case .replace(let old, _) = plan {
            return TmuxCommand.attach(session: fresh, killing: old, nonce: nonce)
        }
        return TmuxCommand.attach(session: fresh, nonce: nonce)
    }

    private func finishAttempt(_ id: Int, reconnecting: Bool, useTmux: Bool, stalePlan: TmuxStaleSession.Plan) {
        guard id == attemptID else { return }
        attempt = nil
        state = .connected
        everConnected = true
        settings.lastConnected = now()
        if reconnecting { notice = TerminalNotice.reconnected(session: useTmux ? sessionName : nil) }
        if case .keep = stalePlan { notice = stalePlan.notice }
        if useTmux {
            remember(sessionName, ref: currentRef)
            Task {
                let list = await syncCurrentSession()
                // 정리(`.replace`)는 접속 명령 안의 마지막 확인에 막힐 수 있어, 목록으로 실제 결과를 보고 알린다.
                guard case .replace = stalePlan, id == self.attemptID, self.state == .connected,
                      let text = TmuxStaleSession.outcomeNotice(stalePlan, sessions: list, currentID: sessionID) else { return }
                notice = text
            }
        }
    }

    private func failAttempt(_ id: Int, _ error: Error) {
        guard id == attemptID else { return }
        stop(.disconnected(reason: TerminalErrorText.message(for: error)))
    }

    private enum HostKeyStep { case allow, deny, ask }

    /// 전송이 받은 서버 지문을 판단한다. 저장소를 읽지 못하면 접속을 멈춘다(`.unknown`으로 보지 않음).
    private func decideHostKey(_ presented: StoredHostKey, id: Int) -> HostKeyStep {
        guard id == attemptID, let target = currentTarget else { return .deny }
        let stored: StoredHostKey?
        do {
            stored = try hostKeys.stored(host: target.host, port: target.port)
        } catch {
            stop(.disconnected(reason: TerminalErrorText.message(for: TerminalFailure.hostKeyStoreUnavailable)))
            return .deny
        }
        switch HostKeyPolicy.decide(stored: stored, presented: presented) {
        case .trusted:
            approvedAttempt = id
            return .allow
        case .changed:
            autoReconnect = false
            if let stored { stop(.hostKeyChanged(stored: stored, presented: presented)) }
            return .deny
        case .unknown:
            // 이미 묻는 중이면(같은 시도에서 두 번째 확인) 겹쳐 묻지 않고 거절한다.
            guard trustWaiter == nil else { return .deny }
            state = .needsTrust(presented)
            return .ask
        }
    }

    private func approveAfterTrust(_ trusted: Bool, id: Int) -> Bool {
        guard trusted, id == attemptID else { return false }
        approvedAttempt = id
        return true
    }

    /// 진행 중 시도를 무효로 하고 전송을 닫은 뒤 상태를 정한다.
    private func stop(_ newState: State) {
        teardown()
        state = newState
    }

    private func teardown() {
        // 연결돼 있던 것을 닫을 때(화면 닫기·백그라운드·다시 접속) 마지막 연결 시각을 적는다.
        if state == .connected { settings.lastConnected = now() }
        attemptID += 1
        attempt = nil
        approvedAttempt = nil
        clientNonce = nil
        if let waiter = trustWaiter {
            trustWaiter = nil
            waiter.resume(returning: false)
        }
        transport?.close()
        transport = nil
    }
}

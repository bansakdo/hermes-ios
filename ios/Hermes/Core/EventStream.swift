// 구현 목적: 플러그인 서버 WebSocket(/ws)에 붙어 이벤트를 AsyncStream으로 내보내고, 끊기면 다시 붙는다.
// 디자인 패턴: run()이 연결-수신-재연결 루프를 돌고(지수 백오프 1→2→4→…→30초), 연결 상태는 states로 따로 알린다.
// 연결 중에는 주기 ping으로 살아 있는지 확인한다(응답 없으면 끊고 재연결). 소켓은 WebSocketConnection으로 주입 가능.
// 서버가 1013(뒤처짐)·1001(종료)로 닫아도 같은 길로 재연결한다. 놓친 메시지는 .connected를 받은 쪽이 resync로 채운다.
import Foundation

enum ServerEvent: Equatable {
    case messageCreated(ChatMessage)
    case messageUpdated(ChatMessage)
    /// 대기 중이던 메시지가 취소돼 지워졌다.
    case messageDeleted(id: String, chatId: String)
    case typing(chatId: String)
    /// 코어가 이 대화의 입력 중 루프를 끝냈다(턴 끝, 마지막 틱 뒤에 온다).
    case typingStopped(chatId: String)
    case inboxCreated(InboxItem)
    /// 다른 기기(또는 이 기기)가 읽음·안 읽음·삭제했다. unread는 서버의 새 안 읽음 수.
    case inboxRead(ids: [String], readAt: String?, unread: Int)
    case inboxUnread(ids: [String], unread: Int)
    case inboxDeleted(ids: [String], unread: Int)
    case promptCreated(Prompt)
    case promptResolved(Prompt)
    case promptUpdated(Prompt)
    /// 코어가 모델 변경을 거절해 플러그인이 되돌렸다: 이 대화의 실제 설정.
    case conversationUpdated(chatId: String, settings: ChatSettings)
    /// 코어가 턴 뒤에 만든 요약 제목(직접 지은 제목·시크릿 대화에는 오지 않는다).
    case conversationTitle(chatId: String, title: String)
    /// 그룹 요청 상태가 바뀌었다(idle | running | awaiting_plan | executing).
    case groupUpdated(chatId: String, requestState: String)
    /// 단체방 요약이 바뀌었다. 열린 방이면 앱이 카드를 다시 읽는다.
    case roomUpdated(Room)
    case roomDeleted(id: String)
    /// 단체방 연결 상태·만들기 권한이 바뀌었다.
    case roomsStatus(RoomsStatus)
    case unknown
}

enum ConnectionState: Equatable {
    /// unauthorized: 서버가 토큰을 거절했다(401). 연결은 되지만 설정을 고쳐야 한다.
    case connected, connecting, offline, unauthorized
}

/// WebSocket 한 개. 실제로는 URLSessionWebSocketTask, 테스트에서는 가짜.
protocol WebSocketConnection: AnyObject, Sendable {
    func resume()
    func receive() async throws -> URLSessionWebSocketTask.Message
    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void)
    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    /// 핸드셰이크 HTTP 응답 코드(받았다면). 401이면 토큰 문제다.
    var httpStatusCode: Int? { get }
}

extension URLSessionWebSocketTask: WebSocketConnection {
    var httpStatusCode: Int? { (response as? HTTPURLResponse)?.statusCode }
}

final class EventStream: @unchecked Sendable {
    static let maxBackoff: Double = 30
    /// 연결이 안 될 때 핸드셰이크를 오래 기다리지 않는다.
    static let connectTimeout: TimeInterval = 10

    let events: AsyncStream<ServerEvent>
    let states: AsyncStream<ConnectionState>
    private let eventSink: AsyncStream<ServerEvent>.Continuation
    private let stateSink: AsyncStream<ConnectionState>.Continuation
    private let request: @Sendable () async throws -> URLRequest
    private let makeSocket: @Sendable (URLRequest) -> WebSocketConnection
    private let pingInterval: Duration
    private let pingTimeout: Duration
    private let retryDelay: @Sendable (Int) -> Duration

    /// - pingInterval/pingTimeout: 연결 중에도 주기적으로 ping을 보내, 응답이 없으면(망이 바뀌어 FIN이 안 오는 경우)
    ///   끊고 다시 붙는다.
    init(session: URLSession = .shared,
         pingInterval: Duration = .seconds(20),
         pingTimeout: Duration = .seconds(10),
         retryDelay: @escaping @Sendable (Int) -> Duration = { .seconds(EventStream.backoff(attempt: $0)) },
         request: @escaping @Sendable () async throws -> URLRequest,
         makeSocket: (@Sendable (URLRequest) -> WebSocketConnection)? = nil) {
        self.request = request
        self.pingInterval = pingInterval
        self.pingTimeout = pingTimeout
        self.retryDelay = retryDelay
        self.makeSocket = makeSocket ?? { request in
            var request = request
            request.timeoutInterval = EventStream.connectTimeout
            return session.webSocketTask(with: request)
        }
        (events, eventSink) = AsyncStream.makeStream(of: ServerEvent.self, bufferingPolicy: .unbounded)
        (states, stateSink) = AsyncStream.makeStream(of: ConnectionState.self, bufferingPolicy: .unbounded)
    }

    /// 취소될 때까지 연결을 유지한다. 끝나면 두 스트림을 닫는다.
    func run() async {
        var attempt = 0
        stateSink.yield(.connecting)
        while !Task.isCancelled {
            var connected = false
            var rejected = false
            do {
                try await connectAndReceive { connected = true; attempt = 0 }
            } catch is Unauthorized {
                rejected = true
            } catch {}
            if Task.isCancelled { break }
            // 붙어 있다가 끊긴 것(1013/1001 등)은 곧바로 다시 붙어 보므로 오프라인으로 띄우지 않는다.
            stateSink.yield(rejected ? .unauthorized : connected ? .connecting : .offline)
            try? await Task.sleep(for: retryDelay(attempt))
            attempt += 1
        }
        eventSink.finish()
        stateSink.finish()
    }

    /// 1, 2, 4, 8, 16, 30, 30, …초
    static func backoff(attempt: Int) -> Double {
        min(maxBackoff, pow(2, Double(min(attempt, 10))))
    }

    static func decode(_ text: String) -> ServerEvent {
        struct Envelope: Decodable { var type: String }
        struct MessageEnvelope: Decodable { var data: ChatMessage }
        struct TypingEnvelope: Decodable { struct D: Decodable { var chatId: String }; var data: D }
        struct DeletedEnvelope: Decodable { struct D: Decodable { var id: String; var chatId: String }; var data: D }
        struct Wrapped<T: Decodable>: Decodable { var data: T }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let data = Data(text.utf8)
        guard let type = try? decoder.decode(Envelope.self, from: data).type else { return .unknown }
        switch type {
        case "message.created":
            return (try? decoder.decode(MessageEnvelope.self, from: data)).map { .messageCreated($0.data) } ?? .unknown
        case "message.updated":
            return (try? decoder.decode(MessageEnvelope.self, from: data)).map { .messageUpdated($0.data) } ?? .unknown
        case "message.deleted":
            return (try? decoder.decode(DeletedEnvelope.self, from: data)).map { .messageDeleted(id: $0.data.id, chatId: $0.data.chatId) } ?? .unknown
        case "typing":
            return (try? decoder.decode(TypingEnvelope.self, from: data)).map { .typing(chatId: $0.data.chatId) } ?? .unknown
        case "typing.stopped":
            return (try? decoder.decode(TypingEnvelope.self, from: data)).map { .typingStopped(chatId: $0.data.chatId) } ?? .unknown
        case "inbox.created":
            return (try? decoder.decode(Wrapped<InboxItem>.self, from: data)).map { .inboxCreated($0.data) } ?? .unknown
        case "inbox.read", "inbox.unread", "inbox.deleted":
            struct D: Decodable { var ids: [String]; var unread: Int; var readAt: String? }
            guard let d = try? decoder.decode(Wrapped<D>.self, from: data).data else { return .unknown }
            switch type {
            case "inbox.read": return .inboxRead(ids: d.ids, readAt: d.readAt, unread: d.unread)
            case "inbox.unread": return .inboxUnread(ids: d.ids, unread: d.unread)
            default: return .inboxDeleted(ids: d.ids, unread: d.unread)
            }
        case "prompt.created":
            return (try? decoder.decode(Wrapped<Prompt>.self, from: data)).map { .promptCreated($0.data) } ?? .unknown
        case "conversation.updated":
            struct D: Decodable { var chatId: String; var model: ModelRef?; var reasoning: String? }
            return (try? decoder.decode(Wrapped<D>.self, from: data)).map {
                .conversationUpdated(chatId: $0.data.chatId, settings: ChatSettings(model: $0.data.model, reasoning: $0.data.reasoning))
            } ?? .unknown
        case "conversation.title":
            struct D: Decodable { var chatId: String; var title: String }
            return (try? decoder.decode(Wrapped<D>.self, from: data)).map { .conversationTitle(chatId: $0.data.chatId, title: $0.data.title) } ?? .unknown
        case "room.updated":
            return (try? decoder.decode(Wrapped<Room>.self, from: data)).map { .roomUpdated($0.data) } ?? .unknown
        case "room.deleted":
            struct D: Decodable { var roomId: String }
            return (try? decoder.decode(Wrapped<D>.self, from: data)).map { .roomDeleted(id: $0.data.roomId) } ?? .unknown
        case "rooms.status":
            return (try? decoder.decode(Wrapped<RoomsStatus>.self, from: data)).map { .roomsStatus($0.data) } ?? .unknown
        case "group.updated":
            struct D: Decodable { var chatId: String; var requestState: String }
            return (try? decoder.decode(Wrapped<D>.self, from: data)).map { .groupUpdated(chatId: $0.data.chatId, requestState: $0.data.requestState) } ?? .unknown
        case "prompt.resolved":
            return (try? decoder.decode(Wrapped<Prompt>.self, from: data)).map { .promptResolved($0.data) } ?? .unknown
        case "prompt.updated":
            return (try? decoder.decode(Wrapped<Prompt>.self, from: data)).map { .promptUpdated($0.data) } ?? .unknown
        default:
            return .unknown
        }
    }

    // MARK: - 내부

    private struct PingTimeout: Error {}
    private struct Unauthorized: Error {}

    private func connectAndReceive(onConnected: () -> Void) async throws {
        let socket = makeSocket(try await request())
        defer { socket.cancel(with: .goingAway, reason: nil) }
        try await withTaskCancellationHandler {
            socket.resume()
            // 핸드셰이크가 끝났는지는 ping 응답으로 확인한다. 거절(401)이면 토큰 문제로 따로 알린다.
            do {
                try await ping(socket)
            } catch {
                if socket.httpStatusCode == 401 { throw Unauthorized() }
                throw error
            }
            onConnected()
            stateSink.yield(.connected)
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { [eventSink] in
                    while true {
                        switch try await socket.receive() {
                        case .string(let text): eventSink.yield(Self.decode(text))
                        case .data(let data): eventSink.yield(Self.decode(String(decoding: data, as: UTF8.self)))
                        @unknown default: break
                        }
                    }
                }
                group.addTask { [self] in
                    while true {
                        try await Task.sleep(for: pingInterval)
                        try await ping(socket)
                    }
                }
                do {
                    try await group.next()
                } catch {
                    // receive()는 취소에 반응하지 않으므로 소켓을 닫아 깨운 뒤 그룹을 정리한다.
                    socket.cancel(with: .goingAway, reason: nil)
                    group.cancelAll()
                    throw error
                }
            }
        } onCancel: {
            socket.cancel(with: .goingAway, reason: nil)
        }
    }

    /// pingTimeout 안에 pong이 오지 않으면 PingTimeout을 던진다.
    private func ping(_ socket: WebSocketConnection) async throws {
        let timeout = pingTimeout
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            let once = ResumeOnce(c)
            socket.sendPing { error in once.resume(error) }
            Task {
                try? await Task.sleep(for: timeout)
                once.resume(PingTimeout())
            }
        }
    }
}

/// 이어지는 결과(pong 또는 타임아웃) 중 먼저 온 것만 continuation에 전달한다.
private final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Void, Error>?

    init(_ continuation: CheckedContinuation<Void, Error>) { self.continuation = continuation }

    func resume(_ error: Error?) {
        let c: CheckedContinuation<Void, Error>? = lock.withLock {
            defer { continuation = nil }
            return continuation
        }
        if let error { c?.resume(throwing: error) } else { c?.resume() }
    }
}

import XCTest
@testable import Hermes

/// 가짜 소켓: ping 응답을 미리 정한 대로 돌려주고, receive는 끊길(cancel) 때까지 기다린다.
final class FakeSocket: WebSocketConnection, @unchecked Sendable {
    enum Pong { case ok, never, fail }
    private let lock = NSLock()
    private var pongs: [Pong]
    private var pending: CheckedContinuation<URLSessionWebSocketTask.Message, Error>?
    private var cancelledFlag = false
    var cancelled: Bool { lock.withLock { cancelledFlag } }
    let httpStatusCode: Int?

    init(pongs: [Pong], httpStatusCode: Int? = nil) {
        self.pongs = pongs
        self.httpStatusCode = httpStatusCode
    }

    func resume() {}

    func sendPing(pongReceiveHandler: @escaping @Sendable (Error?) -> Void) {
        let pong: Pong = lock.withLock { pongs.isEmpty ? .ok : pongs.removeFirst() }
        if pong == .ok { pongReceiveHandler(nil) }
        if pong == .fail { pongReceiveHandler(URLError(.badServerResponse)) }
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await withCheckedThrowingContinuation { c in
            let alreadyCancelled = lock.withLock {
                if cancelledFlag { return true }
                pending = c
                return false
            }
            if alreadyCancelled { c.resume(throwing: URLError(.cancelled)) }
        }
    }

    func cancel(with closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        let c: CheckedContinuation<URLSessionWebSocketTask.Message, Error>? = lock.withLock {
            cancelledFlag = true
            defer { pending = nil }
            return pending
        }
        c?.resume(throwing: URLError(.cancelled))
    }
}

final class EventStreamTests: XCTestCase {
    func testUnansweredPingDropsConnectionAndReconnects() async throws {
        // 첫 소켓: 연결 확인 ping은 응답, 다음 주기 ping은 응답 없음(Tailscale이 끊긴 상황). 둘째 소켓: 정상.
        let sockets = [FakeSocket(pongs: [.ok, .never]), FakeSocket(pongs: [])]
        let made = Counter()
        let stream = EventStream(
            pingInterval: .milliseconds(50), pingTimeout: .milliseconds(50),
            retryDelay: { _ in .milliseconds(10) },
            request: { URLRequest(url: URL(string: "wss://h/app/ws")!) },
            makeSocket: { _ in sockets[min(made.next(), sockets.count - 1)] })
        let runner = Task { await stream.run() }
        defer { runner.cancel() }

        var seen: [ConnectionState] = []
        for await state in stream.states {
            seen.append(state)
            if seen.filter({ $0 == .connected }).count == 2 { break }
        }
        XCTAssertEqual(seen, [.connecting, .connected, .connecting, .connected])
        XCTAssertTrue(sockets[0].cancelled)
        XCTAssertFalse(sockets[1].cancelled)
    }

    func testRejectedHandshakeReportsUnauthorized() async throws {
        let stream = EventStream(
            retryDelay: { _ in .milliseconds(10) },
            request: { URLRequest(url: URL(string: "wss://h/app/ws")!) },
            makeSocket: { _ in FakeSocket(pongs: [.fail], httpStatusCode: 401) })
        let runner = Task { await stream.run() }
        defer { runner.cancel() }
        var seen: [ConnectionState] = []
        for await state in stream.states {
            seen.append(state)
            if seen.count == 2 { break }
        }
        XCTAssertEqual(seen, [.connecting, .unauthorized])
    }

    func testBackoffDoublesUpToThirtySeconds() {
        XCTAssertEqual((0..<7).map { EventStream.backoff(attempt: $0) }, [1, 2, 4, 8, 16, 30, 30])
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int { lock.withLock { defer { value += 1 }; return value } }
}

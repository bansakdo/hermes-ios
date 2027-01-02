// 구현 목적: 단체방 검사. 응답 해석, 문구와 버튼 조건, 보내기(같은 번호로 다시 보내기)·취소·다시 읽기·옛 서버, 목록 섞기, 알림 이동.
import CryptoKit
import SwiftUI
import XCTest
@testable import Hermes

private func decode<T: Decodable>(_ type: T.Type, _ json: Any) throws -> T {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return try d.decode(type, from: RoomFixtures.data(json))
}

private func card(_ json: RoomFixtures.JSON) throws -> RoomCard { try decode(RoomCard.self, json) }

@MainActor
private final class FakeRoomsAPI: RoomsAPI {
    var envelope: Result<RoomsEnvelope, APIError>
    var details: [String: RoomDetail] = [:]
    var sendResults: [Result<RoomPending, APIError>] = []
    var actionError: APIError?
    var detailError: APIError?
    var created: Result<Room, APIError> = .failure(.unreachable)
    /// 있으면 목록 응답을 만든 뒤 돌려주기 전에 기다린다.
    var listHook: (() async -> Void)?
    private(set) var listCalls = 0
    private(set) var detailCalls: [String] = []
    private(set) var sent: [(clientId: String, text: String, to: String?, cardId: String?)] = []
    private(set) var createIds: [String] = []
    private(set) var actions: [String] = []
    private(set) var viewing: [Bool] = []

    init() throws { envelope = .success(try decode(RoomsEnvelope.self, RoomFixtures.envelope())) }

    func rooms() async throws -> RoomsEnvelope {
        listCalls += 1
        let result = envelope
        if let listHook { await listHook() }
        return try result.get()
    }
    func room(id: String) async throws -> RoomDetail {
        detailCalls.append(id)
        if let detailError { throw detailError }
        guard let detail = details[id] else { throw APIError.notFound }
        return detail
    }
    func createRoom(clientId: String, profiles: [String], lead: String, name: String?) async throws -> Room {
        createIds.append(clientId)
        return try created.get()
    }
    func updateRoom(id: String, name: String?, leadMemberId: String?, addProfiles: [String]?, conclusionBy: RoomConclusionBy?) async throws -> Room {
        if let actionError { throw actionError }
        var room = details[id]!.room
        if let name { room.name = name }
        if let leadMemberId { room.leadMemberId = leadMemberId }
        if let conclusionBy { room.conclusionBy = conclusionBy }
        return room
    }
    func deleteRoom(id: String) async throws { try act("delete:\(id)") }
    func sendRoomMessage(roomId: String, clientId: String, text: String, to: String?, cardId: String?) async throws -> RoomPending {
        sent.append((clientId, text, to, cardId))
        return try (sendResults.isEmpty ? .success(Self.pending(clientId, text)) : sendResults.removeFirst()).get()
    }
    func cancelRoomMessage(roomId: String, clientId: String) async throws { try act("cancel:\(clientId)") }
    func concludeRoomCard(roomId: String, cardId: String) async throws { try act("conclude:\(cardId)") }
    func continueRoomCard(roomId: String, cardId: String) async throws { try act("continue:\(cardId)") }
    func stopRoom(id: String) async throws { try act("stop:\(id)") }
    func resolveRoomTask(roomId: String, task: RoomCard.UncertainTask, retry: Bool) async throws {
        try act("\(retry ? "retry" : "discard"):\(task.taskId)")
    }
    func approveRoomCommand(roomId: String, approval: RoomCard.Approval, choice: String) async throws {
        try act("approve:\(approval.requestId):\(choice)")
    }
    func setRoomViewing(roomId: String, viewing: Bool) async throws { self.viewing.append(viewing) }

    private func act(_ name: String) throws {
        actions.append(name)
        if let actionError { throw actionError }
    }
    static func pending(_ clientId: String, _ text: String, _ state: RoomPending.State = .waitingTurn) -> RoomPending {
        RoomPending(clientId: clientId, text: text, to: nil, state: state, cancellable: state != .sending)
    }
}

// MARK: - 해석

final class RoomDecodingTests: XCTestCase {
    func testEveryCardStateDecodes() throws {
        let cards = try RoomFixtures.allStates.map(card)
        XCTAssertEqual(Set(cards.map(\.state)), Set(RoomCardState.allCases).subtracting([.idle]), "계약의 상태가 모두 있다")
        for card in cards { XCTAssertEqual(card.members.count, 3) }
    }

    func testCardDetails() throws {
        let conclusion = try card(RoomFixtures.conclusion)
        XCTAssertEqual(conclusion.conclusion?.memberId, "m_a")
        XCTAssertEqual(conclusion.opinions.count, 5)
        XCTAssertEqual(conclusion.opinionCount, 4, "통과는 세지 않는다")
        XCTAssertNil(conclusion.opinions[3].text)
        XCTAssertTrue(conclusion.opinions[3].passed)
        let approval = try card(RoomFixtures.approval)
        XCTAssertEqual(approval.approval, .init(memberId: "m_b", taskId: "task-1", executionGeneration: 2, requestId: "req-1",
                                                command: "git log --oneline -20", description: "최근 배포 기록 읽기"))
        XCTAssertTrue(approval.actions.stop)
        XCTAssertEqual(try card(RoomFixtures.uncertain).uncertain.map(\.taskId), ["task-9"])
        XCTAssertEqual(try card(RoomFixtures.asking).ask?.memberId, "m_b")
        XCTAssertEqual(try card(RoomFixtures.queued).pending.first?.state, .waitingTurn)
        XCTAssertEqual(try card(RoomFixtures.concluding).members.last?.failure, "usage_limit")
        XCTAssertEqual(try card(RoomFixtures.noConclusion).reason, "max_rounds")
        XCTAssertEqual(try card(RoomFixtures.answer).answer?.seq, 1)
    }

    func testNewFieldsMayBeMissingOrUnknown() throws {
        var room = RoomFixtures.room("r", "방")
        XCTAssertEqual(try decode(Room.self, room).conclusionBy, .relay)
        room["conclusion_by"] = "members"
        XCTAssertEqual(try decode(Room.self, room).conclusionBy, .members)
        room["conclusion_by"] = "someone"
        XCTAssertEqual(try decode(Room.self, room).conclusionBy, .relay)
        room["conclusion_by"] = nil
        XCTAssertNil(try decode(Room.self, room).conclusionBy)
        var json = RoomFixtures.collecting
        json["provisional"] = nil
        XCTAssertNil(try card(json).provisional)
        XCTAssertEqual(try card(RoomFixtures.provisional).provisional?.memberId, "m_a")
    }

    func testTaskKindsAndActions() throws {
        func task(_ change: (inout RoomFixtures.JSON) -> Void) throws -> RoomCard.UncertainTask {
            var json = RoomFixtures.task("m_b", "deferred", ["retry", "discard"])
            change(&json)
            var whole = RoomFixtures.uncertain
            whole["uncertain"] = [json]
            return try XCTUnwrap(try card(whole).uncertain.first)
        }
        XCTAssertEqual(try task { _ in }.kind, .deferred)
        XCTAssertEqual(try task { _ in }.actions, [.retry, .discard])
        let odd = try task { $0["kind"] = "frozen"; $0["actions"] = ["explode", "discard"] }
        XCTAssertEqual(odd.kind, .unknown)
        XCTAssertEqual(odd.actions, [.discard])
        let old = try task { $0["kind"] = nil; $0["actions"] = nil }
        XCTAssertEqual(old.kind, .unknown)
        XCTAssertEqual(old.actions, [], "서버가 내준 동작만 보인다")
    }

    func testUnknownStatesFallBackInsteadOfFailing() throws {
        let odd = try card(RoomFixtures.card("t", "brand_new", question: "q", members: [RoomFixtures.member("m_a", "napping")],
                                             extra: ["pending": [RoomFixtures.pending("c", "x", "teleporting", cancellable: false)]]))
        XCTAssertEqual(odd.state, .idle)
        XCTAssertEqual(odd.members[0].state, .waiting)
        XCTAssertEqual(odd.pending[0].state, .sending)
    }

    func testEnvelopeAndDetail() throws {
        let env = try decode(RoomsEnvelope.self, RoomFixtures.envelope())
        XCTAssertTrue(env.canCreate)
        XCTAssertEqual(env.maxMembers, 6)
        XCTAssertEqual(env.rooms.first?.status?.state, .collecting)
        XCTAssertNil(env.rooms[0].members[2].profile)
        for entry in RoomFixtures.entries {
            let detail = try decode(RoomDetail.self, RoomFixtures.detail(entry))
            XCTAssertNil(detail.room.status)
            XCTAssertEqual(detail.stale, entry.stale)
        }
    }

    /// 요소 하나가 깨져도 방과 목록은 읽힌다. 깨진 것만 빠진다.
    func testBrokenElementsAreSkipped() throws {
        var env = RoomFixtures.envelope()
        var rooms = RoomFixtures.entries.prefix(3).map(\.room)
        rooms[1]["name"] = RoomFixtures.null
        var members = RoomFixtures.members
        members[2]["handle"] = RoomFixtures.null
        rooms[2]["members"] = members
        env["rooms"] = Array(rooms)
        let list = try decode(RoomsEnvelope.self, env).rooms
        XCTAssertEqual(list.map(\.roomId), ["r_collecting", "r_conclusion"])
        XCTAssertEqual(list[1].members.map(\.memberId), ["m_a", "m_b"])

        var broken = RoomFixtures.answer
        broken["question"] = RoomFixtures.null
        var card = RoomFixtures.queued
        card["members"] = [RoomFixtures.member("m_a", "done"), ["member_id": RoomFixtures.null, "state": "done"]]
        card["opinions"] = [RoomFixtures.opinions[0], ["seq": RoomFixtures.null]] as [RoomFixtures.JSON]
        card["uncertain"] = [RoomFixtures.task("m_b", "deferred", ["retry"]), ["task_id": RoomFixtures.null]] as [RoomFixtures.JSON]
        card["replies"] = [["text": RoomFixtures.null], ["text": "답", "at": RoomFixtures.iso(1)]] as [RoomFixtures.JSON]
        card["pending"] = [["client_id": RoomFixtures.null], RoomFixtures.pending("w", "글", "waiting_turn", cancellable: true)] as [RoomFixtures.JSON]
        let detail = try decode(RoomDetail.self, RoomFixtures.detail(.init(room: RoomFixtures.room("r", "방"), cards: [broken, card])))
        XCTAssertEqual(detail.cards.map(\.cardId), ["t_queued"])
        let read = try XCTUnwrap(detail.cards.first)
        XCTAssertEqual([read.members.count, read.opinions.count, read.uncertain.count, read.replies.count, read.pending.count], [1, 1, 1, 1, 1])
    }

    /// 카드 안의 값 하나가 깨져도 카드는 남는다.
    func testBrokenValueKeepsCard() throws {
        for key in ["approval", "ask", "conclusion", "answer", "provisional"] {
            var json = RoomFixtures.askingAfterConclusion
            json[key] = ["member_id": RoomFixtures.null]
            let detail = try decode(RoomDetail.self, RoomFixtures.detail(.init(room: RoomFixtures.room("r", "방"), cards: [json])))
            let read = try XCTUnwrap(detail.cards.first, key)
            XCTAssertEqual(read.ask == nil, key == "ask")
            XCTAssertEqual(read.conclusion == nil, key == "conclusion")
            XCTAssertNil(read.approval)
        }
    }

    func testEvents() throws {
        func event(_ type: String, _ data: RoomFixtures.JSON) -> ServerEvent {
            EventStream.decode(String(decoding: RoomFixtures.data(["type": type, "data": data]), as: UTF8.self))
        }
        guard case .roomUpdated(let room) = event("room.updated", RoomFixtures.entries[1].room) else { return XCTFail() }
        XCTAssertEqual(room.status?.memberId, "m_b")
        XCTAssertEqual(event("room.deleted", ["room_id": "r"]), .roomDeleted(id: "r"))
        XCTAssertEqual(event("rooms.status", ["available": false, "reason": "offline", "synced_at": RoomFixtures.null, "can_create": false]),
                       .roomsStatus(RoomsStatus(available: false, reason: "offline", syncedAt: nil, canCreate: false)))
        XCTAssertEqual(event("room.updated", ["room_id": "r"]), .unknown)
    }
}

// MARK: - HTTP

final class RoomsAPITests: XCTestCase {
    private var client: APIClient!

    override func setUp() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: FixedServerCredentials(serverURL: URL(string: "https://h/app")!, token: "t"),
                           session: URLSession(configuration: cfg))
        StubURLProtocol.lastBody = nil
        StubURLProtocol.responseHeaders = nil
    }

    private func stub(_ status: Int, _ json: Any) {
        let data = RoomFixtures.data(json)
        StubURLProtocol.handler = { _ in (status, data) }
    }
    private var request: String { "\(StubURLProtocol.lastRequest?.httpMethod ?? "") \(StubURLProtocol.lastRequest?.url?.path ?? "")" }
    private func body() -> NSDictionary {
        ((try? JSONSerialization.jsonObject(with: StubURLProtocol.lastBody ?? Data())) as? NSDictionary) ?? [:]
    }

    func testPathsAndBodies() async throws {
        stub(200, RoomFixtures.envelope())
        _ = try await client.rooms()
        XCTAssertEqual(request, "GET /app/rooms")

        stub(202, RoomFixtures.pending("c1", "안녕", "waiting_turn", cancellable: true))
        _ = try await client.sendRoomMessage(roomId: "r", clientId: "c1", text: "안녕", to: nil, cardId: nil)
        XCTAssertEqual(request, "POST /app/rooms/r/messages")
        XCTAssertEqual(body(), ["client_id": "c1", "text": "안녕", "to": NSNull(), "card_id": NSNull()], "새 질문은 null로 분명히 보낸다")

        stub(201, RoomFixtures.room("r", "새 방"))
        _ = try await client.createRoom(clientId: "c2", profiles: ["alpha", "beta"], lead: "beta", name: nil)
        XCTAssertEqual(request, "POST /app/rooms")
        XCTAssertEqual(body(), ["client_id": "c2", "profiles": ["alpha", "beta"], "lead": "beta"])

        stub(200, RoomFixtures.room("r", "새 이름"))
        _ = try await client.updateRoom(id: "r", name: "새 이름", leadMemberId: nil, addProfiles: nil, conclusionBy: nil)
        XCTAssertEqual(request, "PATCH /app/rooms/r")
        XCTAssertEqual(body(), ["name": "새 이름"], "바꾼 것만 보낸다")
        _ = try await client.updateRoom(id: "r", name: nil, leadMemberId: nil, addProfiles: nil, conclusionBy: .members)
        XCTAssertEqual(body(), ["conclusion_by": "members"])

        let approval = try XCTUnwrap(try card(RoomFixtures.approval).approval)
        stub(200, [:] as RoomFixtures.JSON)
        try await client.approveRoomCommand(roomId: "r", approval: approval, choice: "deny")
        XCTAssertEqual(request, "POST /app/rooms/r/approve")
        XCTAssertEqual(body(), ["member_id": "m_b", "task_id": "task-1", "execution_generation": 2, "request_id": "req-1", "choice": "deny"])

        let task = try XCTUnwrap(try card(RoomFixtures.uncertain).uncertain.first)
        stub(202, [:] as RoomFixtures.JSON)
        try await client.resolveRoomTask(roomId: "r", task: task, retry: true)
        XCTAssertEqual(request, "POST /app/rooms/r/tasks/task-9/retry")
        XCTAssertEqual(body(), ["member_id": "m_b", "execution_generation": 1])
        try await client.resolveRoomTask(roomId: "r", task: task, retry: false)
        XCTAssertEqual(request, "POST /app/rooms/r/tasks/task-9/discard")
        try await client.concludeRoomCard(roomId: "r", cardId: "t")
        XCTAssertEqual(request, "POST /app/rooms/r/cards/t/conclude")
        try await client.stopRoom(id: "r")
        XCTAssertEqual(request, "POST /app/rooms/r/stop")
        try await client.setRoomViewing(roomId: "r", viewing: true)
        XCTAssertEqual(request, "POST /app/rooms/r/viewing")
        try await client.cancelRoomMessage(roomId: "r", clientId: "c1")
        XCTAssertEqual(request, "DELETE /app/rooms/r/messages/c1")
        try await client.deleteRoom(id: "r")
        XCTAssertEqual(request, "DELETE /app/rooms/r")
    }

    /// 참여자를 앉히는 두 요청만 오래 기다린다(서버가 프로필마다 연결한다).
    func testOnlySeatingWaitsLonger() async throws {
        func timeout() -> TimeInterval? { StubURLProtocol.lastRequest?.timeoutInterval }
        stub(200, RoomFixtures.room("r", "방"))
        _ = try await client.createRoom(clientId: "c", profiles: ["alpha", "beta"], lead: "alpha", name: nil)
        XCTAssertEqual(timeout(), 150)
        _ = try await client.updateRoom(id: "r", name: nil, leadMemberId: nil, addProfiles: ["delta"], conclusionBy: nil)
        XCTAssertEqual(timeout(), 150)
        _ = try await client.updateRoom(id: "r", name: "이름", leadMemberId: nil, addProfiles: nil, conclusionBy: nil)
        XCTAssertEqual(timeout(), APIClient.requestTimeout)
    }

    func testStatusCodesOfRooms() async {
        for (status, expected) in [(403, APIError.server(403)), (503, .server(503)), (404, .notFound)] {
            stub(status, ["error": "x"])
            do { try await client.stopRoom(id: "r"); XCTFail() } catch { XCTAssertEqual(error as? APIError, expected) }
        }
        stub(400, ["error": "profile not available: beta"])
        do { _ = try await client.createRoom(clientId: "c", profiles: ["alpha", "beta"], lead: "alpha", name: nil); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .badRequest("profile not available: beta")) }
    }

    func testConflictCarriesReason() async {
        stub(409, ["error": "used_up"])
        do { try await client.continueRoomCard(roomId: "r", cardId: "t"); XCTFail() }
        catch { XCTAssertEqual(error as? APIError, .roomConflict("used_up")) }
    }
}

// MARK: - 문구와 조건

final class RoomPresentationTests: XCTestCase {
    typealias P = RoomPresentation

    func testFirstSentence() {
        XCTAssertEqual(P.split("먼저 고칩니다. 그다음 냅니다.").first, "먼저 고칩니다.")
        XCTAssertEqual(P.split("먼저 고칩니다. 그다음 냅니다.").rest, "그다음 냅니다.")
        XCTAssertEqual(P.split("버전 1.5로 냅니다. 끝.").first, "버전 1.5로 냅니다.", "숫자 안의 점에서 끊지 않는다")
        XCTAssertEqual(P.split("**먼저. 고칩니다.** 다음").first, "**먼저. 고칩니다.**", "굵게 안에서 끊지 않는다")
        XCTAssertEqual(P.split("## 결론\n본문").first, "결론")
        XCTAssertEqual(P.split("## 결론\n본문").rest, "본문")
        XCTAssertEqual(P.split("마침표 없는 한 줄\n\n둘째").first, "마침표 없는 한 줄")
        XCTAssertNil(P.split("- 하나\n- 둘").first)
        XCTAssertNil(P.split("1. 하나\n2. 둘").first)
        XCTAssertNil(P.split("```\ncode\n```").first)
        XCTAssertEqual(P.split("- 하나\n- 둘").rest, "- 하나\n- 둘", "글은 그대로다")
        XCTAssertNil(P.split("  ").first)
        XCTAssertEqual(P.split("“냅니다.” 라고 했습니다. 끝.").first, "“냅니다.”")
    }

    func testTitles() throws {
        XCTAssertEqual(P.title(try card(RoomFixtures.collecting)), "의견 모으는 중")
        XCTAssertEqual(P.title(try card(RoomFixtures.concluding)), "일부 실패", "실패한 멤버가 있으면 알린다")
        XCTAssertEqual(P.title(try card(RoomFixtures.stopping)), "중지 확인 중")
        XCTAssertEqual(P.title(try card(RoomFixtures.uncertain)), "실행 여부 불명")
        XCTAssertEqual(P.title(try card(RoomFixtures.noConclusion)), "결론 없음")
        XCTAssertNil(P.title(try card(RoomFixtures.conclusion)), "대장 글이 제목이다")
        XCTAssertEqual(["max_rounds", "max_messages", "no_opinions", "stopped", "lead_failed"].compactMap(P.reasonText).count, 5)
        XCTAssertNil(P.reasonText("other"))
        XCTAssertEqual(P.noteText(try card(RoomFixtures.continuedNothing)), "추가 의견 없음")
        XCTAssertNil(P.noteText(try card(RoomFixtures.noConclusion)))
    }

    func testProvisionalConclusionOnlyWhileCollecting() throws {
        XCTAssertEqual(P.provisionalText(try card(RoomFixtures.provisional)), "오류부터 고치는 쪽입니다.")
        XCTAssertNil(P.provisionalText(try card(RoomFixtures.collecting)))
        var json = RoomFixtures.provisional
        json["conclusion"] = RoomFixtures.statement(9, "m_a", "결론")
        XCTAssertNil(P.provisionalText(try card(json)), "결론이 오면 사라진다")
        json = RoomFixtures.provisional
        json["state"] = "no_conclusion"
        XCTAssertNil(P.provisionalText(try card(json)), "의견 모으는 카드에만 보인다")
        json = RoomFixtures.provisional
        json["provisional"] = RoomFixtures.statement(1, "m_a", "- **하나**\n- 둘")
        let listed = P.provisionalText(try card(json))
        XCTAssertEqual(listed?.contains("하나"), true)
        XCTAssertEqual(listed?.contains("둘"), false, "한 줄만")
    }

    func testNoConclusionReasons() throws {
        let notCalled = try card(RoomFixtures.notCalled)
        XCTAssertEqual(P.title(notCalled), "결론 없음")
        XCTAssertEqual(P.reasonText(notCalled.reason), "대장 호출 없음")
        XCTAssertTrue(notCalled.actions.conclude)
        XCTAssertEqual(P.concludeTitle(notCalled, leadName: "Alpha"), "Alpha에게 결론 요청")
        // 까닭이 없을 수도 있다.
        var json = RoomFixtures.noConclusion
        json["reason"] = RoomFixtures.null
        XCTAssertNil(P.reasonText(try card(json).reason))
        let room = try decode(Room.self, RoomFixtures.room("r", "방", status: RoomFixtures.status("no_conclusion")))
        XCTAssertEqual(P.rowLine(room), .init(text: "결론 없음", tone: .muted))
    }

    func testStoppedTasks() throws {
        func with(_ base: RoomFixtures.JSON, _ tasks: [RoomFixtures.JSON]) throws -> RoomCard {
            var json = base
            json["uncertain"] = tasks
            return try card(json)
        }
        let unknown = try card(RoomFixtures.uncertain)
        XCTAssertEqual(unknown.uncertain[0].actions, [.discard], "실행됐는지 모르는 작업은 다시 시도할 수 없다")
        XCTAssertFalse(P.mayRunTwice(unknown.uncertain[0]), "다시 시도가 없으면 두 번 실행 경고도 없다")
        let risky = try with(RoomFixtures.uncertain, [RoomFixtures.task("m_b", "unknown", ["retry"])])
        XCTAssertTrue(P.mayRunTwice(risky.uncertain[0]))
        // 보류된 답: 결론 없음 카드에서도 다시 시도할 수 있고 응답 끊김이 아니다.
        let deferred = try card(RoomFixtures.deferred)
        XCTAssertEqual(P.title(deferred), "결론 없음")
        XCTAssertEqual(P.reasonText(deferred.reason), "보류된 답 있음")
        XCTAssertEqual(P.memberLine(deferred.members[2], card: deferred, now: Date()), .init(text: "답 보류", tone: .warn))
        XCTAssertEqual(deferred.uncertain[0].actions, [.retry])
        XCTAssertFalse(P.mayRunTwice(deferred.uncertain[0]))
        XCTAssertTrue(deferred.actions.conclude)
        XCTAssertFalse(P.namesTasks(deferred), "멤버 줄에 이미 보인다")
        XCTAssertTrue(P.namesTasks(try with(RoomFixtures.conclusion, [RoomFixtures.task("m_c", "deferred", ["retry"])])), "결론 카드에는 멤버 줄이 없다")
        let prepare = try with(RoomFixtures.uncertain, [RoomFixtures.task("m_c", "prepare", ["retry"])])
        XCTAssertEqual(P.memberLine(prepare.members[2], card: prepare, now: Date()).text, "준비 멈춤")
        XCTAssertFalse(P.mayRunTwice(prepare.uncertain[0]))
        XCTAssertEqual(P.reasonText("conclude_failed"), "결론 요청 실패")
    }

    func testDeferredAnswerBesideOtherStates() throws {
        let answered = try card(RoomFixtures.answerWithDeferred)
        XCTAssertEqual(answered.state, .answer)
        XCTAssertEqual(answered.uncertain.map(\.actions), [[.retry]])
        XCTAssertEqual(P.memberLine(P.shownMembers(answered)[1], card: answered, now: Date()).text, "답 보류")
        XCTAssertFalse(answered.actions.conclude)
        // 다시 시도한 뒤 쓰는 중이면 멤버의 지금 상태가 먼저다.
        var json = RoomFixtures.answerWithDeferred
        json["state"] = "collecting"
        json["members"] = [RoomFixtures.member("m_c", "writing")]
        json["actions"] = ["conclude": false, "continue": false, "stop": true]
        let retried = try card(json)
        XCTAssertEqual(P.memberLine(retried.members[0], card: retried, now: Date()), .init(text: "쓰는 중", tone: .accent))
        XCTAssertTrue(retried.actions.stop)
        // 한도와 중지는 보류된 답이 있어도 자기 까닭을 지킨다.
        for (reason, text) in [("max_rounds", "토론 한도 도달"), ("max_messages", "메시지 한도 도달"), ("stopped", "토론 중지")] {
            json = RoomFixtures.deferred
            json["reason"] = reason
            XCTAssertEqual(P.reasonText(try card(json).reason), text)
            XCTAssertEqual(try card(json).uncertain.count, 1)
        }
    }

    func testPreviousConclusionStaysVisible() throws {
        let c = try card(RoomFixtures.previousConclusion)
        XCTAssertEqual(P.title(c), "결론 없음", "지금 상태가 제목이다")
        XCTAssertEqual(P.reasonText(c.reason), "보류된 답 있음")
        XCTAssertTrue(P.showsPreviousConclusion(c))
        XCTAssertFalse(P.showsPreviousConclusion(try card(RoomFixtures.noConclusion)), "앞 결론이 없다")
        var json = RoomFixtures.previousConclusion
        for state in RoomCardState.allCases {
            json["state"] = state.rawValue
            let expected = [.noConclusion, .collecting, .concluding, .stopping, .uncertain, .answer].contains(state)
            XCTAssertEqual(P.showsPreviousConclusion(try card(json)), expected, state.rawValue)
        }
        // 이어진 토론에서 한 명만 답했다: 답이 먼저이고, 앞 토론을 열 줄도 남는다.
        let answered = try card(RoomFixtures.answerAfterConclusion)
        XCTAssertEqual(answered.state, .answer)
        XCTAssertEqual(P.discussionLabel(answered), "의견 5개")
    }

    func testCancellableDoesNotDependOnState() throws {
        let sending = try decode(RoomPending.self, RoomFixtures.pending("c", "x", "sending", cancellable: true))
        XCTAssertEqual(sending.state, .sending)
        XCTAssertTrue(sending.cancellable)
    }

    func testQuestionStaysOpenAfterConclusion() throws {
        let c = try card(RoomFixtures.askingAfterConclusion)
        XCTAssertNotNil(c.conclusion)
        XCTAssertEqual(P.destination(RoomDraft(), cards: [c], inCard: nil), .init(cardId: c.cardId, to: "m_b"), "답은 물은 멤버에게")
        XCTAssertEqual(P.discussionLabel(c), "의견 4개", "더 모으는 중이 아니다")
        XCTAssertEqual(P.concludeTitle(c, leadName: "Alpha"), "결론 다시 요청")
    }

    func testFailureTexts() {
        let name: (String) -> String = { $0 == "default" ? "Alpha" : $0 }
        XCTAssertEqual(P.createFailureText(APIError.badRequest("profile not available: default"), name: name), "Alpha 프로필 참여 불가")
        XCTAssertEqual(P.saveFailureText(APIError.badRequest("profile not available: beta"), name: name), "beta 프로필 참여 불가")
        XCTAssertEqual(P.createFailureText(APIError.badRequest("invalid name")), "입력 확인 필요")
        XCTAssertEqual(P.createFailureText(APIError.server(503)), P.serverOffline)
        XCTAssertEqual(P.saveFailureText(APIError.server(403)), "다른 서버의 방, 수정 불가")
        XCTAssertEqual(P.actionFailureText(APIError.server(503)), P.serverOffline)
        XCTAssertEqual(P.actionFailureText(APIError.server(403)), "권한 없음")
        XCTAssertEqual(P.actionFailureText(APIError.notFound), "이미 없어진 항목")
        XCTAssertEqual(P.actionFailureText(APIError.unreachable), "전송 실패\n연결 확인 필요")
    }

    func testMemberLines() throws {
        let now = RoomFixtures.base.addingTimeInterval(0.5)
        func line(_ json: RoomFixtures.JSON, _ index: Int) throws -> P.Line {
            let c = try card(json)
            return P.memberLine(c.members[index], card: c, now: now)
        }
        XCTAssertEqual(try line(RoomFixtures.collecting, 0), .init(text: "쓰는 중 12초", tone: .accent))
        XCTAssertEqual(try line(RoomFixtures.collecting, 1).tone, .text)
        XCTAssertEqual(try line(RoomFixtures.collecting, 2), .init(text: "차례 대기", tone: .muted))
        XCTAssertEqual(try line(RoomFixtures.slow, 1), .init(text: "응답 지연 2분", tone: .warn))
        XCTAssertEqual(try line(RoomFixtures.answer, 1), .init(text: "통과", tone: .muted))
        XCTAssertEqual(try line(RoomFixtures.answer, 2), .init(text: "사용 한도 도달", tone: .warn))
        XCTAssertEqual(try line(RoomFixtures.concluding, 0), .init(text: "결론 쓰는 중", tone: .accent))
        XCTAssertEqual(try line(RoomFixtures.stopping, 0), .init(text: "중지", tone: .muted))
        XCTAssertEqual(try line(RoomFixtures.stopping, 1), .init(text: "중지 확인 중", tone: .muted))
        XCTAssertEqual(try line(RoomFixtures.uncertain, 1), .init(text: "응답 끊김", tone: .warn))
    }

    func testDiscussionLabel() throws {
        XCTAssertEqual(P.discussionLabel(try card(RoomFixtures.collecting)), "의견 1개")
        XCTAssertEqual(P.discussionLabel(try card(RoomFixtures.conclusion)), "토론 4개")
        XCTAssertEqual(P.discussionLabel(try card(RoomFixtures.asking)), "의견은 계속 모으는 중")
        XCTAssertEqual(P.discussionLabel(try card(RoomFixtures.noConclusion)), "토론 보기")
        XCTAssertNil(P.discussionLabel(try card(RoomFixtures.approval)), "의견이 없으면 줄도 없다")
        XCTAssertNil(P.discussionLabel(try card(RoomFixtures.answer)), "한 명의 답변은 카드가 전부다")
    }

    func testRowLines() throws {
        let rooms = try decode(RoomsEnvelope.self, RoomFixtures.envelope()).rooms
        func line(_ id: String) -> P.Line { P.rowLine(rooms.first { $0.roomId == id }!) }
        XCTAssertEqual(line("r_collecting"), .init(text: "의견 모으는 중", tone: .accent))
        XCTAssertEqual(line("r_question"), .init(text: "Beta 질문", tone: .warn))
        XCTAssertEqual(line("r_approval"), .init(text: "Beta 확인 필요", tone: .warn))
        XCTAssertEqual(line("r_conclusion"), .init(text: "결론: 오류를 먼저 고치고, 새 화면은 다음 주에 냅니다.", tone: .muted))
        XCTAssertEqual(line("r_none"), .init(text: "결론 없음  토론 한도 도달", tone: .muted))
        for room in rooms { XCTAssertFalse(P.rowLine(room).text.contains("·")) }
    }

    func testDestination() throws {
        let room = try decode(Room.self, RoomFixtures.room("r", "방"))
        let running = try card(RoomFixtures.collecting), asking = try card(RoomFixtures.asking), ended = try card(RoomFixtures.conclusion)
        // 진행 중인 카드의 답, 끝난 뒤에는 새 질문.
        XCTAssertEqual(P.destination(RoomDraft(), cards: [ended, running], inCard: nil), .init(cardId: running.cardId, to: nil))
        XCTAssertEqual(P.destination(RoomDraft(), cards: [running, ended], inCard: nil), .init(cardId: nil, to: nil))
        // 질문은 답할 때까지 먼저다. 받는 사람은 질문한 멤버.
        let ask = P.destination(RoomDraft(), cards: [asking, running], inCard: nil)
        XCTAssertEqual(ask, .init(cardId: asking.cardId, to: "m_b"))
        XCTAssertEqual(P.placeholder(ask, cards: [asking, running], room: room), "Beta에게 답하기")
        XCTAssertEqual(P.destination(RoomDraft(recipient: .everyone), cards: [asking], inCard: nil), .init(cardId: asking.cardId, to: nil))
        XCTAssertEqual(P.destination(RoomDraft(asNewQuestion: true), cards: [asking], inCard: nil), .init(cardId: nil, to: nil))
        // 토론 화면은 끝난 카드에도 이어 쓴다.
        let inside = P.destination(RoomDraft(recipient: .member("m_c")), cards: [ended], inCard: ended)
        XCTAssertEqual(inside, .init(cardId: ended.cardId, to: "m_c"))
        XCTAssertEqual(P.placeholder(inside, cards: [ended], room: room), "Gamma에게")
        XCTAssertEqual(P.placeholder(.init(cardId: nil, to: nil), cards: [], room: room), "모두에게")
    }

    /// 받을 곳은 적기 시작할 때 정해지고, 적는 사이 카드가 바뀌어도 그대로다.
    func testDestinationStaysWhileTyping() throws {
        let room = try decode(Room.self, RoomFixtures.room("r", "방"))
        let running = try card(RoomFixtures.collecting), asking = try card(RoomFixtures.asking), ended = try card(RoomFixtures.conclusion)
        func now(_ draft: RoomDraft, _ cards: [RoomCard]) -> P.Destination { P.destination(draft, cards: cards, inCard: nil) }
        // 새 질문을 적는 사이 카드가 물어 왔다.
        var draft = RoomDraft()
        draft.write("새", to: now(draft, [ended]))
        draft.write("새 질문", to: now(draft, [ended, asking]))
        XCTAssertEqual(now(draft, [ended, asking]), .init(cardId: nil, to: nil))
        XCTAssertEqual(P.destinationText(now(draft, [ended, asking]), cards: [ended, asking], room: room), "새 질문, 모두에게")
        // 비우면 다시 정한다.
        draft.write("", to: now(draft, [ended, asking]))
        XCTAssertEqual(now(draft, [ended, asking]), .init(cardId: asking.cardId, to: "m_b"))
        // 답을 적는 사이 질문이 끝났다.
        draft.write("답", to: now(draft, [asking]))
        XCTAssertEqual(P.destinationText(now(draft, [asking]), cards: [asking], room: room), "Beta에게 답하기")
        var closed = asking
        closed.state = .conclusion
        XCTAssertEqual(now(draft, [closed]), .init(cardId: asking.cardId, to: "m_b"))
        XCTAssertEqual(P.destinationText(now(draft, [closed]), cards: [closed], room: room), "앞 질문에 이어서, Beta에게")
        // 받는 사람만 바꾸면 붙을 카드는 그대로다.
        draft.choose(.everyone)
        XCTAssertEqual(now(draft, [closed, running]), .init(cardId: asking.cardId, to: nil))
        // 적는 사이 토론이 끝나 이어 쓸 카드가 없어도 새 질문으로 바꿀 수 있다.
        XCTAssertTrue(P.offersNewQuestion(now(draft, [closed]), cards: [closed]))
        XCTAssertTrue(P.offersNewQuestion(.init(), cards: [running]), "되돌리기")
        XCTAssertFalse(P.offersNewQuestion(.init(), cards: [closed]))
        // 새 질문으로 바꾸거나 되돌리면 지금 카드로 다시 정한다.
        draft.sendAsNewQuestion(true, cards: [closed, running])
        XCTAssertEqual(now(draft, [closed, running]), .init(cardId: nil, to: nil))
        draft.sendAsNewQuestion(false, cards: [closed, running])
        XCTAssertEqual(now(draft, [closed, running]), .init(cardId: running.cardId, to: nil))
    }

    /// 골라 둔 프로필이 꺼져 줄이 사라졌으면, 다른 하나를 골라도 안 보이는 그 프로필과의 단체방이 되지 않는다.
    func testAPickWithoutARowIsDropped() {
        func summary(_ name: String, enabled: Bool = true) -> ProfileSummary {
            ProfileSummary(name: name, displayName: "", description: "", isDefault: false, model: nil, provider: nil,
                           standalone: false, parked: false, served: true, skillCount: 0, cronCount: 0, alias: nil,
                           appChat: ProfileAppChat(enabled: enabled, autoRoute: false), icon: nil)
        }
        let profiles = [summary("a", enabled: false), summary("b"), summary("c")]
        XCTAssertEqual(P.stillListed(["a", "b"], profiles: profiles), ["b"])
        XCTAssertEqual(P.toggled(P.stillListed(["a"], profiles: profiles), "b", seatable: ["a", "b", "c"], maxMembers: 6), ["b"])
        XCTAssertEqual(P.stillListed(["a"], profiles: []), ["a"], "목록을 아직 못 받음")
    }

    func testPickingProfiles() {
        let seats = ["a", "b", "c"]
        func toggled(_ s: [String], _ n: String, max: Int = 6) -> [String] { P.toggled(s, n, seatable: seats, maxMembers: max) }
        XCTAssertEqual(toggled(["a"], "b"), ["a", "b"])
        XCTAssertEqual(toggled(["a", "b"], "a"), ["b"])
        XCTAssertEqual(toggled(["a", "b"], "outside"), ["outside"], "앉을 수 없는 프로필은 혼자만")
        XCTAssertEqual(toggled(["outside"], "a"), ["a"])
        XCTAssertEqual(toggled(["a", "b"], "c", max: 2), ["a", "b"])
        XCTAssertFalse(P.canPickSeveral(canCreate: false, seatable: seats))
        XCTAssertFalse(P.canPickSeveral(canCreate: true, seatable: ["a"]))
        XCTAssertTrue(P.canPickSeveral(canCreate: true, seatable: seats))
        // 권한이 없으면 한 명만 고르는 시트가 뜬다: 없는 자리로는 둘을 고를 수도 없다.
        XCTAssertEqual(P.toggled(["a"], "b", seatable: [], maxMembers: 6), ["b"])
    }

    func testTimelineMixesReplies() throws {
        let c = try card(RoomFixtures.card("t", "conclusion", question: "q", members: RoomFixtures.done, opinions: RoomFixtures.opinions,
                                           extra: ["replies": [["text": "내 답", "at": RoomFixtures.iso(597.5), "to": RoomFixtures.null, "client_id": "x"] as RoomFixtures.JSON]]))
        XCTAssertEqual(P.timeline(c).map(\.id), ["o1", "o2", "r0", "o3", "o4", "o5"])
    }

    func testUndeliveredQuestionIsNotShownTwice() throws {
        let c = try card(RoomFixtures.card("t", "collecting", question: "q", members: [],
                                           extra: ["pending": [RoomFixtures.pending("q-t", "q", "waiting_connection", cancellable: true),
                                                               RoomFixtures.pending("r1", "답", "waiting_turn", cancellable: true)]]))
        XCTAssertEqual(c.questionPending?.state, .waitingConnection)
        XCTAssertEqual(c.replyPending.map(\.clientId), ["r1"])
    }

    func testNoMiddleDotAndNounStyle() {
        let texts = [P.cannotCreate, P.runTwiceWarning, P.noMoreOpinions, P.queued, P.slowServer, P.serverOffline, P.goneDiscussion, P.attachmentsStay]
            + ["max_rounds", "not_called", "lead_failed", "deferred", "conclude_failed"].compactMap(P.reasonText)
            + [APIError.server(403), .server(503), .notFound].flatMap { [P.actionFailureText($0), P.saveFailureText($0), P.createFailureText($0)] }
            + ["not_paused", "used_up", "superseded", "no_longer_pending", "x"].map(P.conflictText)
            + [P.createFailureText(APIError.server(403)), P.createFailureText(APIError.unreachable), P.saveFailureText(APIError.roomConflict("running"))]
        for text in texts {
            XCTAssertFalse(text.contains("·"), text)
            XCTAssertFalse(text.hasSuffix("해요") || text.hasSuffix("어요") || text.hasSuffix("니다"), text)
        }
        XCTAssertEqual(P.pendingText(.waitingTurn), "토론 뒤 전달")
        XCTAssertEqual(P.pendingText(.waitingConnection), "연결 대기")
    }
}

// MARK: - 저장소

@MainActor
final class RoomStoreTests: XCTestCase {
    private var api: FakeRoomsAPI!
    private var store: RoomStore!
    private var reports: [String] = []

    override func setUp() async throws {
        api = try FakeRoomsAPI()
        for entry in RoomFixtures.entries {
            let detail = try decode(RoomDetail.self, RoomFixtures.detail(entry))
            api.details[detail.room.roomId] = detail
        }
        store = RoomStore(api: api)
        store.onReport = { [weak self] in self?.reports.append($0) }
        reports = []
    }

    private func until(_ what: String, _ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertTrue(condition(), what)
    }

    func testOldPluginLeavesNoTrace() async {
        api.envelope = .failure(.notFound)
        await store.refresh()
        XCTAssertFalse(store.isSupported)
        XCTAssertTrue(store.rooms.isEmpty)
        XCTAssertTrue(reports.isEmpty, "오류도 알리지 않는다")
    }

    func testUnsupportedHermesHidesRoomsAndOfflineKeepsThem() async throws {
        await store.refresh()
        let count = store.rooms.count
        XCTAssertGreaterThan(count, 0)
        api.envelope = .failure(.unreachable)
        await store.refresh()
        XCTAssertEqual(store.rooms.count, count, "연결 문제로 목록을 비우지 않는다")
        api.envelope = .success(try decode(RoomsEnvelope.self, RoomFixtures.envelope(rooms: [], available: false, reason: "unsupported", canCreate: false)))
        await store.refresh()
        XCTAssertFalse(store.isSupported)
        XCTAssertTrue(store.rooms.isEmpty)
    }

    func testRetrySendsSameIdAndContent() async {
        api.sendResults = [.failure(.unreachable)]
        await store.send("안녕", to: "m_b", cardId: "t_collecting", in: "r_collecting")
        let failed = store.outgoing["r_collecting"]?.first
        XCTAssertEqual(failed?.state, .failed)
        await store.retry(failed!.clientId, in: "r_collecting")
        XCTAssertEqual(api.sent.count, 2)
        XCTAssertEqual(api.sent[0].clientId, api.sent[1].clientId)
        XCTAssertEqual(api.sent[0].text, api.sent[1].text)
        XCTAssertEqual(api.sent[0].to, api.sent[1].to)
        XCTAssertEqual(api.sent[0].cardId, api.sent[1].cardId)
        guard case .accepted? = store.outgoing["r_collecting"]?.first?.state else { return XCTFail("받아들여짐") }
        // 다른 글은 다른 번호다.
        await store.send("안녕", to: "m_b", cardId: "t_collecting", in: "r_collecting")
        XCTAssertNotEqual(api.sent[2].clientId, api.sent[0].clientId)
    }

    func testRetryIgnoresMessagesAlreadyAccepted() async {
        await store.send("안녕", to: nil, cardId: nil, in: "r_none")
        await store.retry(api.sent[0].clientId, in: "r_none")
        XCTAssertEqual(api.sent.count, 1)
    }

    func testOutgoingDisappearsOnceServerShowsIt() async throws {
        await store.send("새 질문", to: nil, cardId: nil, in: "r_none")
        let id = api.sent[0].clientId
        XCTAssertEqual(store.outgoing["r_none"]?.count, 1)
        var entry = RoomFixtures.card("t_new", "collecting", question: "새 질문", members: [])
        entry["question"] = ["text": "새 질문", "at": RoomFixtures.iso(1), "client_id": id] as RoomFixtures.JSON
        api.details["r_none"]?.cards.append(try card(entry))
        await store.reload("r_none")
        XCTAssertEqual(store.outgoing["r_none"], [])
    }

    func testUndeliveredQuestionReplacesOutgoing() async throws {
        for refused in [false, true] {
            await store.send("새 질문", to: nil, cardId: nil, in: "r_none")
            let id = api.sent.last!.clientId
            var json = RoomFixtures.undelivered(refused: refused)
            json["question"] = ["text": "새 질문", "at": RoomFixtures.iso(1), "client_id": id] as RoomFixtures.JSON
            json["pending"] = [RoomFixtures.pending(id, "새 질문", refused ? "refused" : "waiting_connection", cancellable: true)]
            let card = try card(json)
            api.details["r_none"]?.cards = [card]
            await store.reload("r_none")
            XCTAssertEqual(store.outgoing["r_none"], [], "질문의 번호로 짝을 찾는다")
            XCTAssertEqual(card.questionPending?.state, refused ? .refused : .waitingConnection)
            XCTAssertTrue(card.replyPending.isEmpty)
            await store.cancel(id, in: "r_none")
            XCTAssertEqual(api.actions.last, "cancel:\(id)")
        }
    }

    /// 취소는 닿았는데 그 답을 못 받았던 글: 다시 보내기를 누르면 새 번호로 간다.
    func testResendingCancelledMessageUsesNewId() async {
        api.sendResults = [.failure(.unreachable), .failure(.roomConflict("cancelled"))]
        await store.send("취소가 먼저 닿은 글", to: "m_b", cardId: "t_none", in: "r_none")
        await store.retry(api.sent[0].clientId, in: "r_none")
        XCTAssertEqual(api.sent.count, 3)
        guard api.sent.count == 3 else { return }
        XCTAssertNotEqual(api.sent[2].clientId, api.sent[1].clientId)
        XCTAssertEqual(api.sent[2].text, "취소가 먼저 닿은 글")
        XCTAssertEqual(api.sent[2].to, "m_b")
        XCTAssertEqual(api.sent[2].cardId, "t_none")
        XCTAssertEqual(store.outgoing["r_none"]?.map(\.clientId), [api.sent[2].clientId], "두 번 보이지 않는다")
        XCTAssertTrue(reports.isEmpty)
    }

    /// 새 번호도 거절되면 멈추고 글을 남긴다.
    func testRenewedMessageIsNotRenewedAgain() async {
        api.sendResults = [.failure(.roomConflict("cancelled")), .failure(.roomConflict("cancelled"))]
        await store.send("글", to: nil, cardId: nil, in: "r_none")
        XCTAssertEqual(api.sent.count, 2)
        XCTAssertEqual(store.outgoing["r_none"]?.map(\.state), [.failed])
    }

    /// 서버가 거절한 글: 거절된 것을 거두고 같은 내용을 새 번호로 보낸다.
    func testResendingRefusedMessage() async throws {
        let refused = RoomPending(clientId: "old", text: "거절된 답", to: "m_b", state: .refused, cancellable: true)
        await store.resend(refused, cardId: "t_none", in: "r_none")
        XCTAssertEqual(api.actions, ["cancel:old"])
        XCTAssertEqual(api.sent.count, 1)
        let sent = try XCTUnwrap(api.sent.first)
        XCTAssertNotEqual(sent.clientId, "old")
        XCTAssertEqual([sent.text, sent.to, sent.cardId], ["거절된 답", "m_b", "t_none"])
        XCTAssertEqual(store.outgoing["r_none"]?.count, 1)
        // 그사이 전달됐으면 다시 보내지 않는다.
        api.actionError = .roomConflict("sent")
        await store.resend(RoomPending(clientId: "gone", text: "글", to: nil, state: .refused, cancellable: true), cardId: "t_none", in: "r_none")
        XCTAssertEqual(api.sent.count, 1)
        XCTAssertEqual(reports, ["이미 전달된 글"])
    }

    private func showRefused(_ json: RoomFixtures.JSON) async throws -> RoomPending {
        api.details["r_none"]?.cards = [try card(json)]
        await store.reload("r_none")
        return try XCTUnwrap(store.details["r_none"]?.cards.first?.pending.first)
    }

    /// 다시 읽기가 실패해 옛 내용이 남아도 거둔 글은 바로 사라지고, 다시 눌러도 한 번만 간다.
    func testRefusedRowLeavesAtOnceAndIsSentOnce() async throws {
        for json in [RoomFixtures.refusedReply, RoomFixtures.undelivered(refused: true)] {
            let refused = try await showRefused(json)
            let sent = api.sent.count
            api.detailError = .unreachable
            await store.resend(refused, cardId: nil, in: "r_none")
            XCTAssertEqual(store.details["r_none"]?.cards.flatMap(\.pending), [])
            XCTAssertNil(store.details["r_none"]?.cards.first { $0.cardId == "t_undelivered" }, "거둔 질문은 카드도 없다")
            await store.resend(refused, cardId: nil, in: "r_none")
            XCTAssertEqual(api.sent.count, sent + 1)
            api.detailError = nil
            // 취소보다 먼저 만들어진 늦은 응답이 와도 되살아나지 않는다.
            await store.reload("r_none")
            XCTAssertEqual(store.details["r_none"]?.cards.flatMap(\.pending), [])
        }
    }

    /// 취소의 답을 못 받으면 닿았는지 모른다: 글은 전송 실패로 남고, 나중에 다시 보내도 한 번만 간다.
    func testLostCancelReplyKeepsText() async throws {
        for reached in [true, false] {
            let refused = try await showRefused(RoomFixtures.refusedReply)
            let sent = api.sent.count
            api.actionError = .unreachable
            if reached { api.details["r_none"]?.cards = [try card(RoomFixtures.noConclusion)] }
            await store.resend(refused, cardId: "t_none", in: "r_none")
            XCTAssertEqual(api.sent.count, sent)
            let kept = try XCTUnwrap(store.outgoing["r_none"]?.last)
            XCTAssertEqual(kept.state, .failed)
            XCTAssertEqual([kept.text, kept.cardId], [refused.text, "t_none"])
            XCTAssertEqual(store.details["r_none"]?.cards.flatMap(\.pending), [], "두 번 보이지 않는다")
            await store.retry(kept.clientId, in: "r_none")
            XCTAssertEqual(api.sent.count, sent, "거두기 전에는 보내지 않는다")
            api.actionError = nil
            await store.retry(kept.clientId, in: "r_none")
            await store.retry(kept.clientId, in: "r_none")
            await store.resend(refused, cardId: "t_none", in: "r_none")
            XCTAssertEqual(api.sent.count, sent + 1)
            XCTAssertNotEqual(api.sent.last?.clientId, refused.clientId)
            XCTAssertEqual(api.sent.last?.text, refused.text)
            store = RoomStore(api: api)
        }
    }

    /// 읽기가 한 번 실패해도 알림을 기다리지 않고 다시 읽는다. 닫으면 멈춘다.
    func testFailedReadIsRetriedWhileOpen() async {
        store = RoomStore(api: api, retryDelays: [.milliseconds(10)])
        store.enter("r_none")
        await until("열면 읽는다") { store.details["r_none"] != nil }
        api.detailError = .unreachable
        let reads = api.detailCalls.count
        await store.reload("r_none")
        XCTAssertEqual(store.details["r_none"]?.stale, true)
        await until("되풀이해 읽는다") { api.detailCalls.count >= reads + 3 }
        api.detailError = nil
        await until("늦음 표시가 사라진다") { store.details["r_none"]?.stale == false }
        let settled = api.detailCalls.count
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(api.detailCalls.count, settled, "성공하면 멈춘다")

        api.detailError = .unreachable
        await store.reload("r_none")
        store.leave("r_none")
        let left = api.detailCalls.count
        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(api.detailCalls.count, left, "닫은 방은 다시 읽지 않는다")
    }

    func testSendingToMissingCardKeepsTextAndRereads() async {
        api.sendResults = [.failure(.notFound)]
        await store.send("늦은 답", to: nil, cardId: "gone", in: "r_none")
        XCTAssertEqual(store.outgoing["r_none"]?.first?.state, .failed)
        XCTAssertEqual(api.detailCalls, ["r_none"])
    }

    func testMissingRoomLeavesList() async {
        await store.refresh()
        api.details["r_none"] = nil
        api.actionError = .notFound
        await store.stop("r_none")
        XCTAssertNil(store.room("r_none"))
        XCTAssertEqual(reports, ["이미 없어진 항목"])
    }

    func testControlsWhileServerIsOffline() async throws {
        await store.refresh()
        api.actionError = .server(503)
        await store.stop("r_collecting")
        await store.conclude(try card(RoomFixtures.notCalled), in: "r_not_called")
        XCTAssertEqual(reports, [RoomPresentation.serverOffline, RoomPresentation.serverOffline])
        XCTAssertNotNil(store.room("r_collecting"))
        XCTAssertTrue(store.busy.isEmpty)
    }

    func testConclusionModeAndForeignRoom() async {
        await store.refresh()
        let saved = await store.update("r_question", conclusionBy: .members)
        XCTAssertNil(saved)
        XCTAssertEqual(store.room("r_question")?.conclusionBy, .members)
        api.actionError = .server(403)
        let refused = await store.update("r_question", name: "새 이름")
        XCTAssertEqual(refused, "다른 서버의 방, 수정 불가")
        XCTAssertEqual(store.room("r_question")?.name, "배포 순서")
    }

    func testUnavailableProfileIsNamed() async {
        store.profileName = { $0 == "beta" ? "Beta" : $0 }
        api.created = .failure(.badRequest("profile not available: beta"))
        let result = await store.create(profiles: ["alpha", "beta"], lead: "alpha")
        XCTAssertEqual(result, .failure(RoomFailure(text: "Beta 프로필 참여 불가")))
    }

    func testEmptyAllowListKeepsRoomsButNoCreation() async throws {
        api.envelope = .success(try decode(RoomsEnvelope.self, RoomFixtures.envelope(canCreate: false, seatable: [])))
        await store.refresh()
        XCTAssertTrue(store.isSupported)
        XCTAssertFalse(store.rooms.isEmpty)
        XCTAssertFalse(RoomPresentation.canPickSeveral(canCreate: store.canCreate, seatable: store.seatable))
    }

    func testCancel() async {
        await store.send("취소할 글", to: nil, cardId: nil, in: "r_none")
        let id = api.sent[0].clientId
        await store.cancel(id, in: "r_none")
        XCTAssertEqual(api.actions, ["cancel:\(id)"])
        XCTAssertEqual(store.outgoing["r_none"], [])
        XCTAssertTrue(reports.isEmpty)
        // 서버에 닿은 적 없는 글(404)도 거둔다.
        api.sendResults = [.failure(.unreachable)]
        await store.send("못 간 글", to: nil, cardId: nil, in: "r_none")
        api.actionError = .notFound
        await store.cancel(api.sent[1].clientId, in: "r_none")
        XCTAssertEqual(store.outgoing["r_none"], [])
    }

    func testCancelConflictKeepsMessageAndRereads() async {
        await store.send("이미 간 글", to: nil, cardId: nil, in: "r_none")
        api.actionError = .roomConflict("sent")
        let reads = api.detailCalls.count
        await store.cancel(api.sent[0].clientId, in: "r_none")
        XCTAssertEqual(store.outgoing["r_none"]?.count, 1)
        XCTAssertEqual(reports, ["이미 전달된 글"])
        XCTAssertEqual(api.detailCalls.count, reads + 1)
    }

    func testCardActionsCallServerAndExplainConflicts() async throws {
        let ended = try card(RoomFixtures.noConclusion)
        await store.conclude(ended, in: "r_none")
        await store.stop("r_collecting")
        await store.resolve(try XCTUnwrap(try card(RoomFixtures.uncertain).uncertain.first), retry: false, in: "r_uncertain")
        await store.approve(try XCTUnwrap(try card(RoomFixtures.approval).approval), once: true, in: "r_approval")
        XCTAssertEqual(api.actions, ["conclude:t_none", "stop:r_collecting", "discard:task-9", "approve:req-1:once"])
        api.actionError = .roomConflict("used_up")
        await store.continueDiscussion(ended, in: "r_none")
        XCTAssertEqual(reports, ["이어 하기 횟수 소진"])
        XCTAssertTrue(store.busy.isEmpty)
    }

    func testReconnectRefreshesListAndOpenRoomOnly() async {
        store.enter("r_question")
        await until("열면 읽는다") { store.details["r_question"] != nil }
        let lists = api.listCalls, reads = api.detailCalls.count
        await store.resync()
        XCTAssertEqual(api.listCalls, lists + 1)
        XCTAssertEqual(Array(api.detailCalls.dropFirst(reads)), ["r_question"])
        store.leave("r_question")
        await store.resync()
        XCTAssertEqual(api.detailCalls.count, reads + 1, "닫은 방은 다시 읽지 않는다")
    }

    func testEventRereadsOpenRoom() async throws {
        store.enter("r_question")
        await until("열면 읽는다") { store.details["r_question"] != nil }
        let reads = api.detailCalls.count
        store.apply(.roomUpdated(try decode(Room.self, RoomFixtures.entries[1].room)))
        store.apply(.roomUpdated(try decode(Room.self, RoomFixtures.entries[0].room)))
        await until("열린 방만 다시 읽는다") { api.detailCalls.count > reads }
        XCTAssertEqual(Set(api.detailCalls.dropFirst(reads)), ["r_question"])
        store.leave("r_question")
    }

    func testViewingIsReportedOnceAndEndsAfterLastScreen() async {
        store.enter("r_question")
        store.enter("r_question")  // 토론 화면이 겹친다
        await until("보는 중") { api.viewing == [true] }
        store.leave("r_question")
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(api.viewing, [true])
        store.leave("r_question")
        await until("안 봄") { api.viewing == [true, false] }
        store.enter("r_question")
        await until("다시 봄") { api.viewing == [true, false, true] }
        store.setActive(false)
        await until("앱이 뒤로 가면 안 봄") { api.viewing.last == false }
        store.leave("r_question")
    }

    func testListResponseDoesNotUndoNewerEvent() async throws {
        await store.refresh()
        var renamed = try decode(Room.self, RoomFixtures.entries[0].room)
        renamed.name = "바뀐 이름"
        api.listHook = { [store] in
            store?.apply(.roomUpdated(renamed))
            store?.apply(.roomDeleted(id: "r_none"))
        }
        await store.refresh()
        XCTAssertEqual(store.room("r_collecting")?.name, "바뀐 이름")
        XCTAssertNil(store.room("r_none"))
    }

    func testStatusEventUpdatesPermission() async {
        await store.refresh()
        XCTAssertTrue(store.canCreate)
        store.apply(.roomsStatus(RoomsStatus(available: false, reason: "offline", syncedAt: nil, canCreate: false)))
        XCTAssertFalse(store.canCreate)
        XCTAssertFalse(store.isAvailable)
        XCTAssertTrue(store.isSupported)
    }

    func testCreateRetriesWithSameId() async throws {
        let first = await store.create(profiles: ["alpha", "beta"], lead: "alpha")
        XCTAssertEqual(first, .failure(RoomFailure(text: "만들기 실패\n연결 확인 필요")))
        api.created = .success(try decode(Room.self, RoomFixtures.room("r_new", "Alpha, Beta", ago: 0)))
        let second = await store.create(profiles: ["alpha", "beta"], lead: "alpha")
        XCTAssertEqual(try? second.get().roomId, "r_new")
        XCTAssertEqual(api.createIds[0], api.createIds[1], "같은 구성은 같은 번호")
        XCTAssertEqual(store.rooms.first?.roomId, "r_new")
        _ = await store.create(profiles: ["alpha", "beta"], lead: "alpha")
        XCTAssertNotEqual(api.createIds[2], api.createIds[1], "성공한 뒤에는 새 방")
    }

    /// 답을 못 받았어도 방이 생겼을 수 있다: 다시 누르기 전에 목록을 새로 읽고, 있으면 그 방을 연다.
    func testTimedOutCreateRereadsListFirst() async throws {
        await store.refresh()
        let lists = api.listCalls
        _ = await store.create(profiles: ["default", "beta"], lead: "default")
        XCTAssertEqual(api.listCalls, lists + 1)
        api.created = .failure(.server(503))
        _ = await store.create(profiles: ["default", "beta"], lead: "default")
        XCTAssertEqual(api.listCalls, lists + 1, "서버가 거절한 것은 분명하다")

        // 다른 기기가 같은 참여자로 만든 방은 내 방이 아니다.
        func made(_ id: String) -> RoomFixtures.JSON {
            var room = RoomFixtures.room(id, "Alpha, Beta", ago: 0)
            room["members"] = Array(RoomFixtures.members.prefix(2))
            return room
        }
        api.created = .failure(.unreachable)
        api.envelope = .success(try decode(RoomsEnvelope.self, RoomFixtures.envelope(rooms: [made("r_other")])))
        let other = await store.create(profiles: ["default", "beta"], lead: "default")
        XCTAssertNil(try? other.get())
        // 서버가 번호에서 만든 id로만 찾는다.
        let hash = SHA256.hash(data: Data(try XCTUnwrap(api.createIds.last).utf8)).map { String(format: "%02x", $0) }.joined()
        let mine = "app-\(hash.prefix(40))"
        api.envelope = .success(try decode(RoomsEnvelope.self, RoomFixtures.envelope(rooms: [made("r_other"), made(mine)])))
        let result = await store.create(profiles: ["default", "beta"], lead: "default")
        XCTAssertEqual(try? result.get().roomId, mine)
    }

    func testTimedOutAddRereadsRoom() async throws {
        await store.refresh()
        await store.reload("r_question")
        api.actionError = .unreachable
        let reads = api.detailCalls.count
        let problem = await store.update("r_question", addProfiles: ["delta"])
        XCTAssertEqual(problem, "저장 실패\n연결 확인 필요")
        XCTAssertEqual(api.detailCalls.count, reads + 1)
        var room = RoomFixtures.room("r_question", "배포 순서")
        room["members"] = RoomFixtures.members + [["member_id": "m_d", "profile": "delta", "handle": "delta", "name": "Delta", "is_lead": false, "remote": false]]
        api.details["r_question"]?.room = try decode(Room.self, room)
        let done = await store.update("r_question", addProfiles: ["delta"])
        XCTAssertNil(done, "실제로는 앉았다")
        XCTAssertEqual(store.room("r_question")?.members.count, 4)
    }

    func testUpdateKeepsStatusAndExplainsConflict() async {
        await store.refresh()
        let problem = await store.update("r_question", name: "새 이름")
        XCTAssertNil(problem)
        XCTAssertEqual(store.room("r_question")?.name, "새 이름")
        XCTAssertEqual(store.rooms.first { $0.roomId == "r_question" }?.status?.state, .question)
        api.actionError = .roomConflict("running")
        let refused = await store.update("r_question", leadMemberId: "m_b")
        XCTAssertEqual(refused, "진행 중에는 바꿀 수 없음")
    }

    func testDeleteClearsEverything() async {
        await store.refresh()
        var deleted: [String] = []
        store.onDeleted = { deleted.append($0) }
        store.drafts = ["r_none": RoomDraft(text: "적던 글"), "r_none/t_none": RoomDraft(text: "적던 답"), "r_nothing": RoomDraft(text: "다른 방")]
        let problem = await store.delete("r_none")
        XCTAssertNil(problem)
        XCTAssertNil(store.room("r_none"))
        XCTAssertEqual(Array(store.drafts.keys), ["r_nothing"])
        XCTAssertEqual(deleted, ["r_none"])
    }

    func testScrollAnchorsLiveWhileScreenIsInPath() {
        store.scrollAnchors = ["r": "t1", "r/t1": "o3", "other": "t9"]
        store.keepScrollAnchors(for: [.room("r"), .roomDiscussion(roomId: "r", cardId: "t1")])
        XCTAssertEqual(store.scrollAnchors, ["r": "t1", "r/t1": "o3"])
        store.keepScrollAnchors(for: [])
        XCTAssertTrue(store.scrollAnchors.isEmpty)
    }

    func testFailedFirstLoadCanBeRetried() async {
        let saved = api.details["r_none"]
        api.detailError = .unreachable
        await store.reload("r_none")
        XCTAssertTrue(store.failedLoads.contains("r_none"))
        api.detailError = nil
        api.details["r_none"] = saved
        await store.reload("r_none")
        XCTAssertFalse(store.failedLoads.contains("r_none"))
        api.detailError = .unreachable
        await store.reload("r_none")
        XCTAssertEqual(store.details["r_none"]?.stale, true, "받아 둔 내용은 남기고 늦었다고 알린다")
    }
}

// MARK: - 목록과 이동

@MainActor
final class RoomNavigationTests: XCTestCase {
    typealias F = ConversationProfileFilter

    private func chat(_ id: String, ago: TimeInterval, profile: String? = nil) -> Conversation {
        Conversation(chatId: id, title: id, summary: nil, createdAt: RoomFixtures.iso(ago), lastActiveAt: RoomFixtures.iso(ago),
                     archived: 0, lastMessage: nil, profile: profile)
    }
    private func room(_ id: String, ago: TimeInterval) throws -> Room { try decode(Room.self, RoomFixtures.room(id, id, ago: ago)) }

    func testMergeByTimeKeepsChatOrder() throws {
        let chats = [chat("a", ago: 10), chat("b", ago: 100), chat("c", ago: 50)]  // 서버 순서는 건드리지 않는다
        let rooms = [try room("old", ago: 500), try room("new", ago: 1), try room("mid", ago: 60)]
        XCTAssertEqual(RoomListMerge.entries(chats, rooms: rooms).map(\.id), ["room:new", "chat:a", "room:mid", "chat:b", "chat:c", "room:old"])
        XCTAssertEqual(RoomListMerge.entries([], rooms: []).count, 0)
    }

    func testRoomChipAndFilter() throws {
        let chats = [chat("a", ago: 1), chat("b", ago: 2, profile: "beta")]
        XCTAssertEqual(F.chips(chats, profiles: [], roomCount: 2).map(\.title), ["전체", "단체방", "기본", "beta"])
        XCTAssertEqual(F.chips(chats, profiles: [], roomCount: 2).map(\.count), [4, 2, 1, 1])
        XCTAssertFalse(F.chips(chats, profiles: []).contains { $0.selection == .rooms }, "단체방이 없으면 칩도 없다")
        XCTAssertEqual(F.chips([chat("a", ago: 1)], profiles: [], roomCount: 1).map(\.title), ["전체", "단체방", "기본"])
        XCTAssertEqual(F.Selection(raw: "rooms"), .rooms)
        XCTAssertEqual(F.Selection.rooms.raw, "rooms")
        XCTAssertEqual(F.resolve("rooms", chips: F.chips(chats, profiles: [])), .all, "단체방이 사라지면 전체로")
        XCTAssertTrue(F.apply(chats, .rooms).isEmpty)
        let rooms = [try room("r", ago: 1)]
        XCTAssertEqual(RoomListMerge.visible(rooms, filter: .all).count, 1)
        XCTAssertEqual(RoomListMerge.visible(rooms, filter: .rooms).count, 1)
        XCTAssertTrue(RoomListMerge.visible(rooms, filter: .defaultProfile).isEmpty)
        XCTAssertEqual(F.selectionAfterUserStarted("rooms", profile: nil), "all")
    }

    func testPushOpensRoomAndCard() {
        XCTAssertEqual(PushRoute(userInfo: ["kind": "room", "room_id": "r_1", "card_id": "t_1"]), .room(id: "r_1", cardId: "t_1"))
        XCTAssertEqual(PushRoute(userInfo: ["kind": "room", "room_id": "r_1"]), .room(id: "r_1", cardId: nil))
        XCTAssertNil(PushRoute(userInfo: ["kind": "room", "room_id": " "]))
        XCTAssertNil(PushRoute(userInfo: ["room_id": "r_1"]), "단체방 알림이 아니다")
        let nav = AppNavigation(tab: .home)
        PushRoute.room(id: "r_1", cardId: "t_1").apply(to: nav)
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [.room("r_1")])
        let first = nav.roomCardRequest
        XCTAssertEqual(first?.cardId, "t_1")
        PushRoute.room(id: "r_1", cardId: "t_1").apply(to: nav)
        XCTAssertNotEqual(nav.roomCardRequest, first, "같은 알림을 다시 눌러도 그 카드로 간다")
    }

    func testCardRequestEndsWhenRoomLeavesPath() {
        let nav = AppNavigation()
        nav.openRoom("r", cardId: "t")
        nav.openRoomDiscussion("r", cardId: "t")
        XCTAssertNotNil(nav.roomCardRequest, "방이 경로에 있는 동안은 남는다")
        nav.chatPath = []
        XCTAssertNil(nav.roomCardRequest)
        nav.chatPath = [.room("r")]
        XCTAssertNil(nav.roomCardRequest, "목록에서 다시 열면 최근 카드부터")
    }

    func testShownCardEndsRequest() {
        let nav = AppNavigation()
        nav.openRoom("r", cardId: "t")
        nav.roomCardShown("other")
        XCTAssertNotNil(nav.roomCardRequest)
        nav.roomCardShown("t")
        XCTAssertNil(nav.roomCardRequest)
    }

    func testDiscussionPath() {
        let nav = AppNavigation()
        nav.openRoom("r")
        nav.openRoomDiscussion("r", cardId: "t")
        nav.openRoomDiscussion("r", cardId: "t")
        XCTAssertEqual(nav.chatPath, [.room("r"), .roomDiscussion(roomId: "r", cardId: "t")])
        XCTAssertTrue(ChatSplitPath.isSelected(.room("r"), in: nav.chatPath))
        XCTAssertFalse(ChatSplitPath.isSelected(.room("other"), in: nav.chatPath))
        XCTAssertFalse(ChatSplitPath.isSelected(.chat("r"), in: nav.chatPath))
        // 같은 경로를 배치마다 다르게 그린다: Duo 가로만 결론 카드를 옆에 세운다.
        XCTAssertEqual(ChatSplitPath.dockedDiscussion(nav.chatPath, mode: .docked)?.cardId, "t")
        for mode in [ChatLayoutMode.single, .overlay, .split] { XCTAssertNil(ChatSplitPath.dockedDiscussion(nav.chatPath, mode: mode)) }
        nav.isSplit = true
        nav.isSplit = false
        XCTAssertEqual(nav.chatPath.count, 2, "배치가 바뀌어도 토론이 열려 있다")
        nav.closeRoomDiscussion()
        nav.closeRoomDiscussion()
        XCTAssertEqual(nav.chatPath, [.room("r")])
        XCTAssertNil(ChatSplitPath.dockedDiscussion(nav.chatPath, mode: .docked))
    }

    func testRemovedRoomLeavesPath() {
        let nav = AppNavigation()
        nav.openRoom("r")
        nav.openRoomDiscussion("r", cardId: "t")
        nav.roomRemoved("other")
        XCTAssertEqual(nav.chatPath.count, 2)
        nav.roomRemoved("r")
        XCTAssertTrue(nav.chatPath.isEmpty)
        XCTAssertEqual(nav.tab, .chat)
    }

    func testRoomRoutesAreNotChatScreens() {
        XCTAssertNil(ChatScreen(.room("r")))
        XCTAssertNil(ChatRoute.room("r").chatId)
        XCTAssertEqual(ChatRoute.roomDiscussion(roomId: "r", cardId: "t").roomId, "r")
        XCTAssertNil(ChatRoute.chat("c").roomId)
    }

    func testStoreForwardsRoomEvents() {
        let store = ChatStore(api: FakeAPI())
        var events: [ServerEvent] = []
        store.onRoomEvent = { events.append($0) }
        store.apply(.roomDeleted(id: "r"))
        XCTAssertEqual(events, [.roomDeleted(id: "r")])
    }
}

// MARK: - 알림이 가리킨 카드로 옮기기

@MainActor
final class RoomScrollTests: XCTestCase {
    @Observable @MainActor
    final class Model {
        var ids = ["a", "b", "c", "d", "e"]
        var requested: String?
        var shown: [String] = []
    }

    private struct Screen: View {
        let model: Model
        var body: some View {
            RoomScroll(key: "r", ids: model.ids, start: model.ids.last, requested: model.requested,
                       onRequestShown: { model.shown.append($0); model.requested = nil }) {
                ForEach(model.ids, id: \.self) { Text($0).frame(height: 700).id($0) }
            }
        }
    }

    private var window: UIWindow!

    private func show(_ model: Model, _ store: RoomStore) throws {
        // 장면에 붙은 창이라야 바뀐 내용이 다시 놓인다.
        window = UIWindow(windowScene: try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene))
        window.frame = CGRect(x: 0, y: 0, width: 400, height: 800)
        window.rootViewController = UIHostingController(rootView: Screen(model: model).environment(store))
        window.isHidden = false
        window.layoutIfNeeded()
    }

    override func tearDown() async throws { window = nil }

    /// 그 줄이 맨 위에 올 때까지 기다린다(기기가 바쁘면 늦다).
    private func settle(at index: Int) async {
        for _ in 0..<100 where topIndex != index { try? await Task.sleep(for: .milliseconds(50)) }
        try? await Task.sleep(for: .milliseconds(300))
    }

    /// 맨 위에 온 줄의 차례(줄 700 + 사이 28).
    private var topIndex: Int? {
        func find(_ view: UIView) -> UIScrollView? { view as? UIScrollView ?? view.subviews.lazy.compactMap(find).first }
        return find(window).map { Int((($0.contentOffset.y + $0.adjustedContentInset.top) / 728).rounded()) }
    }

    func testRequestWinsOverSavedPlaceUntilShown() async throws {
        let store = RoomStore(api: try FakeRoomsAPI()), model = Model()
        store.scrollAnchors["r"] = "d"
        model.requested = "b"
        try show(model, store)
        await settle(at: 1)
        XCTAssertEqual(topIndex, 1)
        XCTAssertEqual(model.shown, ["b"])
        XCTAssertEqual(store.scrollAnchors["r"], "b", "배치가 바뀌어도 그 카드에서 이어진다")
        // 배치가 바뀌어 새로 만들어진 화면: 요청은 끝났고 보던 자리로 연다.
        store.scrollAnchors["r"] = "c"
        try show(model, store)
        await settle(at: 2)
        XCTAssertEqual(topIndex, 2)
        XCTAssertEqual(model.shown, ["b"])
    }

    func testRequestForLateCard() async throws {
        let store = RoomStore(api: try FakeRoomsAPI()), model = Model()
        model.ids = ["a", "b", "c"]
        try show(model, store)
        await settle(at: 2)
        XCTAssertEqual(topIndex, 2)
        model.ids = ["a", "late", "b", "c", "d"]
        model.requested = "late"
        await settle(at: 1)
        XCTAssertEqual(topIndex, 1, "나중에 읽힌 카드로 옮긴다")
        XCTAssertEqual(model.shown, ["late"])
    }
}

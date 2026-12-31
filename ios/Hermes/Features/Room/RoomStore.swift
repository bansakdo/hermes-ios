// 구현 목적: 단체방 목록·열린 방의 카드·보내는 중인 글을 들고 서버와 맞춘다. 옛 플러그인(/rooms 404)이면 아무것도 보이지 않는다.
// 디자인 패턴: 카드 상태는 서버가 정하고 앱은 WS 알림마다 열린 방을 다시 읽는다. 보내기는 앱 번호(client_id)를 먼저 정해
// 실패해도 같은 번호·같은 내용으로 다시 보낸다.
import CryptoKit
import Foundation
import Observation

/// 아직 서버 카드에 나타나지 않은 내 글.
struct RoomOutgoing: Identifiable, Equatable {
    enum State: Equatable {
        case sending, failed
        /// 서버가 받아 줄에 넣었다.
        case accepted(RoomPending)
    }
    let clientId: String
    let text: String
    let to: String?
    let cardId: String?
    var state: State = .sending
    /// 서버가 거절한 글인데 취소의 답을 못 받았다. 다시 보내기 전에 이 번호부터 거둔다.
    var withdrawFirst = false
    var id: String { clientId }
}

struct RoomFailure: Error, Equatable {
    let text: String
}

enum RoomScrollKey {
    static func key(_ route: ChatRoute) -> String? {
        switch route {
        case .room(let id): id
        case .roomDiscussion(let id, let cardId): "\(id)/\(cardId)"
        default: nil
        }
    }
}

@Observable @MainActor
final class RoomStore {
    private(set) var rooms: [Room] = []
    private(set) var details: [String: RoomDetail] = [:]
    private(set) var outgoing: [String: [RoomOutgoing]] = [:]
    /// 서버에 단체방이 있는지. 첫 응답 전·옛 플러그인·지원하지 않는 Hermes면 false이고, 그동안 화면에 단체방이 없다.
    private(set) var isSupported = false
    private(set) var isAvailable = false
    private(set) var canCreate = false
    private(set) var seatable: [String] = []
    private(set) var maxMembers = 6
    /// 응답을 기다리는 동작(카드·작업 번호). 같은 버튼을 두 번 누르지 못하게 한다.
    private(set) var busy: Set<String> = []
    /// 입력창(RoomScrollKey)마다의 초안.
    var drafts: [String: RoomDraft] = [:]
    /// 받아 둔 내용 없이 읽기에 실패한 방.
    private(set) var failedLoads: Set<String> = []
    /// 화면(RoomScrollKey)마다 보던 자리(맨 위에 보이는 줄의 id). 배치가 바뀌어 화면을 새로 만들 때 쓴다. 바뀌어도 다시 그리지 않는다.
    @ObservationIgnored var scrollAnchors: [String: String] = [:]

    @ObservationIgnored var onReport: ((String) -> Void)?
    /// 프로필 이름을 화면 이름으로 바꾼다(실패 문구).
    @ObservationIgnored var profileName: (String) -> String = { $0 }
    @ObservationIgnored var onDeleted: ((String) -> Void)?

    static let viewingInterval: Duration = .seconds(30)
    /// 열린 방 읽기가 실패하면 이만큼씩 기다렸다 다시 읽는다(마지막 값은 되풀이).
    static let retryDelays: [Duration] = [.seconds(2), .seconds(5), .seconds(15), .seconds(30)]

    @ObservationIgnored private let api: RoomsAPI
    @ObservationIgnored private var openCounts: [String: Int] = [:]
    @ObservationIgnored private var viewingTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var active = true
    @ObservationIgnored private var loading: Set<String> = []
    @ObservationIgnored private var reloadAgain: Set<String> = []
    /// 거둔 것이 확인된 거절된 글의 번호.
    @ObservationIgnored private var withdrawn: Set<String> = []
    @ObservationIgnored private let retryDelays: [Duration]
    @ObservationIgnored private var retryTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var retryCounts: [String: Int] = [:]
    /// 목록을 받는 동안 WS로 바뀐 방: 늦게 온 목록이 새 값을 덮지 않게 한다.
    @ObservationIgnored private var touchedWhileRefreshing: Set<String> = []
    @ObservationIgnored private var refreshes = 0
    /// 만들기가 실패해도 같은 구성이면 같은 번호로 다시 보낸다(방이 둘 생기지 않게).
    @ObservationIgnored private var creating: (key: [String], clientId: String)?

    init(api: RoomsAPI, retryDelays: [Duration] = RoomStore.retryDelays) {
        self.api = api
        self.retryDelays = retryDelays
    }

    func room(_ id: String) -> Room? { details[id]?.room ?? rooms.first { $0.roomId == id } }

    // MARK: - 읽기

    func refresh() async {
        refreshes += 1
        defer {
            refreshes -= 1
            if refreshes == 0 { touchedWhileRefreshing = [] }
        }
        do {
            let env = try await api.rooms()
            isSupported = env.reason != "unsupported"
            isAvailable = env.available
            canCreate = env.canCreate
            seatable = env.seatable
            maxMembers = env.maxMembers
            let kept = rooms.filter { touchedWhileRefreshing.contains($0.roomId) }
            rooms = Self.ordered(isSupported ? kept + env.rooms.filter { !touchedWhileRefreshing.contains($0.roomId) } : [])
        } catch APIError.notFound {
            isSupported = false
            rooms = []
            details = [:]
        } catch {
            return  // 연결 문제는 채팅 화면의 연결 띠가 알린다. 받아 둔 목록은 그대로 둔다.
        }
    }

    /// 다시 연결됐거나 앱이 앞으로 왔다: 목록과 열린 방을 새로 읽는다.
    func resync() async {
        await refresh()
        for id in openCounts.keys.sorted() { await reload(id) }
    }

    /// 방 하나를 다시 읽는다. 읽는 중에 또 부르면 끝난 뒤 한 번 더 읽어, 늦은 응답이 새 상태를 덮지 않는다.
    func reload(_ id: String) async {
        guard !loading.contains(id) else {
            reloadAgain.insert(id)
            return
        }
        loading.insert(id)
        defer { loading.remove(id) }
        repeat {
            reloadAgain.remove(id)
            do {
                let detail = hidingWithdrawn(try await api.room(id: id), in: id)
                details[id] = detail
                failedLoads.remove(id)
                stopRetrying(id)
                dropArrived(id, detail)
            } catch APIError.notFound {
                if isSupported { removeLocally(id) }
            } catch is CancellationError {
            } catch {
                if details[id] == nil { failedLoads.insert(id) } else { details[id]?.stale = true }
                retryLater(id)
            }
        } while reloadAgain.contains(id)
    }

    /// 다음 알림이 올 때까지 늦은 내용에 머물지 않게, 보고 있는 방만 간격을 늘려 가며 다시 읽는다.
    private func retryLater(_ id: String) {
        guard active, openCounts[id] != nil else { return }
        let count = retryCounts[id] ?? 0
        let delay = retryDelays[min(count, retryDelays.count - 1)]
        retryCounts[id] = count + 1
        retryTasks[id]?.cancel()
        retryTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self else { return }
            retryTasks[id] = nil  // 읽기에 성공해도 이 작업 스스로를 취소하지 않게 먼저 뺀다
            await reload(id)
        }
    }

    private func stopRetrying(_ id: String) {
        retryTasks.removeValue(forKey: id)?.cancel()
        retryCounts[id] = nil
    }

    func apply(_ event: ServerEvent) {
        switch event {
        case .roomUpdated(let room):
            isSupported = true
            if refreshes > 0 { touchedWhileRefreshing.insert(room.roomId) }
            upsert(room)
            if openCounts[room.roomId] != nil { Task { await reload(room.roomId) } }
        case .roomDeleted(let id):
            if refreshes > 0 { touchedWhileRefreshing.insert(id) }
            removeLocally(id)
        case .roomsStatus(let status):
            isSupported = status.reason != "unsupported"
            isAvailable = status.available
            canCreate = status.canCreate
            Task { await resync() }  // 앉을 수 있는 프로필과 방 목록은 이 알림에 없다
        default:
            break
        }
    }

    // MARK: - 보고 있음

    /// 방 화면(과 그 토론 화면)이 나타났다. 여러 화면이 겹쳐도 마지막 하나가 사라질 때까지 보는 중이다.
    func enter(_ id: String) {
        openCounts[id, default: 0] += 1
        if openCounts[id] == 1 {
            startViewing(id)
            Task { await reload(id) }
        }
    }

    func leave(_ id: String) {
        guard let count = openCounts[id] else { return }
        openCounts[id] = count > 1 ? count - 1 : nil
        if count == 1 {
            viewingTasks[id]?.cancel()
            stopRetrying(id)
        }
    }

    /// 앱이 앞에 있을 때만 보는 중으로 알린다(뒤로 가면 알림이 와야 한다).
    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        for id in openCounts.keys {
            if value {
                startViewing(id)
            } else {
                viewingTasks[id]?.cancel()
                stopRetrying(id)  // 앞으로 오면 resync가 다시 읽는다
            }
        }
    }

    private func startViewing(_ id: String) {
        guard active else { return }
        let previous = viewingTasks[id]
        previous?.cancel()
        viewingTasks[id] = Task { [api] in
            await previous?.value  // 앞 화면의 `안 봄`이 새 `봄`보다 늦게 닿지 않게
            while !Task.isCancelled {
                try? await api.setRoomViewing(roomId: id, viewing: true)
                try? await Task.sleep(for: Self.viewingInterval)
            }
            // 취소된 작업 안의 요청은 바로 끊기므로 따로 보낸다.
            await Task.detached { try? await api.setRoomViewing(roomId: id, viewing: false) }.value
        }
    }

    /// 경로에서 빠진 화면의 자리는 버린다: 다시 열면 최근 카드부터 보인다.
    func keepScrollAnchors(for path: [ChatRoute]) {
        let open = Set(path.compactMap(RoomScrollKey.key))
        scrollAnchors = scrollAnchors.filter { open.contains($0.key) }
    }

    // MARK: - 보내기

    func send(_ text: String, to: String?, cardId: String?, in roomId: String) async {
        let message = RoomOutgoing(clientId: UUID().uuidString.lowercased(), text: text, to: to, cardId: cardId)
        outgoing[roomId, default: []].append(message)
        await deliver(message, in: roomId)
    }

    /// 전송 실패한 글을 같은 번호·같은 내용으로 다시 보낸다.
    func retry(_ clientId: String, in roomId: String) async {
        guard let message = outgoing[roomId]?.first(where: { $0.clientId == clientId }), message.state == .failed else { return }
        if message.withdrawFirst { return await withdrawAndSend(message, in: roomId) }
        setOutgoing(clientId, in: roomId, .sending)
        await deliver(message, in: roomId)
    }

    /// 서버가 거절한 글을 거두고 새 번호로 다시 보낸다(거절된 번호로는 다시 갈 수 없다).
    func resend(_ refused: RoomPending, cardId: String?, in roomId: String) async {
        await withdrawAndSend(RoomOutgoing(clientId: refused.clientId, text: refused.text, to: refused.to, cardId: cardId,
                                           state: .failed, withdrawFirst: true), in: roomId)
    }

    /// 거둔 것이 확인된 뒤에만, 번호마다 한 번만 새 글을 만든다: 서버는 거듭된 취소에도 성공으로 답한다.
    private func withdrawAndSend(_ old: RoomOutgoing, in roomId: String) async {
        guard !withdrawn.contains(old.clientId) else { return }
        let message = RoomOutgoing(clientId: UUID().uuidString.lowercased(), text: old.text, to: old.to, cardId: old.cardId)
        await perform(old.clientId, in: roomId, conflict: "이미 전달된 글") {
            do {
                try await self.api.cancelRoomMessage(roomId: roomId, clientId: old.clientId)
            } catch APIError.notFound {
            } catch APIError.roomConflict(let code) {
                throw APIError.roomConflict(code)
            } catch {  // 취소가 닿았는지 모른다: 다음 읽기에 줄이 사라져도 글은 남긴다
                self.replaceOutgoing(old.clientId, with: old, in: roomId)
                throw error
            }
            self.withdrawn.insert(old.clientId)
            self.replaceOutgoing(old.clientId, with: message, in: roomId)
        }
        if withdrawn.contains(old.clientId) { await deliver(message, in: roomId) }
    }

    private func replaceOutgoing(_ clientId: String, with message: RoomOutgoing, in roomId: String) {
        if let i = outgoing[roomId]?.firstIndex(where: { $0.clientId == clientId }) {
            outgoing[roomId]?[i] = message
        } else {
            outgoing[roomId, default: []].append(message)
        }
        if let detail = details[roomId] { details[roomId] = hidingWithdrawn(detail, in: roomId) }
    }

    /// 거뒀거나 앱이 대신 들고 있는 거절된 글을 카드에서 뺀다. 질문이 그 글이면 카드도 없다.
    private func hidingWithdrawn(_ detail: RoomDetail, in roomId: String) -> RoomDetail {
        let hidden = withdrawn.union((outgoing[roomId] ?? []).filter(\.withdrawFirst).map(\.clientId))
        guard !hidden.isEmpty else { return detail }
        var detail = detail
        detail.cards.removeAll { $0.questionPending.map { hidden.contains($0.clientId) } ?? false }
        for i in detail.cards.indices { detail.cards[i].pending.removeAll { hidden.contains($0.clientId) } }
        return detail
    }

    /// renewed: 이미 새 번호로 바꿔 보내는 글.
    private func deliver(_ message: RoomOutgoing, renewed: Bool = false, in roomId: String) async {
        do {
            let pending = try await api.sendRoomMessage(roomId: roomId, clientId: message.clientId, text: message.text,
                                                        to: message.to, cardId: message.cardId)
            setOutgoing(message.clientId, in: roomId, .accepted(pending))
            await reload(roomId)
        } catch APIError.roomConflict("cancelled") where !renewed {  // 취소는 닿았는데 그 답을 못 받았던 글: 새 번호로 보낸다
            let fresh = RoomOutgoing(clientId: UUID().uuidString.lowercased(), text: message.text, to: message.to, cardId: message.cardId)
            guard let i = outgoing[roomId]?.firstIndex(where: { $0.clientId == message.clientId }) else { return }
            outgoing[roomId]?[i] = fresh
            await deliver(fresh, renewed: true, in: roomId)
        } catch {
            setOutgoing(message.clientId, in: roomId, .failed)
            if case APIError.notFound = error { await reload(roomId) }  // 방이나 카드가 없어졌다
        }
    }

    /// 아직 전달되지 않은 글을 거둔다. 앱에서 보내다 실패한 글도 서버에 닿았을 수 있어 서버에 먼저 묻는다.
    func cancel(_ clientId: String, in roomId: String) async {
        await perform(clientId, in: roomId, conflict: "이미 전달된 글") {
            do {
                try await self.api.cancelRoomMessage(roomId: roomId, clientId: clientId)
            } catch APIError.notFound {}  // 서버에 닿지 않았던 글
            self.outgoing[roomId]?.removeAll { $0.clientId == clientId }
        }
    }

    private func setOutgoing(_ clientId: String, in roomId: String, _ state: RoomOutgoing.State) {
        guard let i = outgoing[roomId]?.firstIndex(where: { $0.clientId == clientId }) else { return }
        outgoing[roomId]?[i].state = state
    }

    /// 서버 카드에 나타난 글은 카드 쪽 것만 보인다.
    private func dropArrived(_ roomId: String, _ detail: RoomDetail) {
        let ids = Set(detail.cards.flatMap { card in
            [card.question.clientId].compactMap { $0 } + card.replies.compactMap(\.clientId) + card.pending.map(\.clientId)
        })
        outgoing[roomId]?.removeAll { ids.contains($0.clientId) }
    }

    // MARK: - 카드 동작

    func conclude(_ card: RoomCard, in roomId: String) async {
        await perform(card.cardId, in: roomId) { try await self.api.concludeRoomCard(roomId: roomId, cardId: card.cardId) }
    }

    func continueDiscussion(_ card: RoomCard, in roomId: String) async {
        await perform(card.cardId, in: roomId) { try await self.api.continueRoomCard(roomId: roomId, cardId: card.cardId) }
    }

    func stop(_ roomId: String) async {
        await perform(roomId, in: roomId) { try await self.api.stopRoom(id: roomId) }
    }

    func resolve(_ task: RoomCard.UncertainTask, retry: Bool, in roomId: String) async {
        await perform(task.id, in: roomId) { try await self.api.resolveRoomTask(roomId: roomId, task: task, retry: retry) }
    }

    func approve(_ approval: RoomCard.Approval, once: Bool, in roomId: String) async {
        await perform(approval.requestId, in: roomId) {
            try await self.api.approveRoomCommand(roomId: roomId, approval: approval, choice: once ? "once" : "deny")
        }
    }

    /// 동작 하나를 보내고 결과와 상관없이 방을 다시 읽는다(거절됐으면 버튼이 사라진 새 상태가 보인다).
    private func perform(_ key: String, in roomId: String, conflict: String? = nil, _ call: () async throws -> Void) async {
        guard busy.insert(key).inserted else { return }
        do {
            try await call()
        } catch is CancellationError {
        } catch {
            if let conflict, case APIError.roomConflict = error { onReport?(conflict) }
            else { onReport?(RoomPresentation.actionFailureText(error)) }
        }
        await reload(roomId)
        busy.remove(key)
    }

    // MARK: - 방 만들기·고치기

    func create(profiles: [String], lead: String) async -> Result<Room, RoomFailure> {
        let key = [lead] + profiles
        if creating?.key != key { creating = (key, UUID().uuidString.lowercased()) }
        guard let clientId = creating?.clientId else { return .failure(RoomFailure(text: RoomPresentation.sendFailed)) }
        do {
            let room = try await api.createRoom(clientId: clientId, profiles: profiles, lead: lead, name: nil)
            creating = nil
            upsert(room)
            return .success(room)
        } catch {
            if case APIError.unreachable = error {  // 답만 못 받았을 수 있다: 다시 누르기 전에 목록에서 그 방을 찾는다
                await refresh()
                // 대장까지 정해진 방만: 만들다 만 방이면 같은 번호로 다시 눌러 마저 만든다.
                if let made = room(Self.createdRoomId(clientId)), made.lead?.profile == lead {
                    creating = nil
                    return .success(made)
                }
            }
            return .failure(RoomFailure(text: RoomPresentation.createFailureText(error, name: profileName)))
        }
    }

    /// 서버가 만들기 번호에서 정하는 방 id(plugin/hermes_app/room_relay.py의 create_room).
    static func createdRoomId(_ clientId: String) -> String {
        "app-" + String(SHA256.hash(data: Data(clientId.utf8)).map { String(format: "%02x", $0) }.joined().prefix(40))
    }

    /// 실패하면 화면에 보일 문구, 성공이면 nil.
    func update(_ roomId: String, name: String? = nil, leadMemberId: String? = nil, addProfiles: [String]? = nil,
                conclusionBy: RoomConclusionBy? = nil) async -> String? {
        do {
            upsert(try await api.updateRoom(id: roomId, name: name, leadMemberId: leadMemberId, addProfiles: addProfiles,
                                            conclusionBy: conclusionBy))
            return nil
        } catch {
            if case APIError.notFound = error { await reload(roomId) }
            if case APIError.unreachable = error, let addProfiles {  // 답만 못 받았을 수 있다: 이미 앉았는지 본다
                await refresh()
                await reload(roomId)
                if Set(addProfiles).isSubset(of: (room(roomId)?.members ?? []).compactMap(\.profile)) { return nil }
            }
            return RoomPresentation.saveFailureText(error, name: profileName)
        }
    }

    func delete(_ roomId: String) async -> String? {
        do {
            try await api.deleteRoom(id: roomId)
        } catch APIError.notFound {  // 다른 기기가 먼저 없앴다
        } catch {
            return RoomPresentation.saveFailureText(error)
        }
        removeLocally(roomId)
        return nil
    }

    private func upsert(_ room: Room) {
        var room = room
        let old = rooms.first { $0.roomId == room.roomId }
        room.status = room.status ?? old?.status  // 만들기·고치기 응답에는 상태가 없다
        rooms = Self.ordered([room] + rooms.filter { $0.roomId != room.roomId })
        details[room.roomId]?.room = room
    }

    private func removeLocally(_ id: String) {
        rooms.removeAll { $0.roomId == id }
        details[id] = nil
        outgoing[id] = nil
        drafts = drafts.filter { $0.key != id && !$0.key.hasPrefix("\(id)/") }
        failedLoads.remove(id)
        stopRetrying(id)
        onDeleted?(id)
    }

    /// 최근에 바뀐 방부터.
    private static func ordered(_ list: [Room]) -> [Room] {
        list.sorted { (RoomListMerge.date($0.updatedAt), $0.roomId) > (RoomListMerge.date($1.updatedAt), $1.roomId) }
    }
}

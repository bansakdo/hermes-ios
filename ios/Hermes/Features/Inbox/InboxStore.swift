// 구현 목적: 인박스 항목·안 읽음 수·승인/질문 프롬프트 상태를 들고, WS 이벤트와 REST 결과를 한곳에서 합친다.
// 디자인 패턴: 프롬프트는 id로 한 번만 보관(prompts)하고 항목의 prompt는 그 값으로 맞춘다. 같은 id는 교체한다.
import Foundation
import Observation

@Observable @MainActor
final class InboxStore {
    private(set) var items: [InboxItem] = []
    private(set) var unread = 0
    /// 목록을 한 번이라도 성공적으로 받았으면 true.
    private(set) var loaded = false
    /// 마지막 refresh가 실패했고 아직 한 번도 받은 적이 없으면 true.
    private(set) var loadFailed = false
    /// 마지막 refresh가 서버 목록으로 안 읽은 수를 맞췄는지(실패·취소·낡은 결과면 false). 앱 아이콘 배지는 이때만 맞춘다.
    @ObservationIgnored private(set) var lastRefreshSucceeded = false
    /// 열린 것·닫힌 것 모두. 항목과 이벤트로 채운다.
    private(set) var prompts: [String: Prompt] = [:]
    /// 응답 전송이 실패한 프롬프트(id → 카드 아래 문구). 다음 시도 때 지운다.
    private(set) var answerErrors: [String: String] = [:]
    /// 후속 대화를 만들지 못한 항목(id → 상세 화면 문구). 다음 시도 때 지운다.
    private(set) var followupErrors: [String: String] = [:]

    /// 읽음·삭제 뒤 잠깐 보이는 안내(편지함 아래 띠). 3초 뒤 지운다.
    private(set) var notice: InboxNotice?
    /// 안내를 띄울 때마다 오른다. 같은 문구가 연달아 와도 띠의 3초 타이머를 새로 건다.
    private(set) var noticeSeq = 0
    /// 읽음·삭제를 바꿀 때마다 오른다. 그 전에 시작한 refresh의 (낡은) 결과는 버린다.
    @ObservationIgnored private var mutationGeneration = 0

    static let answerFailedText = "응답 전송 실패 · 다시 시도 필요"
    static let followupFailedText = "대화 생성 실패 · 다시 시도 필요"
    static let deleteFailedText = "삭제 실패 · 연결 확인 필요"
    static let changeFailedText = "변경 실패 · 연결 확인 필요"
    static func skippedText(_ count: Int) -> String { "확인 필요 항목 \(count)개 제외" }
    /// 서버가 한 번에 받는 최대 id 수.
    static let batchLimit = 500

    @ObservationIgnored private let api: HermesAPI

    init(api: HermesAPI) { self.api = api }

    /// 서버 상태로 통째로 바꾼다. 실패하면 그대로 둔다. 취소는 실패가 아니라 아무것도 바꾸지 않는다.
    func refresh() async {
        let env: InboxEnvelope
        let generation = mutationGeneration
        lastRefreshSucceeded = false
        do { env = try await api.inbox(unreadOnly: false) } catch is CancellationError {
            return
        } catch {
            if !loaded { loadFailed = true }
            return
        }
        // 기다리는 사이 읽음·삭제가 바뀌었으면 이 목록은 그 전 상태라 버린다(지운 항목이 되살아나지 않게).
        if loaded, generation != mutationGeneration { return }
        lastRefreshSucceeded = true
        loaded = true
        loadFailed = false
        items = env.items
        unread = env.unread
        for item in env.items { if let p = item.prompt { prompts[p.id] = p } }
    }

    func apply(_ event: ServerEvent) {
        switch event {
        case .inboxCreated(let item):
            let isNew = !items.contains { $0.id == item.id }
            items.removeAll { $0.id == item.id }
            items.insert(item, at: 0)
            if let p = item.prompt { prompts[p.id] = p }
            if isNew, item.readAt == nil { unread += 1 }
        case .inboxRead(let ids, let readAt, let count):
            setReadAt(Set(ids), readAt ?? Self.nowStamp())
            unread = count
        case .inboxUnread(let ids, let count):
            setReadAt(Set(ids), nil)
            unread = count
        case .inboxDeleted(let ids, let count):
            let gone = Set(ids)
            items.removeAll { gone.contains($0.id) }
            unread = count
        case .promptCreated(let p), .promptResolved(let p), .promptUpdated(let p):
            update(p)
        default:
            break
        }
    }

    func clearNotice() { notice = nil }

    /// 지울 수 있는 항목인지: 답을 기다리는 승인·질문은 지우면 Hermes가 계속 기다리므로 안 된다.
    func canDelete(_ item: InboxItem) -> Bool { !isOpen(item) }

    /// 행 스와이프·VoiceOver의 `읽음`·`안 읽음`. 바로 반영하고 실패하면 되돌린 뒤 안내한다.
    func toggleRead(_ id: String) async {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let ok = item.readAt == nil ? await markRead(id) : await markUnread(id)
        if !ok { show(.error, Self.changeFailedText) }
    }

    /// 읽음 표시. 바로 반영하고 서버 호출이 실패하면 되돌리고(오프라인이어도) 목록을 다시 받아 본다. 실패하면 false.
    @discardableResult
    func markRead(_ id: String) async -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].readAt == nil else { return true }
        let before = items
        mutationGeneration += 1
        items[i].readAt = Self.nowStamp()
        unread = max(0, unread - 1)
        do {
            let updated = try await api.markInboxRead(id: id)
            // 읽음 시각만 받는다. 항목을 통째로 바꾸면 그사이 받은 프롬프트 상태를 덮을 수 있다.
            if let j = items.firstIndex(where: { $0.id == id }) { items[j].readAt = updated.readAt }
            return true
        } catch {
            await rollBack(before, targets: [id], unreadDelta: -1)
            return error is CancellationError
        }
    }

    @discardableResult
    func markUnread(_ id: String) async -> Bool {
        guard let i = items.firstIndex(where: { $0.id == id }), items[i].readAt != nil else { return true }
        let before = items
        mutationGeneration += 1
        items[i].readAt = nil
        unread += 1
        do {
            _ = try await api.markInboxUnread(id: id)
            return true
        } catch {
            await rollBack(before, targets: [id], unreadDelta: 1)
            return error is CancellationError
        }
    }

    /// 한 건 삭제(스와이프). 바로 목록에서 빼고, 실패하면 되돌린 뒤 안내한다. 이미 없던 항목(404)은 지운 것으로 본다.
    func delete(_ id: String) async {
        guard let i = items.firstIndex(where: { $0.id == id }), canDelete(items[i]) else { return }
        let before = items
        mutationGeneration += 1
        let removed = items.remove(at: i)
        let delta = removed.readAt == nil ? -1 : 0
        unread = max(0, unread + delta)
        do {
            try await api.deleteInboxItem(id: id)
        } catch APIError.notFound {
            return
        } catch APIError.conflict {
            // 그사이 다시 열린 카드 등: 남겨 두고 서버 상태로 맞춘다.
            await rollBack(before, targets: [id], unreadDelta: delta)
            show(.info, Self.skippedText(1))
        } catch is CancellationError {
            await rollBack(before, targets: [id], unreadDelta: delta)
        } catch {
            await rollBack(before, targets: [id], unreadDelta: delta)
            show(.error, Self.deleteFailedText)
        }
    }

    // MARK: 묶음(여러 항목 한 줄)

    /// 묶음의 읽음 스와이프: 하나라도 안 읽었으면 안 읽은 것을 읽음으로, 모두 읽었으면 모두 안 읽음으로.
    /// 한 개면 행 스와이프와 같은 경로, 여럿이면 일괄 경로(`bulk`)를 쓴다. 실패하면 되돌린 뒤 안내한다.
    func toggleRead(_ ids: [String]) async {
        let targets = Set(ids)
        let hit = items.filter { targets.contains($0.id) }
        guard !hit.isEmpty else { return }
        if hit.count == 1 { return await toggleRead(hit[0].id) }
        let action = InboxBatchAction.toggle(for: hit)
        let changing = action == .read ? hit.filter { $0.readAt == nil } : hit
        await bulk(action, ids: changing.map(\.id))
    }

    /// 묶음 상세를 열 때 묶음 전체 읽음. 이미 읽은 항목은 보내지 않는다.
    /// 항목 상세의 읽음 표시처럼 실패해도 안내 띠는 띄우지 않는다(되돌리고 목록을 다시 받아 본다).
    func markRead(_ ids: [String]) async {
        let targets = Set(ids)
        let unreadIds = items.filter { targets.contains($0.id) && $0.readAt == nil }.map(\.id)
        if unreadIds.count == 1 {
            await markRead(unreadIds[0])
        } else if !unreadIds.isEmpty {
            await bulk(.read, ids: unreadIds, notify: false)
        }
    }

    /// 묶음 삭제(스와이프·상세). 지울 수 있는 항목만 지운다. 한 개면 한 건 삭제, 여럿이면 일괄 경로.
    func delete(_ ids: [String]) async {
        let targets = Set(ids)
        let deletable = items.filter { targets.contains($0.id) && canDelete($0) }.map(\.id)
        if deletable.count == 1 {
            await delete(deletable[0])
        } else if !deletable.isEmpty {
            await bulk(.delete, ids: deletable)
        }
    }

    /// 선택한 항목에 한 번에 적용한다(500개씩 나눠 보낸다). 바로 반영하고 서버 결과로 맞춘다.
    /// 삭제는 답을 기다리는 항목을 남기고(서버가 건너뛴 항목은 되살린다) `확인 필요 항목 N개 제외`로 알린다.
    /// 실패하면 서버가 아직 확인하지 않은 항목만 되돌리고(오프라인이어도) 안내한다(notify false면 안내 없이).
    @discardableResult
    func bulk(_ action: InboxBatchAction, ids: [String], notify: Bool = true) async -> InboxBatchResult? {
        guard !ids.isEmpty else { return nil }
        let before = items
        mutationGeneration += 1
        let targets = Set(ids)
        let newlyRead = Set(items.filter { targets.contains($0.id) && $0.readAt == nil }.map(\.id))
        let delta: Int
        switch action {
        case .read:
            delta = -newlyRead.count
            setReadAt(targets, Self.nowStamp())
        case .unread:
            delta = items.filter { targets.contains($0.id) && $0.readAt != nil }.count
            setReadAt(targets, nil)
        case .delete:
            let gone = Set(items.filter { targets.contains($0.id) && canDelete($0) }.map(\.id))
            delta = -items.filter { gone.contains($0.id) && $0.readAt == nil }.count
            items.removeAll { gone.contains($0.id) }
        }
        unread = max(0, unread + delta)
        var merged = InboxBatchResult(action: action, ids: [], skipped: [], unknown: [], unread: unread, readAt: nil)
        do {
            for start in stride(from: 0, to: ids.count, by: Self.batchLimit) {
                let chunk = Array(ids[start..<min(start + Self.batchLimit, ids.count)])
                let r = try await api.inboxBatch(ids: chunk, action: action)
                merged.ids += r.ids
                merged.skipped += r.skipped
                merged.unknown += r.unknown
                merged.unread = r.unread
                merged.readAt = r.readAt ?? merged.readAt
            }
        } catch {
            // 앞 묶음에서 서버가 처리한 항목은 그대로 두고, 나머지만 되돌린다.
            let confirmed = Set(merged.ids).union(merged.unknown)
            let pending = targets.subtracting(confirmed)
            let pendingDelta = Self.unreadDelta(action, before: before, ids: pending, canDelete: canDelete)
            await rollBack(before, targets: pending, unreadDelta: pendingDelta)
            if notify, !(error is CancellationError) {
                show(.error, action == .delete ? Self.deleteFailedText : Self.changeFailedText)
            }
            return nil
        }
        apply(result: merged, newlyRead: newlyRead, before: before)
        return merged
    }

    /// 서버 결과로 맞춘다: 적용된 항목·안 읽음 수는 서버 값, 서버에 없던 항목은 목록에서도 빼고,
    /// 서버가 건너뛴 항목(답을 기다리는 승인·질문)은 되살린다.
    private func apply(result r: InboxBatchResult, newlyRead: Set<String>, before: [InboxItem]) {
        switch r.action {
        case .read:
            // 이번에 읽은 항목만 서버 시각으로(이미 읽었던 항목은 서버도 예전 시각을 지킨다).
            if let readAt = r.readAt {
                let applied = Set(r.ids).intersection(newlyRead)
                for i in items.indices where applied.contains(items[i].id) && items[i].readAt != nil {
                    items[i].readAt = readAt
                }
            }
        case .unread:
            setReadAt(Set(r.ids), nil)
        case .delete:
            let gone = Set(r.ids)
            items.removeAll { gone.contains($0.id) }
            if !r.skipped.isEmpty { restore(before, targets: Set(r.skipped)) }
        }
        let unknown = Set(r.unknown)
        if !unknown.isEmpty { items.removeAll { unknown.contains($0.id) } }
        unread = r.unread
        if r.action == .delete, !r.skipped.isEmpty {
            show(.info, Self.skippedText(r.skipped.count))
        }
    }

    /// 실패한 변경을 되돌린다: 대상 항목은 변경 전 모습(지운 것은 제자리에 다시)으로, 안 읽음 수는 바꾼 만큼 되돌린다.
    /// 그 뒤 목록을 다시 받아 본다(오프라인이면 되돌린 상태가 남는다).
    private func rollBack(_ before: [InboxItem], targets: Set<String>, unreadDelta: Int) async {
        restore(before, targets: targets)
        unread = max(0, unread - unreadDelta)
        mutationGeneration += 1
        await refresh()
    }

    /// 대상 항목을 변경 전 값으로 돌린다. 지금 목록에 있으면 읽음 시각만(그사이 바뀐 프롬프트 상태는 지킨다),
    /// 없으면 변경 전 자리에 다시 넣는다. 대상이 아닌 항목은 지금 상태 그대로, 그사이 새로 온 항목은 맨 위에 둔다.
    private func restore(_ before: [InboxItem], targets: Set<String>) {
        guard !targets.isEmpty else { return }
        let current = Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let beforeIds = Set(before.map(\.id))
        var rebuilt: [InboxItem] = items.filter { !beforeIds.contains($0.id) }
        for old in before {
            if var now = current[old.id] {
                if targets.contains(old.id) { now.readAt = old.readAt }
                rebuilt.append(now)
            } else if targets.contains(old.id) {
                rebuilt.append(old)
            }
        }
        items = rebuilt
    }

    /// 변경 전 목록 기준으로 그 동작이 안 읽음 수를 얼마나 바꾸는지(되돌릴 양).
    private static func unreadDelta(_ action: InboxBatchAction, before: [InboxItem], ids: Set<String>,
                                    canDelete: (InboxItem) -> Bool) -> Int {
        let hit = before.filter { ids.contains($0.id) }
        switch action {
        case .read: return -hit.filter { $0.readAt == nil }.count
        case .unread: return hit.filter { $0.readAt != nil }.count
        case .delete: return -hit.filter { $0.readAt == nil && canDelete($0) }.count
        }
    }

    /// 읽음 시각을 바꾼다. readAt이 있으면 아직 안 읽은 항목에만 넣는다(이미 읽은 시각은 지킨다).
    private func setReadAt(_ ids: Set<String>, _ readAt: String?) {
        for i in items.indices where ids.contains(items[i].id) {
            if readAt == nil { items[i].readAt = nil } else if items[i].readAt == nil { items[i].readAt = readAt }
        }
    }

    private static func nowStamp() -> String { ISO8601DateFormatter().string(from: Date()) }

    private func show(_ kind: InboxNotice.Kind, _ text: String) {
        noticeSeq += 1
        notice = InboxNotice(kind: kind, text: text)
    }

    /// 카드의 선택지 버튼. 승인·기억·그룹 계획 카드는 choice로, 질문은 고른 문구를 text로 보낸다(서버는 질문에 text를 요구한다).
    func choose(_ prompt: Prompt, _ choice: String) async -> Bool {
        ["approval", "memory", "group_plan", "group_proposal"].contains(prompt.kind)
            ? await answer(prompt.id, choice: choice)
            : await answer(prompt.id, text: choice)
    }

    /// 성공하면 true. 이미 처리됐거나 만료(409)면 서버가 보낸 프롬프트로 바꾸고 false.
    /// 둘 다 카드가 닫힌 것이라 연결된 항목을 읽음으로 바꾼다. 그 밖의 실패는 answerErrors에 남긴다.
    func answer(_ promptId: String, choice: String? = nil, text: String? = nil) async -> Bool {
        answerErrors[promptId] = nil
        let ok: Bool
        do {
            update(try await api.answerPrompt(id: promptId, choice: choice, text: text))
            ok = true
        } catch APIError.conflict(let p) {
            if let p { update(p) }
            if prompts[promptId]?.kind == "group_proposal" { answerErrors[promptId] = GroupProposalText.closedText }
            ok = false
        } catch APIError.promptFailed(let p) {
            // 기억 카드: 코어가 거절해 카드는 열린 채 payload.error로 돌아온다. 읽음 처리하지 않는다.
            if let p { update(p) } else { answerErrors[promptId] = Self.answerFailedText }
            return false
        } catch APIError.badRequest(let reason) where prompts[promptId]?.kind == "group_proposal" {
            // 고친 구성이 서버 검증에 걸림(멤버 자격 상실 등): 시트에 사유를 보인다. 카드는 열린 채.
            answerErrors[promptId] = GroupPresentation.failureText(APIError.badRequest(reason), creating: true)
            return false
        } catch {
            answerErrors[promptId] = Self.answerFailedText
            return false
        }
        for item in items where item.prompt?.id == promptId && item.readAt == nil {
            await markRead(item.id)
        }
        return ok
    }

    /// 그룹 제안 카드에 `create`로 답한다(lineupJSON: 고친 구성, 없으면 카드 그대로). 성공하면 만들어진 그룹의 chat_id.
    /// 실패하면 카드는 열린 채이고(이미 처리됐으면 닫힌 채) 사유 문구를 돌려준다.
    func createProposal(_ promptId: String, lineupJSON: String? = nil) async -> Result<String, GroupFailure> {
        if await answer(promptId, choice: "create", text: lineupJSON), let chatId = prompts[promptId]?.payload.groupChatId {
            return .success(chatId)
        }
        return .failure(GroupFailure(text: GroupProposalText.failureText(prompts[promptId], sendError: answerErrors[promptId])))
    }

    /// 후속 대화를 만들고 그 chat_id를 돌려준다. 실패하면 nil이고 followupErrors에 남긴다.
    func followup(_ itemId: String) async -> String? {
        followupErrors[itemId] = nil
        do {
            return try await api.followup(itemId: itemId).chatId
        } catch {
            followupErrors[itemId] = Self.followupFailedText
            return nil
        }
    }

    func prompt(_ id: String) -> Prompt? { prompts[id] }

    /// 답을 기다리는 프롬프트가 달린 항목.
    var openItems: [InboxItem] { items.filter(isOpen) }
    var otherItems: [InboxItem] { items.filter { !isOpen($0) } }

    /// 최신 프롬프트 상태로 보아 아직 답을 기다리는 항목인지(편지함 `확인 필요` 칩).
    func isOpen(_ item: InboxItem) -> Bool { currentPrompt(item)?.isOpen == true }

    private func currentPrompt(_ item: InboxItem) -> Prompt? {
        item.prompt.map { prompts[$0.id] ?? $0 }
    }

    private func update(_ p: Prompt) {
        prompts[p.id] = p
        if !p.isOpen { answerErrors[p.id] = nil }
        for i in items.indices where items[i].prompt?.id == p.id {
            items[i].prompt = p
            if !p.isOpen, items[i].resolvedAt == nil { items[i].resolvedAt = p.resolvedAt }
        }
    }
}

/// 편지함 위 띠 안내. info는 건너뜀 같은 알림, error는 실패(둘 다 경고색, 빨강은 쓰지 않는다).
struct InboxNotice: Equatable {
    enum Kind: Equatable { case info, error }
    var kind: Kind
    var text: String
}

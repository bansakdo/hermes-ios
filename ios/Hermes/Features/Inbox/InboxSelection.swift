// 구현 목적: 편지함 다중 선택 상태와 읽음·안 읽음·삭제 동작 결정. 화면과 떨어진 순수 타입이라 테스트하기 쉽다.
// 선택은 지금 보이는 목록(칩·작업·검색으로 거른 결과) 안에서만 유지한다. 묶음은 한 줄로 고르고 개수는 항목 수로 센다. 답을 기다리는 승인·질문은 고를 수 있지만 지우지 않는다.
import Foundation

struct InboxSelection: Equatable {
    var ids: Set<String> = []

    var count: Int { ids.count }

    mutating func toggle(_ id: String) {
        if !ids.insert(id).inserted { ids.remove(id) }
    }

    /// 묶음 한 줄 고르기: 모두 골랐으면 모두 풀고, 아니면(일부만 골랐어도) 모두 고른다.
    mutating func toggle(_ group: [String]) {
        if mark(group) == .all { ids.subtract(group) } else { ids.formUnion(group) }
    }

    enum Mark: Equatable { case none, partial, all }

    /// 묶음의 고른 상태(체크 표시). 묶음에 새 항목이 붙으면 일부만 고른 상태가 될 수 있다.
    func mark(_ group: [String]) -> Mark {
        let hit = group.filter(ids.contains).count
        return hit == 0 ? .none : (hit == group.count ? .all : .partial)
    }

    mutating func selectAll(_ visible: [InboxItem]) { ids = Set(visible.map(\.id)) }

    mutating func clear() { ids = [] }

    /// 거르기가 바뀌어 보이지 않게 된 항목은 선택에서 뺀다.
    mutating func keep(_ visible: [InboxItem]) { ids.formIntersection(visible.map(\.id)) }

    /// 보이는 항목이 있고 모두 골랐으면 true(`전체 선택` ↔ `전체 해제`).
    func allSelected(_ visible: [InboxItem]) -> Bool {
        !visible.isEmpty && visible.allSatisfy { ids.contains($0.id) }
    }

    /// 고른 항목(목록 순서).
    func selected(in items: [InboxItem]) -> [InboxItem] { items.filter { ids.contains($0.id) } }

    /// 아래 막대에 보일 읽음 동작: 안 읽은 항목이 있으면 `읽음`, 읽은 항목이 있으면 `안 읽음`(섞이면 둘 다).
    /// 아무것도 고르지 않았으면 `읽음`만(꺼진 채로) 보인다.
    static func readActions(for selected: [InboxItem]) -> [InboxBatchAction] {
        let hasUnread = selected.contains { $0.readAt == nil }
        let hasRead = selected.contains { $0.readAt != nil }
        switch (hasUnread, hasRead) {
        case (true, true): return [.read, .unread]
        case (false, true): return [.unread]
        default: return [.read]
        }
    }

    /// 지울 수 있는 항목(답을 기다리는 승인·질문 제외).
    static func deletable(_ selected: [InboxItem], isOpen: (InboxItem) -> Bool) -> [InboxItem] {
        selected.filter { !isOpen($0) }
    }

    static func deleteTitle(_ count: Int) -> String { "\(count)개 삭제" }
    static let deleteMessage = "삭제한 항목은 되돌릴 수 없음"
    static func title(_ count: Int) -> String { "\(count)개 선택" }
}

extension InboxBatchAction {
    /// 버튼·스와이프 문구.
    var title: String {
        switch self {
        case .read: "읽음"
        case .unread: "안 읽음"
        case .delete: "삭제"
        }
    }

    var systemImage: String {
        switch self {
        case .read: "envelope.open"
        case .unread: "envelope.badge"
        case .delete: "trash"
        }
    }

    /// 행 하나의 읽음 스와이프: 안 읽었으면 `읽음`, 읽었으면 `안 읽음`.
    static func toggle(for item: InboxItem) -> InboxBatchAction { item.readAt == nil ? .read : .unread }

    /// 묶음의 읽음 스와이프: 하나라도 안 읽었으면 `읽음`, 모두 읽었으면 `안 읽음`.
    static func toggle(for items: [InboxItem]) -> InboxBatchAction {
        items.contains { $0.readAt == nil } ? .read : .unread
    }
}

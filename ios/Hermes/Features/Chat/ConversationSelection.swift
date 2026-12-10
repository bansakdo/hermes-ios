// 구현 목적: 대화 목록의 다중 선택 상태와 일괄 동작 종류. 화면과 떨어진 순수 타입이라 테스트하기 쉽다.
import Foundation

enum PinAction { case pin, unpin }

enum BulkAction { case pin, unpin, archive, delete }

struct ConversationSelection: Equatable {
    var ids: Set<String> = []

    var count: Int { ids.count }

    mutating func toggle(_ id: String) {
        if !ids.insert(id).inserted { ids.remove(id) }
    }

    mutating func selectAll(_ list: [Conversation]) { ids = Set(list.map(\.chatId)) }

    mutating func clear() { ids = [] }

    /// 선택이 모두 고정이면 해제, 아니면(빈 선택 포함) 고정.
    static func pinAction(for selected: [Conversation]) -> PinAction {
        !selected.isEmpty && selected.allSatisfy(\.pinned) ? .unpin : .pin
    }
}

// 구현 목적: 채팅 목록에 단체방을 시간순으로 섞는 순수 계산. 대화끼리의 순서(ChatStore 순서)는 그대로 둔다.
import Foundation

enum ChatListEntry: Identifiable, Equatable {
    case chat(Conversation)
    case room(Room)

    var id: String {
        switch self {
        case .chat(let c): "chat:" + c.chatId
        case .room(let r): "room:" + r.roomId
        }
    }
}

enum RoomListMerge {
    static func date(_ iso: String) -> Date { Date(serverTimestamp: iso) ?? .distantPast }

    static func entries(_ chats: [Conversation], rooms: [Room]) -> [ChatListEntry] {
        var left = rooms.sorted { date($0.updatedAt) > date($1.updatedAt) }[...]
        var out: [ChatListEntry] = []
        for chat in chats {
            let at = date(chat.lastActiveAt)
            while let room = left.first, date(room.updatedAt) > at {
                out.append(.room(room))
                left = left.dropFirst()
            }
            out.append(.chat(chat))
        }
        return out + left.map(ChatListEntry.room)
    }

    /// 칩에 따라 목록에 보일 방: `전체`와 `단체방`에서만.
    static func visible(_ rooms: [Room], filter: ConversationProfileFilter.Selection) -> [Room] {
        filter == .all || filter == .rooms ? rooms : []
    }
}

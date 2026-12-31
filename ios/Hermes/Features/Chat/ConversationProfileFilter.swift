// 구현 목적: 대화 목록·보관함의 프로필 거르기 순수 논리(칩 순서·개수·거르기·기억한 선택의 되돌림). 화면은 ProfileFilterBar.
import Foundation

enum ConversationProfileFilter {
    /// 칩 하나가 가리키는 묶음. raw 값은 UserDefaults에 기억한다(`all`, `rooms`, `default`, `p:<프로필 이름>`).
    enum Selection: Hashable {
        case all
        /// 단체방만.
        case rooms
        case defaultProfile
        case profile(String)

        var raw: String {
            switch self {
            case .all: "all"
            case .rooms: "rooms"
            case .defaultProfile: "default"
            case .profile(let name): "p:" + name
            }
        }

        init(raw: String) {
            if raw == "rooms" { self = .rooms }
            else if raw == "default" { self = .defaultProfile }
            else if raw.hasPrefix("p:"), raw.count > 2 { self = .profile(String(raw.dropFirst(2))) }
            else { self = .all }
        }
    }

    struct Chip: Identifiable, Equatable {
        let selection: Selection
        let title: String
        let count: Int
        /// 아바타를 그릴 프로필 이름(`전체`·`단체방`·`기본`은 nil).
        let avatarName: String?
        var id: String { selection.raw }
    }

    /// 기본 묶음: 프로필이 없거나 `default`(또는 빈 문자열)인 대화.
    static func bucket(_ c: Conversation) -> Selection { bucket(profile: c.profile) }

    static func bucket(profile name: String?) -> Selection {
        guard let name, !name.isEmpty, name != "default" else { return .defaultProfile }
        return .profile(name)
    }

    /// 사용자가 방금 시작한 대화가 기억한 칩에 보이지 않으면 `전체`로 되돌린다(돌아왔을 때 그 대화가 보이게).
    /// `전체`이거나 그 대화가 고른 칩에 들어가면 그대로 둔다. 남이 만든 대화(크론 등)에는 쓰지 않는다.
    static func selectionAfterUserStarted(_ raw: String, profile: String?) -> String {
        let selected = Selection(raw: raw)
        guard selected != .all, bucket(profile: profile) != selected else { return raw }
        return Selection.all.raw
    }

    /// 앱 연결: 사용자가 대화를 시작할 때마다 채팅 목록 칩(settings.chatProfileFilter)을 맞추고 기억한다.
    @MainActor
    static func followUserStarts(store: ChatStore, settings: AppSettings) {
        store.onUserStartedConversation = { [weak settings] _, profile in
            guard let settings else { return }
            let next = selectionAfterUserStarted(settings.chatProfileFilter, profile: profile)
            if next != settings.chatProfileFilter { settings.chatProfileFilter = next }
        }
    }

    /// 칩 줄: `전체 N`, `기본 N`(있을 때), 대화가 있는 프로필마다 하나. 프로필 순서는 서버 목록 순서를 따르고,
    /// 목록에 없는(지워졌거나 아직 못 받은) 프로필은 그 뒤에 처음 나온 순서로 영문 이름 그대로 보인다(합치지 않는다).
    /// 단체방이 있으면 `전체` 뒤에 `단체방 N`. 기본이 아닌 프로필 대화도 단체방도 없으면 칩 줄이 필요 없으므로 빈 배열.
    static func chips(_ list: [Conversation], profiles: [ProfileSummary], roomCount: Int = 0) -> [Chip] {
        var counts: [String: Int] = [:]
        var firstSeen: [String] = []
        var defaultCount = 0
        for c in list {
            switch bucket(c) {
            case .profile(let name):
                if counts[name] == nil { firstSeen.append(name) }
                counts[name, default: 0] += 1
            default: defaultCount += 1
            }
        }
        guard !counts.isEmpty || roomCount > 0 else { return [] }
        let known = profiles.filter { !$0.isDefault && counts[$0.name] != nil }.map(\.name)
        let unknown = firstSeen.filter { name in !known.contains(name) }
        var chips = [Chip(selection: .all, title: "전체", count: list.count + roomCount, avatarName: nil)]
        if roomCount > 0 { chips.append(Chip(selection: .rooms, title: "단체방", count: roomCount, avatarName: nil)) }
        if defaultCount > 0 {
            let title = profiles.first(where: \.isDefault).map { $0.displayName.isEmpty ? "기본" : $0.displayName } ?? "기본"
            chips.append(Chip(selection: .defaultProfile, title: title, count: defaultCount, avatarName: nil))
        }
        for name in known + unknown {
            let title = profiles.first { $0.name == name }.map(ProfilePresentation.title) ?? name
            chips.append(Chip(selection: .profile(name), title: title, count: counts[name] ?? 0, avatarName: name))
        }
        return chips
    }

    /// 기억한 선택을 지금 칩 줄에 맞춘다: 칩이 없으면(그 프로필 대화가 없거나 줄 자체가 숨겨짐) `전체`.
    static func resolve(_ raw: String, chips: [Chip]) -> Selection {
        let wanted = Selection(raw: raw)
        return chips.contains { $0.selection == wanted } ? wanted : .all
    }

    static func apply(_ list: [Conversation], _ selection: Selection) -> [Conversation] {
        selection == .all ? list : list.filter { bucket($0) == selection }
    }

    /// 검색 결과(대화·메시지)에도 같은 거르기를 건다. 메시지의 프로필은 `profileOf`가 알려 준다.
    static func apply(_ results: SearchResults, _ selection: Selection,
                      profileOf: (MessageHit) -> String?) -> SearchResults {
        guard selection != .all else { return results }
        return SearchResults(conversations: apply(results.conversations, selection),
                             messages: results.messages.filter { bucket(profile: profileOf($0)) == selection })
    }

    static let emptyText = "이 프로필의 대화 없음"
}

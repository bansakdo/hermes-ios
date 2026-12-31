// 구현 목적: 단체방(Hermes hosted rooms) 서버 응답 모델. 질문 하나(thread)가 카드 하나다.
// 모르는 상태 값은 가장 약한 값으로 읽어, 서버가 먼저 새 값을 보내도 방 전체를 못 읽는 일이 없게 한다.
import Foundation

/// 요소를 하나씩 읽어 깨진 것만 빼는 배열: 값 하나가 빠졌다고 방이나 목록 전체를 못 읽지 않는다.
@propertyWrapper
struct ReadableElements<Element> {
    var wrappedValue: [Element]
}

extension ReadableElements: Decodable where Element: Decodable {
    private struct Item: Decodable {
        let value: Element?
        init(from decoder: Decoder) throws { value = try? Element(from: decoder) }
    }
    init(from decoder: Decoder) throws {
        wrappedValue = try decoder.singleValueContainer().decode([Item].self).compactMap(\.value)
    }
}

extension ReadableElements: Encodable where Element: Encodable {
    func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension ReadableElements: Equatable where Element: Equatable {}
extension ReadableElements: Sendable where Element: Sendable {}

/// 없거나 깨졌으면 nil로 읽는 값: 하나 때문에 카드 전체가 사라지지 않는다.
@propertyWrapper
struct ReadableValue<Value: Decodable>: Decodable {
    var wrappedValue: Value?
    init(wrappedValue: Value?) { self.wrappedValue = wrappedValue }
    init(from decoder: Decoder) throws { wrappedValue = try? Value(from: decoder) }
}

extension ReadableValue: Equatable where Value: Equatable {}
extension ReadableValue: Sendable where Value: Sendable {}

extension KeyedDecodingContainer {
    func decode<Value>(_ type: ReadableValue<Value>.Type, forKey key: Key) throws -> ReadableValue<Value> {
        try decodeIfPresent(type, forKey: key) ?? ReadableValue(wrappedValue: nil)
    }
}

struct RoomMember: Codable, Equatable, Hashable, Sendable, Identifiable {
    var memberId: String
    var profile: String?
    var handle: String
    var name: String
    var isLead: Bool
    var remote: Bool
    var id: String { memberId }
}

enum RoomCardState: String, Codable, Equatable, Sendable, CaseIterable {
    case approval, uncertain, stopping, question, concluding, collecting, conclusion, answer
    case noConclusion = "no_conclusion"
    /// 방 요약에서만 온다: 아직 질문이 없다. 모르는 값도 이것으로 읽는다.
    case idle

    init(from decoder: Decoder) throws {
        self = RoomCardState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .idle
    }
}

struct RoomStatusLine: Codable, Equatable, Sendable {
    var state: RoomCardState
    var text: String?
    var memberId: String?
    var reason: String?
    var cardId: String?
}

/// 누가 결론을 시작하는지: relay = 의견이 모이면 서버가 대장에게 자동 요청, members = 참여자가 대장을 부를 때만.
enum RoomConclusionBy: String, Codable, Equatable, Sendable {
    case relay, members

    init(from decoder: Decoder) throws {
        self = RoomConclusionBy(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .relay
    }
}

/// 방. 목록(RoomSummary)이면 status가 있고, 방 읽기·만들기 응답이면 없다.
struct Room: Codable, Equatable, Sendable, Identifiable {
    var roomId: String
    var name: String
    @ReadableElements var members: [RoomMember]
    var leadMemberId: String?
    var canEdit: Bool
    var createdAt: String
    var updatedAt: String
    var status: RoomStatusLine?
    /// 이 설정이 없는 서버는 보내지 않는다(nil).
    var conclusionBy: RoomConclusionBy?
    var id: String { roomId }

    func member(_ id: String?) -> RoomMember? { id.flatMap { id in members.first { $0.memberId == id } } }
    var lead: RoomMember? { member(leadMemberId) ?? members.first(where: \.isLead) }
}

struct RoomsEnvelope: Decodable, Equatable, Sendable {
    var available: Bool
    var reason: String?
    var syncedAt: String?
    var canCreate: Bool
    var seatable: [String]
    var maxMembers: Int
    @ReadableElements var rooms: [Room]
}

/// WS `rooms.status`: 연결과 만들기 권한이 바뀌었다.
struct RoomsStatus: Decodable, Equatable, Sendable {
    var available: Bool
    var reason: String?
    var syncedAt: String?
    var canCreate: Bool
}

struct RoomDetail: Decodable, Equatable, Sendable {
    var room: Room
    @ReadableElements var cards: [RoomCard]
    var stale: Bool
    var syncedAt: String?
}

enum RoomMemberState: String, Codable, Equatable, Sendable {
    case waiting, writing, slow, done, passed, failed, deferred, cancelled, concluding

    init(from decoder: Decoder) throws {
        self = RoomMemberState(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .waiting
    }
}

struct RoomCard: Decodable, Equatable, Sendable, Identifiable {
    struct Question: Decodable, Equatable, Sendable {
        var text: String
        var at: String
        var clientId: String?
    }
    struct Member: Decodable, Equatable, Sendable, Identifiable {
        var memberId: String
        var state: RoomMemberState
        var line: String?
        var since: String?
        var failure: String?
        var id: String { memberId }
    }
    struct Opinion: Decodable, Equatable, Sendable, Identifiable {
        var seq: Int
        var memberId: String
        var to: [String]
        var text: String?
        var passed: Bool
        var at: String
        var id: Int { seq }
    }
    /// 결론 또는 하나뿐인 답.
    struct Statement: Decodable, Equatable, Sendable {
        var seq: Int
        var memberId: String
        var text: String
        var at: String
    }
    struct Ask: Decodable, Equatable, Sendable {
        var seq: Int
        var memberId: String
        var text: String
    }
    struct Approval: Decodable, Equatable, Sendable {
        var memberId: String
        var taskId: String
        var executionGeneration: Int
        var requestId: String
        var command: String?
        var description: String?
    }
    /// 사용자가 정할 멈춘 작업. actions에 있는 동작만 서버가 받는다.
    struct UncertainTask: Decodable, Equatable, Sendable, Identifiable {
        enum Kind: String, Sendable {
            /// 실행됐는지 모른다. 모르는 값도 이것으로 읽어 다시 시도 전에 경고한다.
            case unknown
            /// 답이 보류됐다. 카드 상태는 바뀌지 않는다.
            case deferred
            /// 참여자를 깨우지 못해 시작 전에 멈췄다.
            case prepare
        }
        enum Action: String, Sendable { case retry, discard }

        var memberId: String
        var taskId: String
        var executionGeneration: Int
        var kind: Kind
        var actions: [Action]
        var id: String { "\(taskId)#\(executionGeneration)" }

        private enum CodingKeys: String, CodingKey { case memberId, taskId, executionGeneration, kind, actions }

        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            memberId = try c.decode(String.self, forKey: .memberId)
            taskId = try c.decode(String.self, forKey: .taskId)
            executionGeneration = try c.decode(Int.self, forKey: .executionGeneration)
            kind = try c.decodeIfPresent(String.self, forKey: .kind).flatMap(Kind.init) ?? .unknown
            actions = try (c.decodeIfPresent([String].self, forKey: .actions) ?? []).compactMap(Action.init)
        }
    }
    struct Reply: Decodable, Equatable, Sendable {
        var text: String
        var at: String
        var to: String?
        var clientId: String?
    }
    struct Actions: Decodable, Equatable, Sendable {
        var conclude: Bool
        var `continue`: Bool
        var stop: Bool
    }

    var cardId: String
    var question: Question
    var state: RoomCardState
    var reason: String?
    var note: String?
    var leadMemberId: String?
    @ReadableElements var members: [Member]
    @ReadableElements var opinions: [Opinion]
    var opinionCount: Int
    var failedCount: Int
    @ReadableValue var conclusion: Statement?
    @ReadableValue var answer: Statement?
    /// 결론 전에 대장이 먼저 낸 의견(conclusionBy가 members인 방에서만 온다).
    @ReadableValue var provisional: Statement?
    @ReadableValue var ask: Ask?
    @ReadableValue var approval: Approval?
    @ReadableElements var uncertain: [UncertainTask]
    @ReadableElements var replies: [Reply]
    @ReadableElements var pending: [RoomPending]
    var actions: Actions
    var continuesLeft: Int
    var id: String { cardId }

    /// 질문 자체가 아직 전달되지 않았으면 그 대기 글(서버는 질문과 pending에 같은 번호로 넣는다).
    var questionPending: RoomPending? { question.clientId.flatMap { id in pending.first { $0.clientId == id } } }
    /// 이 카드에 붙을 답 중 아직 전달되지 않은 것.
    var replyPending: [RoomPending] { pending.filter { $0.clientId != question.clientId } }
}

/// 서버의 보낼 글 상자에 있는 내 글.
struct RoomPending: Decodable, Equatable, Sendable, Identifiable {
    enum State: String, Decodable, Equatable, Sendable {
        case waitingTurn = "waiting_turn"
        case waitingConnection = "waiting_connection"
        case sending, refused

        init(from decoder: Decoder) throws {
            self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .sending
        }
    }
    var clientId: String
    var text: String
    var to: String?
    var state: State
    var cancellable: Bool
    var id: String { clientId }
}

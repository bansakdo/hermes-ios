// 구현 목적: 플러그인 서버(plugin/hermes_app/store.py)가 돌려주는 JSON의 Swift 모델. JSON은 snake_case.
import Foundation
import UIKit

struct Conversation: Codable, Identifiable, Hashable {
    var chatId: String
    var title: String?
    var summary: String?
    var createdAt: String
    var lastActiveAt: String
    var archived: Int
    var lastMessage: String?
    /// lastMessage(완료된 user/assistant 행)의 created_at. 미리보기를 더 새 메시지로만 바꾸는 기준.
    var lastMessageAt: String? = nil
    /// 지금 답변이 만들어지는 중인지(서버가 계산). 옛 서버는 보내지 않으므로 없으면 false.
    var answering: Bool = false
    /// 목록 맨 위에 고정됐는지. 옛 서버는 보내지 않으므로 없으면 false.
    var pinned: Bool = false
    /// 이 대화에 고른 모델·추론 강도(nil = 기본). 옛 서버는 보내지 않는다.
    var model: ModelRef? = nil
    var reasoning: String? = nil
    /// 이 대화가 도는 Hermes 프로필(nil = 기본). 새 대화에서 정하면 바뀌지 않는다. 옛 서버는 보내지 않는다.
    var profile: String? = nil
    /// "group"이면 그룹 대화(진행자 + 멤버). 옛 서버는 보내지 않는다.
    var kind: String? = nil
    var group: GroupInfo? = nil
    /// 다른 프로필로 이어 간 대화의 링크: 이 대화가 이어받은 원래 대화, 이 대화를 넘긴 새 대화(가장 최근).
    /// 연결된 대화가 지워졌거나 옛 서버면 nil.
    var continuedFrom: ChatLink? = nil
    var continuedTo: ChatLink? = nil
    /// 시크릿 대화(기록·기억에 남지 않고 나가면 지운다). 서버는 목록·검색에 내지 않는다. 옛 서버는 보내지 않는다.
    var secret: Bool = false

    var id: String { chatId }
    var isGroup: Bool { kind == "group" }
    /// 서버는 archived를 0/1 정수로 보낸다.
    var isArchived: Bool { archived != 0 }
}

extension Conversation {
    // 확장에 두어 멤버와이즈 init을 지키고, answering이 없는 응답도 읽는다.
    private enum CodingKeys: String, CodingKey {
        case chatId, title, summary, createdAt, lastActiveAt, archived, lastMessage, lastMessageAt, answering, pinned, model, reasoning, profile, kind, group
        case continuedFrom, continuedTo, secret
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        chatId = try c.decode(String.self, forKey: .chatId)
        title = try c.decodeIfPresent(String.self, forKey: .title)
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        lastActiveAt = try c.decode(String.self, forKey: .lastActiveAt)
        archived = try c.decode(Int.self, forKey: .archived)
        lastMessage = try c.decodeIfPresent(String.self, forKey: .lastMessage)
        lastMessageAt = try c.decodeIfPresent(String.self, forKey: .lastMessageAt)
        answering = try c.decodeIfPresent(Bool.self, forKey: .answering) ?? false
        pinned = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        model = try c.decodeIfPresent(ModelRef.self, forKey: .model)
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        profile = try c.decodeIfPresent(String.self, forKey: .profile)
        kind = try c.decodeIfPresent(String.self, forKey: .kind)
        group = try c.decodeIfPresent(GroupInfo.self, forKey: .group)
        continuedFrom = try? c.decodeIfPresent(ChatLink.self, forKey: .continuedFrom)
        continuedTo = try? c.decodeIfPresent(ChatLink.self, forKey: .continuedTo)
        secret = try c.decodeIfPresent(Bool.self, forKey: .secret) ?? false
    }
}

/// 넘기기로 이어진 다른 대화: 그 chat_id와 프로필(nil = 기본).
struct ChatLink: Codable, Hashable {
    var chatId: String
    var profile: String?
}

/// 이어짐 카드(via handoff_in)의 넘긴 내용. state: summarizing | ready | failed.
/// ready + summary nil + cut false면 대화 전체를 원문 그대로 넘겼다. cut이면 넘긴 원문이 대화 전체가 아니다.
struct HandoffInfo: Codable, Hashable {
    var state: String
    var turns: Int
    var summary: String?
    var cut: Bool
    var recentTurns: [HandoffTurn]

    static let summarizing = "summarizing"
    static let ready = "ready"
    static let failed = "failed"
}

extension HandoffInfo {
    private enum CodingKeys: String, CodingKey { case state, turns, summary, cut, recentTurns }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(String.self, forKey: .state) ?? Self.ready
        turns = try c.decodeIfPresent(Int.self, forKey: .turns) ?? 0
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        cut = try c.decodeIfPresent(Bool.self, forKey: .cut) ?? false
        recentTurns = try c.decodeIfPresent([HandoffTurn].self, forKey: .recentTurns) ?? []
    }
}

/// 원문으로 넘긴 한 턴: 사용자 메시지와 그 답(없으면 nil).
struct HandoffTurn: Codable, Hashable {
    var user: String?
    var assistant: String?
}

/// 그룹 대화의 구성과 요청 상태. requestState: idle | running | awaiting_plan | executing.
struct GroupInfo: Codable, Equatable, Hashable {
    var facilitator: String
    var members: [String]
    var planConfirm: Bool
    var requestState: String
}

/// 계획 카드(group_plan)의 멤버별 할 일.
struct GroupAssignment: Codable, Hashable {
    var member: String
    var task: String
}

enum Role: String, Codable, Hashable {
    case user, assistant, tool, system

    // 모르는 역할이 와도 디코딩이 깨지지 않게 system으로 받는다.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Role(rawValue: raw) ?? .system
    }
}

enum Status: String, Codable, Hashable {
    case streaming, final, failed
    /// 사용자가 멈춘 답변: 받은 데까지 그대로 보이고 커서만 없다.
    case interrupted

    // 모르는 상태는 완료로 본다.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = Status(rawValue: raw) ?? .final
    }
}

/// 메시지에 묶인 첨부(서버가 올린 뒤의 모습). kind는 "image" | "file".
struct Attachment: Codable, Hashable, Identifiable {
    var id: String
    var kind: String
    var name: String
    var mime: String
    var size: Int

    var isImage: Bool { kind == "image" }
}

/// 보내기 전의 첨부: 기기에서 고른 데이터와 업로드 상태. 실패해도 이 값이 남아 다시 보낼 수 있다.
struct DraftAttachment: Identifiable, Equatable {
    enum State: Equatable {
        case pending
        case uploading(Double)
        /// 서버가 준 첨부 id.
        case uploaded(String)
        case failed
    }

    var id = UUID()
    var kind: String
    var name: String
    var data: Data
    var mime: String
    var state: State = .pending
    /// 미리보기용 작은 이미지(고른 때 한 번 만든다). body가 원본 JPEG을 매번 디코딩하지 않게 한다.
    var thumbnail: UIImage?
    /// 사진 편집기로 고친 사진(썸네일에 `편집됨` 배지).
    var edited = false

    var isImage: Bool { kind == "image" }
    var size: Int { data.count }

    /// 말풍선에 보일 모습. id는 UUID라 서버 첨부 id와 겹치지 않는다.
    var asAttachment: Attachment {
        Attachment(id: id.uuidString, kind: kind, name: name, mime: mime, size: size)
    }
}

struct ChatMessage: Codable, Identifiable, Hashable {
    var id: String
    var chatId: String
    var role: Role
    var content: String
    var status: Status
    var createdAt: String
    var updatedAt: String
    var clientMsgId: String?
    /// 내 메시지를 Hermes에 넘긴 결과: pending, delivered, failed(같은 client_msg_id로 다시 보내면 재전달).
    var dispatchState: String? = nil
    /// 이 메시지에 달린 승인·질문 프롬프트(없으면 nil).
    var promptId: String? = nil
    /// 첨부(없으면 빈 배열). 옛 서버는 보내지 않는다.
    var attachments: [Attachment] = []
    /// 구조화된 도구 호출(role == .tool). 옛 도구 줄은 nil이라 한 줄로 보인다.
    var tool: ToolCall? = nil
    /// 모델의 생각 과정 글(assistant). 없으면 영역을 그리지 않는다.
    var reasoning: String? = nil
    var reasoningMs: Int? = nil
    /// 전달 실패 사유 코드(예: `profile_unavailable`). 옛 서버는 보내지 않는다.
    var dispatchError: String? = nil
    /// 보낸 경로: 음성 통화에서 말로 보낸 내 메시지는 "voice", 그 밖에는 nil(옛 서버는 보내지 않는다).
    var via: String? = nil
    /// 그룹 대화에서 이 메시지를 쓴 멤버 프로필(없으면 nil).
    var authorProfile: String? = nil
    /// 이 줄이 가리키는 대화(`그룹으로 이어감` 줄 → 새 그룹, 이어짐 카드 → 원래 대화, 넘김 표시 → 새 대화). 없으면 nil.
    var linkChatId: String? = nil
    /// 이어짐 카드의 넘긴 내용(그 밖의 메시지는 nil).
    var handoff: HandoffInfo? = nil

    /// 새 대화 맨 위의 이어짐 카드와 원래 대화 끝의 넘김 표시(둘 다 시스템 줄).
    var isHandoffCard: Bool { role == .system && via == ChatMessage.handoffInVia }
    var isHandoffMarker: Bool { role == .system && via == ChatMessage.handoffOutVia }
    static let handoffInVia = "handoff_in"
    static let handoffOutVia = "handoff_out"

    /// 음성 통화에서 말로 보낸 내 메시지(질문 말풍선에 `음성` 표시).
    var isVoice: Bool { via == ChatMessage.voiceVia }
    static let voiceVia = "voice"

    /// 답변이 진행 중이라 서버 대기열에 있는 내 메시지(턴이 끝나면 차례로 전달된다).
    var isQueued: Bool { dispatchState == "queued" }

    /// 다시 보내기 버튼을 띄울 메시지: 서버에 못 갔거나, 서버는 받았지만 Hermes에 전달하지 못했다.
    var needsRetry: Bool { status == .failed || dispatchState == "failed" }
}

extension ChatMessage {
    // 확장에 두어 멤버와이즈 init을 지키고, attachments가 없는 응답도 읽는다.
    private enum CodingKeys: String, CodingKey {
        case id, chatId, role, content, status, createdAt, updatedAt, clientMsgId, dispatchState, promptId, attachments, tool, reasoning, reasoningMs, dispatchError, via, authorProfile, linkChatId, handoff
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        chatId = try c.decode(String.self, forKey: .chatId)
        role = try c.decode(Role.self, forKey: .role)
        content = try c.decode(String.self, forKey: .content)
        status = try c.decode(Status.self, forKey: .status)
        createdAt = try c.decode(String.self, forKey: .createdAt)
        updatedAt = try c.decode(String.self, forKey: .updatedAt)
        clientMsgId = try c.decodeIfPresent(String.self, forKey: .clientMsgId)
        dispatchState = try c.decodeIfPresent(String.self, forKey: .dispatchState)
        promptId = try c.decodeIfPresent(String.self, forKey: .promptId)
        attachments = try c.decodeIfPresent([Attachment].self, forKey: .attachments) ?? []
        tool = try? c.decodeIfPresent(ToolCall.self, forKey: .tool)
        reasoning = try c.decodeIfPresent(String.self, forKey: .reasoning)
        reasoningMs = try c.decodeIfPresent(Int.self, forKey: .reasoningMs)
        dispatchError = try c.decodeIfPresent(String.self, forKey: .dispatchError)
        via = try c.decodeIfPresent(String.self, forKey: .via)
        authorProfile = try c.decodeIfPresent(String.self, forKey: .authorProfile)
        linkChatId = try c.decodeIfPresent(String.self, forKey: .linkChatId)
        handoff = try? c.decodeIfPresent(HandoffInfo.self, forKey: .handoff)
    }
}

/// 도구 호출 한 건(서버 message.tool). status는 "running" | "ok" | "failed".
struct ToolCall: Codable, Equatable, Hashable {
    var callId: String? = nil
    var name: String
    var summary: String? = nil
    var args: String? = nil
    var status: String = "running"
    var durationMs: Int? = nil
    var result: String? = nil
    var error: String? = nil
    var path: String? = nil
    var diff: String? = nil
    var diffTruncated: Bool = false
    var resultTruncated: Bool = false
}

extension ToolCall {
    private enum CodingKeys: String, CodingKey {
        case callId, name, summary, args, status, durationMs, result, error, path, diff, diffTruncated, resultTruncated
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        callId = try c.decodeIfPresent(String.self, forKey: .callId)
        name = try c.decodeIfPresent(String.self, forKey: .name) ?? "tool"
        summary = try c.decodeIfPresent(String.self, forKey: .summary)
        args = try c.decodeIfPresent(String.self, forKey: .args)
        status = try c.decodeIfPresent(String.self, forKey: .status) ?? "running"
        durationMs = try c.decodeIfPresent(Int.self, forKey: .durationMs)
        result = try c.decodeIfPresent(String.self, forKey: .result)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        path = try c.decodeIfPresent(String.self, forKey: .path)
        diff = try c.decodeIfPresent(String.self, forKey: .diff)
        diffTruncated = try c.decodeIfPresent(Bool.self, forKey: .diffTruncated) ?? false
        resultTruncated = try c.decodeIfPresent(Bool.self, forKey: .resultTruncated) ?? false
    }
}

/// 라우터가 고른 기존 대화 후보. title은 아직 제목이 없는 대화면 nil.
struct RouteCandidate: Codable, Hashable {
    var chatId: String
    var title: String?
    var confidence: Double
    /// 그 대화의 프로필(nil = 기본). 옛 서버는 보내지 않는다.
    var profile: String? = nil
}

/// routed가 "ask"면 서버가 아무것도 저장하지 않아 chatId·message가 nil이고 candidate만 온다.
/// profileRoute가 "asked"여도 아무것도 저장하지 않는다: profileCandidates 중 하나를 profile로 다시 보낸다.
struct PostMessageResponse: Codable {
    var chatId: String?
    var message: ChatMessage?
    var routed: String
    var candidate: RouteCandidate? = nil
    /// 대화의 프로필(nil = 기본). 옛 서버는 보내지 않는다.
    var profile: String? = nil
    /// "auto"(자동 연결, 되돌리기 가능) | "asked"(물어봄) | "chosen"(요청이 정함) | "none". 옛 서버는 보내지 않는다.
    var profileRoute: String? = nil
    /// asked일 때 고를 후보(요청 이름, 기본은 맨 뒤 "default").
    var profileCandidates: [String]? = nil
}

struct ConversationsEnvelope: Codable {
    var conversations: [Conversation]
    /// 보관한 대화 수. 옛 서버는 보내지 않으므로 없으면 0.
    var archivedCount: Int = 0
}

extension ConversationsEnvelope {
    private enum CodingKeys: String, CodingKey { case conversations, archivedCount }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        conversations = try c.decode([Conversation].self, forKey: .conversations)
        archivedCount = try c.decodeIfPresent(Int.self, forKey: .archivedCount) ?? 0
    }
}

/// GET /search 응답: 제목이 맞은 대화와 본문이 맞은 메시지.
struct SearchResults: Codable, Equatable {
    var conversations: [Conversation]
    var messages: [MessageHit]
}

struct MessageHit: Codable, Equatable, Identifiable {
    var id: String
    var chatId: String
    var title: String?
    var snippet: String
    var createdAt: String
    var archived: Bool
    /// 그 대화의 프로필(nil = default). M13 이전 서버는 보내지 않는다.
    var profile: String? = nil
}
struct MessagesEnvelope: Codable {
    var messages: [ChatMessage]
    var hasOlder: Bool? = nil
    var hasNewer: Bool? = nil
}

/// 메시지 한 페이지. hasOlder/hasNewer는 창 양끝 너머에 메시지가 더 있는지(since 응답과 구 서버는 nil).
struct MessagesPage {
    let messages: [ChatMessage]
    let hasOlder: Bool?
    let hasNewer: Bool?
}

/// 승인 카드의 버튼 하나.
struct PromptAction: Codable, Hashable {
    var label: String
    var choice: String
}

/// 프롬프트 종류별 내용: 승인(command·description·actions·smartDenied)이나 질문(question·choices).
struct PromptPayload: Codable, Hashable {
    var command: String?
    var description: String?
    var actions: [PromptAction]?
    var smartDenied: Bool?
    var question: String?
    var choices: [String]?
    var recommended: [Int]?
    var skippable: Bool?
    var skipText: String?
    // 기억 저장 요청 카드(kind memory)
    var profile: String?
    var profileName: String?
    var target: String?
    var origin: String?
    var stagedAt: String?
    var lines: [MemoryChangeLine]?
    var stale: Bool?
    var error: String?
    // 그룹 계획 카드(kind group_plan)
    var requestId: String?
    var assignments: [GroupAssignment]?
    var note: String?
    // 그룹 제안 카드(kind group_proposal): 만들어지면 groupChatId가 붙고 구성은 실제로 만든 구성이 된다.
    var title: String?
    var facilitator: String?
    var members: [String]?
    var planConfirm: Bool?
    var brief: String?
    var groupChatId: String?
}

/// 기억 저장 요청 카드의 변경 한 줄. op는 add|replace|remove.
struct MemoryChangeLine: Codable, Hashable {
    var op: String
    var text: String?
    var before: String?
    var after: String?
}

enum MemoryTarget: String, Codable, CaseIterable {
    case user, memory
    var title: String { self == .user ? "나에 대한 정보" : "메모" }
}

struct MemoryTargetState: Codable, Equatable {
    var enabled: Bool
    var limit: Int
    var chars: Int
    var entries: [String]
}

struct MemoryTargets: Codable, Equatable {
    var user: MemoryTargetState
    var memory: MemoryTargetState
    subscript(_ target: MemoryTarget) -> MemoryTargetState { target == .user ? user : memory }
}

struct ProfileMemory: Codable, Equatable {
    var profile: String
    var etag: String
    var writeApproval: Bool
    var pending: Int
    var targets: MemoryTargets
}

struct MemoryScopeResult: Codable, Equatable {
    var profile: String
    var status: String
    var error: String?
}

struct MemoryWriteResult: Codable {
    var memory: ProfileMemory
    var results: [MemoryScopeResult]
}

struct Prompt: Codable, Identifiable, Hashable {
    var id: String
    var kind: String
    var chatId: String
    var state: String
    var answer: String?
    var createdAt: String
    var resolvedAt: String?
    var payload: PromptPayload

    var isOpen: Bool { state == "open" }
}

struct InboxItem: Codable, Identifiable, Hashable {
    var id: String
    var kind: String
    var title: String
    var body: String
    var sourceJob: String?
    var chatId: String?
    var createdAt: String
    var readAt: String?
    var resolvedAt: String?
    var prompt: Prompt?
}

struct InboxEnvelope: Codable {
    var items: [InboxItem]
    var unread: Int
}

/// 편지함 일괄 동작(POST /inbox/batch의 action).
enum InboxBatchAction: String, Codable, Equatable {
    case read, unread, delete
}

/// 일괄 동작 결과. ids는 적용된 항목, skipped는 답을 기다려 지우지 않은 항목, unknown은 서버에 없는 id.
struct InboxBatchResult: Codable, Equatable {
    var action: InboxBatchAction
    var ids: [String]
    var skipped: [String]
    var unknown: [String]
    var unread: Int
    /// 읽음일 때만: 새로 읽은 항목의 읽음 시각.
    var readAt: String?
}

/// 예약 작업(cron) 한 건. 서버 job_view 그대로다. 프롬프트·스크립트는 오지 않는다.
struct CronJob: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var scheduleText: String
    var scheduleRaw: String?
    var enabled: Bool
    var state: String?
    /// 일시정지면 null.
    var nextRunAt: String?
    var lastRunAt: String?
    /// "ok" | "failed" | "undelivered" | null
    var lastResult: String?
    var lastStatus: String?
    var failureStreak: Int
    var running: Bool
    var lastError: String?
    /// 받을 곳 표시 이름(서버가 채널 디렉터리로 붙인다). 옛 서버는 보내지 않는다.
    var deliverLabels: [String]? = nil
}

struct JobsEnvelope: Codable {
    var jobs: [CronJob]
    var tickerStale: Bool
}

struct JobEnvelope: Codable { var job: CronJob }

/// 앱이 만들고 고치는 일정. kind에 따라 쓰는 칸이 다르다(요일은 0=일요일…6=토요일).
struct ScheduleSpec: Codable, Hashable {
    var kind: String
    var minutes: Int?
    var time: String?
    var days: [Int]?
    var expr: String?
}

/// GET /jobs/{id}의 form: 수정 폼을 채울 값. editable이 false면 할 일·일정은 앱에서 고칠 수 없다.
struct JobFormData: Codable, Equatable {
    var name: String
    var prompt: String
    var schedule: ScheduleSpec?
    var deliver: [String]
    var model: JobModelPin?
    var reasoning: String?
    var enabled: Bool
    var editable: Bool
}

/// 작업에 고정된 모델. 코어는 공급자 없이 모델만 고정하는 것도 허용한다(기본 공급자로 실행).
struct JobModelPin: Codable, Hashable {
    var provider: String?
    var id: String
}

struct JobDetail: Codable { var job: CronJob; var form: JobFormData }

/// GET /jobs/{id}/runs 항목(끝난 실행). status는 ok·failed·undelivered.
struct JobRun: Codable, Identifiable, Hashable {
    var id: String
    var startedAt: String?
    var status: String
    var durationS: Double?
    var hasOutput: Bool

    init(id: String, startedAt: String?, status: String, durationS: Double?, hasOutput: Bool) {
        self.id = id; self.startedAt = startedAt; self.status = status
        self.durationS = durationS; self.hasOutput = hasOutput
    }

    // 서버 id가 숫자로 올 수도 있어 문자열로 맞춘다.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        status = try c.decode(String.self, forKey: .status)
        durationS = try c.decodeIfPresent(Double.self, forKey: .durationS)
        hasOutput = try c.decodeIfPresent(Bool.self, forKey: .hasOutput) ?? false
    }
}

/// GET /jobs/{id}/runs/{run_id}: 실행 한 건과 가려진(redact) 출력.
struct JobRunDetail: Codable, Equatable {
    var id: String
    var startedAt: String?
    var status: String
    var durationS: Double?
    var error: String?
    var output: String?
    var outputTruncated: Bool?
    var inboxItemId: String?

    init(id: String, startedAt: String?, status: String, durationS: Double?, error: String?,
         output: String?, outputTruncated: Bool?, inboxItemId: String?) {
        self.id = id; self.startedAt = startedAt; self.status = status; self.durationS = durationS
        self.error = error; self.output = output; self.outputTruncated = outputTruncated
        self.inboxItemId = inboxItemId
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let text = try? c.decode(String.self, forKey: .id) {
            id = text
        } else {
            id = String(try c.decode(Int.self, forKey: .id))
        }
        startedAt = try c.decodeIfPresent(String.self, forKey: .startedAt)
        status = try c.decode(String.self, forKey: .status)
        durationS = try c.decodeIfPresent(Double.self, forKey: .durationS)
        error = try c.decodeIfPresent(String.self, forKey: .error)
        output = try c.decodeIfPresent(String.self, forKey: .output)
        outputTruncated = try c.decodeIfPresent(Bool.self, forKey: .outputTruncated)
        inboxItemId = try c.decodeIfPresent(String.self, forKey: .inboxItemId)
    }
}

/// GET /jobs/targets 항목. creatable이 false인 값은 기존 작업에서만 그대로 둘 수 있다.
struct JobTarget: Codable, Hashable, Identifiable {
    var value: String
    var label: String
    var creatable: Bool

    var id: String { value }
}

/// POST /jobs/schedule-preview: 사람이 읽는 일정과 서버(Hermes 시간대) 기준 다음 실행.
struct SchedulePreview: Codable, Equatable {
    var text: String
    var nextRun: String?
}

/// 공급자와 모델 id 한 쌍.
struct ModelRef: Codable, Hashable {
    var provider: String
    var id: String
}

/// 대화별 모델·추론 강도. nil은 Hermes 기본.
struct ChatSettings: Codable, Equatable {
    var model: ModelRef?
    var reasoning: String?
}

struct ReasoningEffort: Codable, Hashable {
    var value: String
    var label: String
}

struct CatalogModel: Codable, Hashable, Identifiable {
    var id: String
    var supportsReasoning: Bool
    /// false면 서버가 지원 여부를 알지 못한다(supportsReasoning은 true로 온다).
    var reasoningKnown: Bool
    var efforts: [ReasoningEffort]
    var defaultEffort: String?
}

struct ModelProvider: Codable, Hashable, Identifiable {
    var slug: String
    var name: String
    var models: [CatalogModel]

    var id: String { slug }
}

/// GET /models: Hermes 기본 모델과 공급자별 모델 목록.
struct ModelCatalog: Codable, Equatable {
    /// Hermes 기본 모델. 설정이 비어 있으면 서버가 null을 보낸다.
    struct Default: Codable, Equatable {
        var provider: String?
        var model: String?
        var reasoning: String?
    }

    var defaultModel: Default
    var providers: [ModelProvider]

    private enum CodingKeys: String, CodingKey {
        case defaultModel = "default", providers
    }
}


// MARK: - 프로필 (M12)

/// GET /profiles 항목.
struct ProfileSummary: Codable, Equatable, Hashable, Identifiable, Sendable {
    var name: String
    var displayName: String
    var description: String
    var isDefault: Bool
    var model: String?
    var provider: String?
    /// 별도 게이트웨이(writing-dev 등)에서 실행되는 프로필.
    var standalone: Bool
    /// 앱에서 끈 상태(게이트웨이 파킹).
    var parked: Bool
    var served: Bool
    var skillCount: Int
    var cronCount: Int
    var alias: String?
    /// 앱 대화 허용·자동 연결 후보(M13). 옛 서버는 보내지 않는다.
    var appChat: ProfileAppChat? = nil
    /// 아이콘(M13): 이모지·배경색·사진 etag. 옛 서버는 보내지 않는다.
    var icon: ProfileIcon? = nil
    /// 설명이 자동 생성된 것인지(M13).
    var descriptionAuto: Bool? = nil

    var id: String { name }
}

/// 프로필별 앱 대화 상태. default는 항상 {true, false}.
struct ProfileAppChat: Codable, Equatable, Hashable, Sendable {
    var enabled: Bool
    var autoRoute: Bool
}

/// 프로필 아이콘. 표시 우선순위는 사진(avatarEtag) → 이모지+색 → 이름 앞 2글자. color는 `#RRGGBB`.
struct ProfileIcon: Codable, Equatable, Hashable, Sendable {
    var emoji: String? = nil
    var color: String? = nil
    var avatarEtag: String? = nil
}

struct ProfilesEnvelope: Codable, Equatable, Sendable {
    var profiles: [ProfileSummary]
}

/// GET·PUT /profiles/{name}/soul: 성격(SOUL.md) 전문과 그 시점의 etag.
struct ProfileSoul: Codable, Equatable, Sendable {
    var text: String
    var etag: String
}

/// POST /profiles/{name}/park·unpark: 표식 결과와 게이트웨이가 실제로 서빙 중인지.
struct ProfileParkResult: Codable, Equatable, Sendable {
    var parked: Bool
    var served: Bool
    var confirmed: Bool
}

/// GET /profiles/{name}/delete-check: 지우면 사라지는 것과 막는 이유(`default` | `routed`).
struct ProfileDeleteCheck: Codable, Equatable, Sendable {
    var blockedReason: String?
    var routedChannels: Int
    var cronCount: Int
    var stateDbBytes: Int
    var standalone: Bool
}

/// DELETE /profiles/{name}: 정체성 정리가 아직 남았으면 settlementPending.
struct ProfileDeleteResult: Codable, Equatable, Sendable {
    var settlementPending: Bool
}

/// GET /profiles/{name}: 목록 필드에 상세 필드를 더한다(JSON은 평평하다).
struct ProfileDetail: Codable, Equatable, Identifiable, Sendable {
    var summary: ProfileSummary
    var reasoningEffort: String?
    var soulBytes: Int
    var memoryBytes: Int
    /// 연결된 채널의 플랫폼 이름(값은 서버가 보내지 않는다).
    var channels: [String]
    /// 기본 설정의 채널 경로(profile_routes) 중 이 프로필을 가리키는 수.
    var routedChannels: Int
    var toolsets: [String]
    /// 도구 목록의 기준: "hermes-app"이거나 저장된 앱 목록이 없을 때의 "cli".
    var toolsetsPlatform: String
    var etag: String

    var id: String { summary.name }

    private enum CodingKeys: String, CodingKey {
        case reasoningEffort, soulBytes, memoryBytes, channels, routedChannels, toolsets, toolsetsPlatform, etag
    }

    init(summary: ProfileSummary, reasoningEffort: String? = nil, soulBytes: Int = 0, memoryBytes: Int = 0,
         channels: [String] = [], routedChannels: Int = 0, toolsets: [String] = [], toolsetsPlatform: String = "cli", etag: String = "") {
        self.summary = summary
        self.reasoningEffort = reasoningEffort
        self.soulBytes = soulBytes
        self.memoryBytes = memoryBytes
        self.channels = channels
        self.routedChannels = routedChannels
        self.toolsets = toolsets
        self.toolsetsPlatform = toolsetsPlatform
        self.etag = etag
    }

    init(from decoder: Decoder) throws {
        summary = try ProfileSummary(from: decoder)
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reasoningEffort = try c.decodeIfPresent(String.self, forKey: .reasoningEffort)
        soulBytes = try c.decode(Int.self, forKey: .soulBytes)
        memoryBytes = try c.decode(Int.self, forKey: .memoryBytes)
        channels = try c.decode([String].self, forKey: .channels)
        routedChannels = try c.decode(Int.self, forKey: .routedChannels)
        toolsets = try c.decode([String].self, forKey: .toolsets)
        toolsetsPlatform = try c.decode(String.self, forKey: .toolsetsPlatform)
        etag = try c.decode(String.self, forKey: .etag)
    }

    func encode(to encoder: Encoder) throws {
        try summary.encode(to: encoder)
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encodeIfPresent(reasoningEffort, forKey: .reasoningEffort)
        try c.encode(soulBytes, forKey: .soulBytes)
        try c.encode(memoryBytes, forKey: .memoryBytes)
        try c.encode(channels, forKey: .channels)
        try c.encode(routedChannels, forKey: .routedChannels)
        try c.encode(toolsets, forKey: .toolsets)
        try c.encode(toolsetsPlatform, forKey: .toolsetsPlatform)
        try c.encode(etag, forKey: .etag)
    }
}

// MARK: 서버 상태 (GET /system)

/// 맥의 지금 상태. 디스크가 응답 없음이면 total·used·free가 null(percent는 마지막 값이 있을 때만).
struct SystemStatus: Decodable, Equatable, Sendable {
    struct CPU: Decodable, Equatable, Sendable {
        var percent: Double
        var coresLogical: Int
        var coresPhysical: Int?
        var load: [Double]
    }
    struct Memory: Decodable, Equatable, Sendable {
        var total: Int64
        var used: Int64
        var available: Int64
        var percent: Double
        var swapTotal: Int64
        var swapUsed: Int64
        var swapPercent: Double
    }
    struct Disk: Decodable, Equatable, Sendable {
        var name: String
        var mount: String
        var fstype: String
        var total: Int64?
        var used: Int64?
        var free: Int64?
        var percent: Double?
        var shares: [String]
        var unreachable: Bool
    }
    struct Proc: Decodable, Equatable, Sendable {
        var name: String
        var cpu: Double
        var rss: Int
    }
    struct Processes: Decodable, Equatable, Sendable {
        var topCpu: [Proc]
        var topMemory: [Proc]
    }
    struct System: Decodable, Equatable, Sendable {
        var hostname: String
        var osVersion: String
        var uptimeS: Double
    }
    struct Hermes: Decodable, Equatable, Sendable {
        var version: String?
        var gatewayUptimeS: Double
        var answering: Int
    }

    var cpu: CPU
    var memory: Memory
    var disks: [Disk]
    var processes: Processes
    var system: System
    var hermes: Hermes
    var at: Double
}

// 필수가 아닌 필드는 없어도 디코딩한다(구버전 플러그인·부분 응답).
extension SystemStatus.CPU {
    enum CodingKeys: String, CodingKey { case percent, coresLogical, coresPhysical, load }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        percent = try c.decode(Double.self, forKey: .percent)
        coresLogical = try c.decode(Int.self, forKey: .coresLogical)
        coresPhysical = try c.decodeIfPresent(Int.self, forKey: .coresPhysical)
        load = try c.decodeIfPresent([Double].self, forKey: .load) ?? []
    }
}

extension SystemStatus.Memory {
    enum CodingKeys: String, CodingKey { case total, used, available, percent, swapTotal, swapUsed, swapPercent }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        total = try c.decode(Int64.self, forKey: .total)
        used = try c.decode(Int64.self, forKey: .used)
        available = try c.decode(Int64.self, forKey: .available)
        percent = try c.decode(Double.self, forKey: .percent)
        swapTotal = try c.decodeIfPresent(Int64.self, forKey: .swapTotal) ?? 0
        swapUsed = try c.decodeIfPresent(Int64.self, forKey: .swapUsed) ?? 0
        swapPercent = try c.decodeIfPresent(Double.self, forKey: .swapPercent) ?? 0
    }
}

extension SystemStatus.Disk {
    enum CodingKeys: String, CodingKey { case name, mount, fstype, total, used, free, percent, shares, unreachable }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        name = try c.decode(String.self, forKey: .name)
        mount = try c.decode(String.self, forKey: .mount)
        fstype = try c.decodeIfPresent(String.self, forKey: .fstype) ?? ""
        total = try c.decodeIfPresent(Int64.self, forKey: .total)
        used = try c.decodeIfPresent(Int64.self, forKey: .used)
        free = try c.decodeIfPresent(Int64.self, forKey: .free)
        percent = try c.decodeIfPresent(Double.self, forKey: .percent)
        shares = try c.decodeIfPresent([String].self, forKey: .shares) ?? []
        unreachable = try c.decodeIfPresent(Bool.self, forKey: .unreachable) ?? false
    }
}

extension SystemStatus.Hermes {
    enum CodingKeys: String, CodingKey { case version, gatewayUptimeS, answering }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(String.self, forKey: .version)
        gatewayUptimeS = try c.decodeIfPresent(Double.self, forKey: .gatewayUptimeS) ?? 0
        answering = try c.decodeIfPresent(Int.self, forKey: .answering) ?? 0
    }
}

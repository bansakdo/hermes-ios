// 구현 목적: 대화 목록·메시지·연결 상태를 들고, 보내기(낙관적 표시)와 실시간 이벤트·재동기화를 한곳에서 합친다.
// 디자인 패턴: 모든 갱신은 upsert(id → client_msg_id 순으로 매칭, updated_at이 같거나 새로울 때만 교체)를 거쳐
// WS 이벤트·POST 응답·resync가 어떤 순서로 와도 중복이나 되돌림이 없다. 아직 서버가 받지 않은 메시지는 id == clientMsgId.
import Foundation
import Observation

extension ChatMessage {
    /// 서버 확인 전 낙관적 메시지(보내는 중이거나 실패).
    var isLocal: Bool { id == clientMsgId }
    /// 멈춘 뒤 서버가 더한 `답변 중단됨` 시스템 줄.
    var isStopLine: Bool { role == .system && content == ChatStore.stoppedText }
    /// 음성 통화 시작·끝 시스템 줄(`음성 통화 시작`, `음성 통화 · 1분 5초`).
    var isCallMarker: Bool { role == .system && content.hasPrefix("음성 통화") }
}

/// 스토어의 변화 알림(onChatChange). 음성 통화가 답변 진행과 턴 끝을 따라간다.
enum ChatChange: Equatable {
    case message(ChatMessage)
    /// 입력 중 표시가 켜지거나(틱) 꺼졌다(답 도착·typing.stopped·8초 타이머).
    case typing(chatId: String, active: Bool)
    /// 플러그인이 알린 이 턴의 마지막 입력 중 이벤트(턴 중간에 한 번 더 올 수도 있다).
    case typingStopped(chatId: String)
}

/// 보내기 결과. ask·askProfile이면 낙관적 메시지(localId)가 draft에 남아 사용자의 답을 기다린다.
enum SendOutcome: Equatable {
    /// profileAuto: 서버가 이 새 대화를 자동으로 연결한 프로필 이름(되돌리기 알약을 띄운다).
    case sent(chatId: String, messageId: String, autoRouted: RouteCandidate?, profileAuto: String? = nil)
    case ask(RouteCandidate, localId: String)
    /// 어느 프로필로 보낼지 물음: 후보 이름(요청 이름, 기본은 "default").
    case askProfile([String], localId: String)
    case failed
    /// 시크릿 새 대화를 서버가 거절했다(시크릿 프로필 없음). 낙관적 메시지는 지웠고, 보낸 글·첨부를 입력창에 되돌린다.
    case secretUnavailable(text: String, attachments: [DraftAttachment])
    /// 새 대화의 첫 메시지에 고른 모델·추론 강도를 서버가 거절했다(400). 낙관적 메시지는 지웠고(보내지 않음),
    /// 보낸 글·첨부를 입력창에 되돌린다. 사용자가 모델을 다시 고르고 보낸다(프로필 기본으로 몰래 바꾸지 않는다).
    case settingsRejected(text: String, attachments: [DraftAttachment], profile: String?)
}

/// 시크릿 대화를 지운 결과(화면 아래 알림).
enum SecretNotice: Equatable {
    case deleted, deleteFailed

    var text: String {
        switch self {
        case .deleted: "시크릿 대화 삭제됨"
        case .deleteFailed: "시크릿 대화 삭제 실패 · 다음 접속 때 다시 시도"
        }
    }
}

@Observable @MainActor
final class ChatStore {
    /// 아직 chat_id가 없는 새 대화의 메시지를 잠시 두는 키.
    static let draftChatId = "draft"
    static let typingTimeout: Duration = .seconds(8)
    private static let previewLength = 120
    /// 서버 기본 페이지 크기(limit 50). 이만큼 받았으면 더 오래된 기록이 있을 수 있다.
    static let pageSize = 50

    private(set) var conversations: [Conversation] = []
    private(set) var messages: [String: [ChatMessage]] = [:]
    private(set) var connection: ConnectionState = .connecting
    private(set) var typingChatIds: Set<String> = []
    /// 턴이 열려 있는 대화: 입력 중 이벤트가 왔고 아직 끝 이벤트(typing.stopped)·멈춤 줄·시간 초과가 없다. 입력 중 표시
    /// (typingChatIds)와 달리 답 메시지가 와도 닫지 않는다: 도구 사이의 중간 답이 끝날 때마다 답변 중이 잠깐 꺼져 진행 중
    /// 활동 줄이 접혔다 펼쳐지는 깜빡임을 막는다. 답변 중 판단(isAnswering)에만 쓴다.
    private(set) var openTurnChatIds: Set<String> = []
    /// 창 위로 더 오래된 기록이 남아 있을 수 있는 대화(windows[id].hasOlder를 화면이 관찰하도록 비춘다).
    private(set) var olderAvailable: Set<String> = []
    /// 창 아래로 더 새 메시지가 있는 대화: 최신에 붙지 않은 창(windows[id].hasNewer).
    private(set) var newerAvailable: Set<String> = []
    private(set) var loadingOlder: Set<String> = []
    private(set) var loadingNewer: Set<String> = []
    /// 답을 기다리는 ask: draft의 낙관적 메시지 id → 후보. 보낸 화면을 떠난 뒤 도착해도 남아 있어서
    /// 어느 새 대화 화면이든 이 질문을 띄운다(답하기 전까지 draft가 잠겨 있으므로). confirmRoute가 지운다.
    private(set) var pendingAsks: [String: RouteCandidate] = [:]
    /// 답을 기다리는 프로필 질문: draft의 낙관적 메시지 id → 후보 프로필 이름. confirmProfile이 지운다.
    private(set) var pendingProfileAsks: [String: [String]] = [:]
    /// GET /profiles로 받은 프로필 목록(새 대화 프로필 고르기·아이콘·사용 가능 여부에 쓴다).
    private(set) var profiles: [ProfileSummary] = []
    /// 프로필 목록을 한 번이라도 받았는지. 받기 전에는 대화를 읽기 전용으로 막지 않는다.
    private(set) var profilesLoaded = false
    /// 보관한 대화 수(목록 응답의 archived_count). 보관함 행에 쓴다.
    private(set) var archivedCount = 0
    /// 가장 최근 변경(이름·고정·보관·삭제) 실패 문구. 성공하면 nil.
    private(set) var lastMutationError: String?
    /// 성공 알림(`저장됨` 등). 실패 안내(lastMutationError)와 따로 두어 경고색으로 보이지 않게 한다.
    private(set) var lastSuccessNotice: String?
    /// 모델 선택 시트가 쓰는 모델 목록(한 번 받으면 들고 있는다).
    private(set) var catalog: ModelCatalog?
    /// 프로필별 모델 목록(GET /profiles/{name}/models). 기본 프로필은 `catalog`를 쓴다.
    private(set) var profileCatalogs: [String: ModelCatalog] = [:]
    /// 대화별 모델·추론 강도(받아 본 것만).
    private(set) var chatSettings: [String: ChatSettings] = [:]
    /// 마지막으로 받은 보관 대화 목록(보관함에서 연 대화의 제목·메뉴에 쓴다).
    private(set) var archivedList: [Conversation] = []
    /// 검색 결과 메시지의 대화 제목(목록·보관 목록에 없는 대화를 검색에서 열 때 제목만 보이게 한다).
    private(set) var searchTitles: [String: String] = [:]
    /// 이 기기에서 지운 대화. 늦게 온 WS 이벤트(메시지·입력 중)가 그 대화를 다시 만들지 않게 무시한다.
    @ObservationIgnored private var deletedChatIds: Set<String> = []
    /// 이 기기가 시작한 시크릿 대화(지운 뒤에도 id만 남긴다: 늦게 온 목록·검색 응답에서 거르고, 화면이 일반 대화로 보이지 않게).
    private(set) var secretChatIds: Set<String> = []
    /// 시크릿 대화를 지운 결과 알림. 보인 쪽이 clearSecretNotice로 비운다.
    private(set) var secretNotice: SecretNotice?
    /// 시크릿으로 보낼 새 대화의 낙관적 메시지 id(다시 보내기도 시크릿으로 간다).
    @ObservationIgnored private var draftSecrets: Set<String> = []
    /// 삭제 요청이 실패한 시크릿 대화. 다음 활성화 때 다시 보낸다(retrySecretCleanup).
    @ObservationIgnored private var pendingSecretDeletes: Set<String> = []
    /// 앱 시작 때의 시크릿 전체 삭제. 시크릿 새 대화는 이것이 끝난 뒤에 보낸다(새로 만든 대화를 지우지 않게).
    @ObservationIgnored private var secretSweep: Task<Void, Never>?
    /// 전체 삭제가 실패해 다시 보내야 한다.
    @ObservationIgnored private var secretSweepPending = false
    /// 가는 중인 시크릿 첫 메시지 수.
    @ObservationIgnored private var secretSendsInFlight = 0
    static let settingsSavedMessage = "저장됨"
    static let settingsFailedMessage = "저장 실패 · 연결 확인 필요"
    /// 서버가 값을 거절(400: 목록에 없는 모델·단계).
    static let settingsRejectedMessage = "저장 실패 · 입력 확인 필요"
    static let mutationFailedMessage = "변경 실패 · 연결 확인 필요"
    static let loadFailedMessage = "불러오기 실패"
    static let alreadySentMessage = "이미 전송됨"
    static let nothingToStopMessage = "중단할 답변 없음"
    static let stopFailedMessage = "중단 실패 · 연결 확인 필요"
    /// 멈춘 뒤 서버가 더하는 시스템 줄(플러그인 STOPPED_TEXT와 같다).
    nonisolated static let stoppedText = "답변 중단됨"
    /// loadUntil이 거슬러 올라가는 최대 페이지 수(50개씩 1000개).
    static let loadUntilMaxPages = 20

    /// inbox·prompt 이벤트를 InboxStore로 넘긴다(앱에서 연결).
    @ObservationIgnored var onInboxEvent: ((ServerEvent) -> Void)?
    /// 단체방 이벤트를 RoomStore로 넘긴다(앱에서 연결).
    @ObservationIgnored var onRoomEvent: ((ServerEvent) -> Void)?
    /// WS가 연결될 때마다 resync 뒤에 부른다(앱에서 InboxStore.refresh를 연결).
    @ObservationIgnored var onConnected: (() async -> Void)?
    /// 메시지가 들어오거나 바뀐 뒤(WS·POST 응답·resync 모두), 입력 중 표시가 켜지거나 꺼진 뒤, `typing.stopped`가 온 뒤 부른다.
    /// 음성 통화가 답변을 따라 읽고 턴 끝을 판단하려고 통화 중에만 연결한다. 부를 때 스토어 상태는 이미 바뀌어 있다.
    @ObservationIgnored var onChatChange: ((ChatChange) -> Void)?
    /// 사용자가 방금 시작한 대화(새 대화 보내기·자동 연결·질문 답·통화 첫 말·되돌리기·편지함 후속 대화)의 chat_id와
    /// 프로필(nil = 기본). WS로만 알게 된 대화(크론 등 남이 만든 대화)에는 부르지 않는다. 앱이 채팅 목록 칩을 맞춘다.
    @ObservationIgnored var onUserStartedConversation: ((_ chatId: String, _ profile: String?) -> Void)?
    /// 이 앱에서 한 보관·삭제를 서버가 확인한 대화(목록에서는 먼저 빠지지만 실패하면 되돌아오므로 그 전에는 부르지 않는다).
    /// 두 칸 화면이 열린 대화를 닫는다(AppNavigation.conversationRemoved, 앱에서 연결).
    @ObservationIgnored var onConversationRemoved: ((_ chatId: String) -> Void)?
    /// 서버가 내 메시지를 저장했다(보내기·다시 보내기 성공). 앱이 처음 보낸 뒤 알림 권한을 묻는다.
    @ObservationIgnored var onMessageSent: (() -> Void)?

    @ObservationIgnored private let api: HermesAPI
    /// 첨부 이미지 로더(메모리 캐시). 말풍선과 미리보기가 함께 쓴다.
    @ObservationIgnored let images: ImageLoader
    /// 프로필 사진 로더(메모리 캐시). 목록·홈·검색·대화 제목이 함께 쓴다.
    @ObservationIgnored let avatars: ProfileAvatarLoader
    /// 새 대화의 낙관적 메시지(client_msg_id)에 고른 프로필. 다시 보내기·질문 답에도 같은 프로필을 보낸다.
    @ObservationIgnored private var draftProfiles: [String: String] = [:]
    /// 서버가 고른 프로필을 거절해 새 대화 자리에 남은 메시지 id. 칩에서 다시 고르면 그 프로필로 간다.
    @ObservationIgnored private var profileRejected: Set<String> = []
    /// 새 대화의 낙관적 메시지(client_msg_id)에 고른 모델·추론 강도. 다시 보내기에도 같은 값을 보낸다.
    @ObservationIgnored private var draftSettings: [String: ChatSettings] = [:]
    /// 아직 서버에 가지 못한 내 메시지(id == clientMsgId)의 첨부와 업로드 상태. 실패해도 남아 다시 보내기가 실패한 것만 올린다.
    private(set) var drafts: [String: [DraftAttachment]] = [:]
    @ObservationIgnored private var fileTasks: [String: Task<URL?, Never>] = [:]
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var typingTimers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var openTurnTimers: [String: Task<Void, Never>] = [:]
    /// 입력 중·열린 턴 타이머가 기다리는 방법(테스트가 시계 대신 바꿔 넣는다).
    @ObservationIgnored var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    /// 대화별로 이 기기가 답변 끝(최종 답·멈춤 줄)을 마지막으로 받은 때. 그보다 먼저 시작한 목록 요청의
    /// answering=true는 낡은 것이다(refresh).
    @ObservationIgnored private var answeringEndedAt: [String: ContinuousClock.Instant] = [:]
    /// 대화별 동기화 커서: open/since로 받은 행만 앞으로 민다. WS 이벤트·POST 응답은 건드리지 않아서
    /// 그 사이 놓친 갱신(예: 스트리밍 답의 완료)이 다음 since에 반드시 들어온다.
    @ObservationIgnored private var syncCursors: [String: String] = [:]
    /// 대화별 메시지 창: messages[id]가 서버의 [floor, ceiling] created_at 구간과 빈틈 없이 같다(spec §4.2).
    /// floor는 첫 페이지·loadOlder·자르기만 정한다. since·WS로 들어온 floor 앞의 행은 창 서버(windowed)면 버리고,
    /// 구 서버면 맨 앞에 끼어도 floor를 바꾸지 않아서 이전 기록 요청이 그 행과 연속 구간 사이를 건너뛰지 않는다.
    /// 바꿀 때는 setWindow로(olderAvailable·newerAvailable을 같이 맞춘다).
    @ObservationIgnored private var windows: [String: ChatWindow] = [:]
    /// 창이 최신에 붙지 않은 대화(hasNewer)에서 창 아래 밖으로 본 가장 새 행(질문·답·멈춤 줄): 아래를 자르며 잘린 행,
    /// 그 뒤 WS로 온 창 밖의 행. 그때 창의 마지막 행은 대화의 마지막이 아니라 답변 중 판단에 이것을 같이 본다(최종 검토 M1).
    /// 창이 최신에 붙거나 지워지면 비운다.
    private var beyondWindow: [String: ChatMessage] = [:]
    /// 떠나도 창을 줄이지 않을 대화인가(음성 통화가 그 대화를 쓰는 중: VoiceCallController가 넣는다, 최종 검토 M2).
    @ObservationIgnored var holdsWindow: (@MainActor (String) -> Bool)?
    /// 창 크기 규칙(DEBUG에서 HERMES_UITEST_WINDOW로 줄일 수 있다).
    @ObservationIgnored let policy: ChatWindowPolicy
    /// WS가 마지막으로 알린 상태. REST 실패로 띄운 .offline은 REST가 다시 성공하면 이 값으로 돌아간다.
    @ObservationIgnored private var streamState: ConnectionState = .connecting

    init(api: HermesAPI, policy: ChatWindowPolicy = .fromEnvironment()) {
        self.api = api
        self.policy = policy
        images = ImageLoader(api: api)
        avatars = ProfileAvatarLoader(api: api)
        Self.cleanOldAttachmentFiles()
    }

    // MARK: - 답변 중

    /// 이 대화에서 답이 만들어지는 중인가: 서버 표시 또는 이 기기가 아는 사실(스트리밍 답, 입력 중 이벤트,
    /// 보내는 중이거나 전달된 내 마지막 메시지). 실패한 메시지는 답변 중이 아니다.
    /// ignoringLocal: 아직 확인 안 된 내 메시지를 빼고 본다(방금 보낸 메시지 때문이 아니라 앞 턴이 아직 진행 중인가).
    func isAnswering(_ chatId: String, ignoringLocal: Bool = false) -> Bool {
        // 대기 중인 내 메시지는 아직 전달 전이라 답변 중 판단에 넣지 않는다.
        var last = messages[chatId]?.last(where: {
            ($0.role == .user || $0.role == .assistant) && !$0.isQueued && !(ignoringLocal && $0.isLocal)
        })
        // 창이 최신에 붙지 않았으면 창의 마지막 행은 대화의 마지막이 아니다: 창 아래 밖에서 본 더 새 행으로 판단한다.
        if newerAvailable.contains(chatId), let beyond = beyondWindow[chatId] {
            let current = messages[chatId]?.first { $0.id == beyond.id } ?? beyond  // 그 사이 창에 들어왔으면 창의 값
            if last.map({ $0.isLocal || current.createdAt >= $0.createdAt }) ?? true { last = current }
        }
        // 답이 나오기 전에 멈췄다: 내 마지막 메시지가 넘어간 뒤(updated_at — 멈추기 전에 대기했다가 뒤에 넘어간
        // 메시지도 맞게 센다) `답변 중단됨` 줄이 왔으면 그 턴은 끝났다. 서버 표시·입력 중 표시보다 앞선다.
        if let last, last.role == .user, !last.isLocal, stoppedAfter(last.updatedAt, in: chatId) { return false }
        if conversations.first(where: { $0.chatId == chatId })?.answering == true { return true }
        if typingChatIds.contains(chatId) || openTurnChatIds.contains(chatId) { return true }
        guard let last else { return false }
        // 스트리밍 행은 마지막 갱신이 오래되면(스트림이 끊긴 것) 더는 답변 중이 아니다.
        func fresh(_ stamp: String) -> Bool {
            Date(serverTimestamp: stamp).map { Date.now.timeIntervalSince($0) < Self.answeringMaxAge } ?? false
        }
        if last.role == .assistant { return last.status == .streaming && fresh(last.updatedAt) }
        if last.needsRetry { return false }
        // 로컬 메시지(createdAt 비어 있음)는 방금 보낸 것이다. 서버 메시지는 서버 규칙과 같게
        // pending/delivered만, 그것도 보낸 지 오래되지 않았을 때만 센다.
        if last.isLocal { return true }
        return ["pending", "delivered"].contains(last.dispatchState ?? "") && fresh(last.createdAt)
    }

    private func stoppedAfter(_ stamp: String, in chatId: String) -> Bool {
        messages[chatId]?.contains { $0.isStopLine && $0.createdAt > stamp } ?? false
    }

    /// 보낸 뒤 답이 없는 메시지를 답변 중으로 보는 최대 시간(서버와 같은 10분).
    static let answeringMaxAge: TimeInterval = 600

    var hasAnswering: Bool { conversations.contains { isAnswering($0.chatId) } }

    // MARK: - 서버에서 읽기

    func refresh() async {
        let requestedAt = ContinuousClock.now
        do {
            let page = try await api.conversationsPage(archived: false)
            // 시크릿 대화는 목록에 넣지 않는다(서버도 내지 않는다. 옛 응답·경합에 대비해 한 번 더 거른다).
            var fresh = page.conversations.filter { !$0.secret && !secretChatIds.contains($0.chatId) }
            // 요청 중에 WS로 답변 끝이 왔다면, 그 전에 만든 응답의 answering=true가 다시 켜지 않게 한다.
            // 그 사이 다음 턴이 시작됐으면(마지막 행이 끝난 답이 아니면) 서버 표시를 그대로 믿는다.
            for i in fresh.indices where fresh[i].answering {
                let chatId = fresh[i].chatId
                guard let ended = answeringEndedAt[chatId], ended > requestedAt else { continue }
                let last = messages[chatId]?.last { ($0.role == .user || $0.role == .assistant) && !$0.isQueued }
                if last?.role == .assistant, last?.status != .streaming { fresh[i].answering = false }
            }
            conversations = fresh
            archivedCount = page.archivedCount
            noteSuccess()
        } catch {
            noteFailure(error)
        }
    }

    /// 대화를 열 때: 처음이면(또는 떠날 때 창을 지웠으면) 최근 메시지를 받고, 창이 있으면 커서 이후만(since) 받아 합친다.
    /// since로 온 창 밖의 행은 upsert가 거르지만 커서는 언제나 민다(그 행은 before/after가 현재 값으로 준다).
    /// 실패하면 false.
    @discardableResult
    func open(_ chatId: String) async -> Bool {
        // 지운 대화(시크릿 포함)는 다시 받지 않는다: 지운 내용이 메모리에 되살아나지 않게.
        guard !deletedChatIds.contains(chatId) else { return false }
        // 실패해도 연 대화로 기록해 두어 다음 resync가 처음부터 받게 한다(오프라인에서 연 경우).
        if messages[chatId] == nil { messages[chatId] = [] }
        do {
            if windows[chatId] != nil, var cursor = syncCursors[chatId] {
                while true {
                    let page = try await api.messages(chatId: chatId, since: cursor, before: nil, after: nil, around: nil, limit: nil).messages
                    for m in page { upsert(m) }
                    // since는 updated_at 오름차순이라 마지막 행이 다음 커서다. 빈 페이지(또는 진전 없음)면 끝.
                    guard let last = page.last?.updatedAt, last > cursor else { break }
                    cursor = last
                    syncCursors[chatId] = cursor
                }
            } else {
                let snapshot = syncCursors[chatId]
                let page = try await api.messages(chatId: chatId, since: nil, before: nil, after: nil, around: nil, limit: nil)
                // 받는 사이 다른 길(검색 이동의 around, 맨 아래로의 최신 페이지)이 창을 정했다: 이 페이지로 덮지 않고
                // 버린 뒤 since로 메우기만 한다(커서가 없으면 메울 것도 없다).
                if windows[chatId] != nil {
                    noteSuccess()
                    return syncCursors[chatId] != nil ? await open(chatId) : true
                }
                let window = ChatWindow(page: page, pageSize: Self.pageSize)
                setWindow(chatId, window)
                // 처음 열 때는 이미 있던 행(WS로 먼저 온 행·내 메시지)과 합친다. 창 서버면 첫 페이지 앞의 확인된 행은
                // 빈틈을 두고 떨어져 있으니 버린다(나중에 before가 현재 값으로 준다).
                if window.windowed, window.hasOlder, let floor = window.floor {
                    messages[chatId]?.removeAll { !$0.isLocal && !$0.isQueued && $0.createdAt < floor }
                }
                for m in page.messages { upsert(m) }
                let raced = syncCursors[chatId] != snapshot
                if window.windowed, raced { rewindCursor(chatId, to: snapshot) }
                advanceCursor(chatId, past: page)
                // 받는 사이 다른 since가 커서를 밀었다: 그 since가 창 밖이라 버린 행을 다시 받는다.
                if window.windowed, raced { await open(chatId) }
            }
            noteSuccess()
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    /// 앱이 다시 앞으로 오거나 WS가 다시 붙었을 때: 열어 본 대화마다 커서 이후를 받아 합친다.
    func resync() async {
        await refresh()
        // 서버에 닿지 않으면 대화마다 타임아웃을 기다리지 않는다.
        guard connection != .offline else { return }
        for chatId in messages.keys where chatId != Self.draftChatId && !deletedChatIds.contains(chatId) {
            // 한 대화가 실패해도 나머지는 계속 맞춘다. 다만 닿지 않게 됐다면 멈춘다.
            if await !open(chatId), connection == .offline { break }
        }
    }

    func hasOlder(_ chatId: String) -> Bool { olderAvailable.contains(chatId) }
    /// 창이 최신에 붙지 않았다(아래로 더 받을 메시지가 있다).
    func hasNewer(_ chatId: String) -> Bool { newerAvailable.contains(chatId) }
    /// 이 대화의 창 상태(열지 않았거나 떠나며 지웠으면 nil).
    func window(for chatId: String) -> ChatWindow? { windows[chatId] }
    /// 입력 중 표시를 보일까: 최신에 붙은 창에서만(창 밖 아래에서 오는 답이라). 상태(typingChatIds)는 그대로 둔다.
    func showsTyping(_ chatId: String) -> Bool { typingChatIds.contains(chatId) && !hasNewer(chatId) }

    /// 창을 자를 기준: 목록이 지금 보는 메시지(nil이면 마지막 행)와 맨 아래를 따라가는지. 앞·뒤 페이지를 붙인 직후 부른다.
    typealias TrimAnchor = @MainActor () -> (anchorId: String?, following: Bool)?

    /// 창 위(floor 이전)의 한 페이지(창 서버면 policy.page개)를 받아 붙인다.
    /// trimmingAround가 있으면 붙인 같은 차례에(since로 메우기 전에) 그 기준으로 자른다: 창이 max를 넘은 채 그려지지 않는다.
    func loadOlder(_ chatId: String, trimmingAround anchor: TrimAnchor? = nil) async {
        guard olderAvailable.contains(chatId), !loadingOlder.contains(chatId),
              let floor = windows[chatId]?.floor else { return }
        loadingOlder.insert(chatId)
        defer { loadingOlder.remove(chatId) }
        do {
            try await fetchOlderPage(chatId, floor: floor, trimmingAround: anchor)
            noteSuccess()
        } catch {
            noteFailure(error)
        }
    }

    private func fetchOlderPage(_ chatId: String, floor: String, trimmingAround anchor: TrimAnchor? = nil) async throws {
        let windowed = windows[chatId]?.windowed == true
        let limit = windowed ? policy.page : nil
        let snapshot = syncCursors[chatId]
        let page = try await api.messages(chatId: chatId, since: nil, before: floor, after: nil, around: nil, limit: limit)
        // 받는 사이 창이 바뀌었으면(자르기·교체로 floor가 옮겨 감) 이 페이지를 붙이면 빈틈이 생긴다: 버린다.
        guard windows[chatId]?.floor == floor else { return }
        // floor를 먼저 옮긴다: 아니면 upsert가 floor 앞의 행으로 보고 버린다.
        updateWindow(chatId) { $0.extendOlder(with: page, pageSize: limit ?? Self.pageSize) }
        for m in page.messages { upsert(m) }
        trimNow(chatId, around: anchor, fetched: .older)
        if windowed { await catchUp(chatId, since: snapshot) }
    }

    /// 창 아래(ceiling 이후)의 policy.page개를 받아 붙인다. 서버가 더 새것이 없다고 하면 최신에 붙는다.
    /// 그 뒤 catchUp(since)으로 받는 사이 창 밖이라 버린 행을 메운다. trimmingAround는 loadOlder와 같다.
    func loadNewer(_ chatId: String, trimmingAround anchor: TrimAnchor? = nil) async {
        guard let w = windows[chatId], w.windowed, w.hasNewer, let ceiling = w.ceiling,
              !loadingNewer.contains(chatId) else { return }
        loadingNewer.insert(chatId)
        defer { loadingNewer.remove(chatId) }
        let snapshot = syncCursors[chatId]
        do {
            let page = try await api.messages(chatId: chatId, since: nil, before: nil, after: ceiling, around: nil,
                                              limit: policy.page)
            noteSuccess()
            guard windows[chatId]?.ceiling == ceiling else { return }  // 받는 사이 창이 바뀌었다
            updateWindow(chatId) { $0.extendNewer(with: page) }
            for m in page.messages { upsert(m) }
            trimNow(chatId, around: anchor, fetched: .newer)
            await catchUp(chatId, since: snapshot)
        } catch {
            noteFailure(error)
        }
    }

    /// 창이 policy.max를 넘으면 앵커에서 먼 쪽 끝(following이면 언제나 위)을 잘라 keep 근처로 줄인다(ChatWindowTrim 규칙).
    /// 위를 자르면 floor 이동·hasOlder, 아래를 자르면 ceiling 설정·hasNewer. 구 서버(windowed false)는 자르지 않는다.
    /// fetched: 방금 그쪽 페이지를 붙였다(그 페이지는 남기고 반대쪽을 자른다).
    func trim(_ chatId: String, keepingAround anchorId: String?, following: Bool, fetched: ChatWindowEdge? = nil) {
        guard windows[chatId]?.windowed == true, let list = messages[chatId] else { return }
        let cut = ChatWindowTrim.cut(list, keepingAround: anchorId, policy: policy, following: following, fetched: fetched)
        guard cut.dropTop > 0 || cut.dropBottom > 0 else { return }
        let kept = ChatWindowTrim.kept(list, cut: cut)
        if cut.dropBottom > 0 {
            let tail = ChatWindowTrim.mineStart(list)
            noteBeyondWindow(chatId, list[(tail - cut.dropBottom)..<tail].last(where: Self.decidesAnswering))
        }
        messages[chatId] = kept
        updateWindow(chatId) { $0.trimmed(to: kept, top: cut.dropTop > 0, bottom: cut.dropBottom > 0) }
    }

    /// 답변 중 판단에 쓰는 행: 확인된 질문·답, `답변 중단됨` 줄.
    private static func decidesAnswering(_ m: ChatMessage) -> Bool {
        ((m.role == .user || m.role == .assistant) && !m.isQueued && !m.isLocal) || m.isStopLine
    }

    /// 창 아래 밖에서 본 행을 기억한다: 같은 행이면 더 새 판, 다른 행이면 created_at이 더 늦을 때만.
    private func noteBeyondWindow(_ chatId: String, _ m: ChatMessage?) {
        guard let m else { return }
        if let old = beyondWindow[chatId] {
            if old.id == m.id ? old.updatedAt > m.updatedAt : old.createdAt > m.createdAt { return }
        }
        beyondWindow[chatId] = m
    }

    /// 페이지를 붙인 차례 안에서 목록 기준으로 자른다(기준이 없으면 그대로).
    private func trimNow(_ chatId: String, around anchor: TrimAnchor?, fetched: ChatWindowEdge) {
        // 기준을 모르면(목록이 없다, 사용자가 둔 자리인데 보던 행을 모른다) 자르지 않는다.
        guard let a = anchor?(), a.following || a.anchorId != nil else { return }
        trim(chatId, keepingAround: a.anchorId, following: a.following, fetched: fetched)
    }

    /// 창을 비우고 최신 페이지로 다시 채운다(내 로컬·대기 메시지는 남긴다). 그 뒤 since로 받는 사이 놓친 행을 메운다.
    /// 최신 페이지를 받지 못하면 false(창은 그대로). onReplaced: 창을 바꾼 바로 그 차례에(since를 기다리기 전에) 부른다.
    @discardableResult
    func jumpToLatest(_ chatId: String, onReplaced: (@MainActor () -> Void)? = nil) async -> Bool {
        let snapshot = syncCursors[chatId]
        do {
            let page = try await api.messages(chatId: chatId, since: nil, before: nil, after: nil, around: nil, limit: nil)
            noteSuccess()
            rewindCursor(chatId, to: snapshot)
            replaceWindow(chatId, with: page)
            onReplaced?()
            await open(chatId)
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    /// 검색 결과의 메시지를 창에 들인다: 이미 있으면 그대로 true, 아니면 around 한 번으로 창을 바꾼다(없는 메시지면 false).
    /// 구 서버면 loadUntil(이전 페이지를 거슬러 찾기)로 후퇴한다.
    func loadAround(messageId: String, in chatId: String) async -> Bool {
        func has() -> Bool { messages[chatId]?.contains { $0.id == messageId } == true }
        if has() { return true }
        if windows[chatId] == nil {
            guard await open(chatId) else { return false }
            if has() { return true }
        }
        guard windows[chatId]?.windowed == true else { return await loadUntil(messageId: messageId, in: chatId) }
        let snapshot = syncCursors[chatId]
        do {
            let page = try await api.messages(chatId: chatId, since: nil, before: nil, after: nil, around: messageId,
                                              limit: policy.page)
            noteSuccess()
            rewindCursor(chatId, to: snapshot)
            replaceWindow(chatId, with: page)
            await open(chatId)
            return has()
        } catch APIError.notFound {
            return false
        } catch {
            noteFailure(error)
            return false
        }
    }

    /// 대화를 떠날 때: 최신에 붙은 창은 최신 policy.page개 근처로 줄이고, 최신에 붙지 않은 창(hasNewer)은 지운다
    /// (다음에 열면 최신부터 받는다. resync도 그 대화를 돌지 않는다). 내 로컬·대기 메시지는 남긴다. 구 서버는 그대로.
    /// 음성 통화가 그 대화를 쓰는 중이면(holdsWindow) 그대로 둔다: 통화가 그 턴의 행을 창에서 찾아 따라 읽는다.
    /// seen: 목록이 보던 메시지(앵커). true면 돌아올 때 목록이 맨 아래에 서야 한다: 창을 지웠거나 보던 메시지가 잘렸다
    /// (남은 행이 없으면 목록이 옛 자리를 몰라 아무 데나 선다). ChatView가 떠나는 자리에서 바로 목록을 맨 아래로 세운다.
    @discardableResult
    func shrinkOnLeave(_ chatId: String, seen: String? = nil) -> Bool {
        guard holdsWindow?(chatId) != true, let w = windows[chatId], w.windowed, let list = messages[chatId] else { return false }
        if w.hasNewer {
            let mine = list.filter { $0.isLocal || $0.isQueued }
            messages[chatId] = mine.isEmpty ? nil : mine
            setWindow(chatId, nil)
            return true
        }
        let leave = ChatWindowPolicy(max: policy.page, keep: policy.page, page: policy.page, protect: 0)
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: leave, following: true)
        guard cut.dropTop > 0 else { return false }
        let kept = Array(list[cut.dropTop...])
        messages[chatId] = kept
        updateWindow(chatId) { $0.trimmed(to: kept, top: true, bottom: false) }
        return seen.map { id in !kept.contains { $0.id == id } } ?? false
    }

    /// 창을 이 페이지(최신·around)로 바꾼다. 내 로컬·대기 메시지는 남긴다.
    private func replaceWindow(_ chatId: String, with page: MessagesPage) {
        guard !deletedChatIds.contains(chatId) else { return }
        messages[chatId] = (messages[chatId] ?? []).filter { $0.isLocal || $0.isQueued }
        setWindow(chatId, ChatWindow(page: page, pageSize: Self.pageSize))
        for m in page.messages { upsert(m) }
        advanceCursor(chatId, past: page)
    }

    /// 창 페이지(before·after)를 붙인 뒤: 커서를 요청 전 값 이하로 되돌리고 since를 다시 돈다. 받는 사이
    /// (a) 동시 since(WS 재연결 resync)가 창 밖이라 버린 행을 커서 너머로 넘겼거나, (b) WS가 창 밖이라 버린 갱신의
    /// 옛 판을 페이지가 들고 왔을 수 있다. upsert는 더 새롭지 않은 행을 무시하므로 다시 받아도 안전하다.
    private func catchUp(_ chatId: String, since snapshot: String?) async {
        rewindCursor(chatId, to: snapshot)
        await open(chatId)
    }

    private func rewindCursor(_ chatId: String, to snapshot: String?) {
        guard let snapshot, let current = syncCursors[chatId] else { return }
        syncCursors[chatId] = min(current, snapshot)
    }

    /// 창 아닌 페이지(최신·around)를 받은 뒤 커서: 받은 행은 현재 값이라 그 updated_at까지는 다시 받지 않는다.
    /// 이미 더 앞선 커서면 그대로(되돌리지 않는다).
    private func advanceCursor(_ chatId: String, past page: MessagesPage) {
        let newest = page.messages.map(\.updatedAt).max() ?? ""
        syncCursors[chatId] = max(syncCursors[chatId] ?? "", newest)
    }

    private func setWindow(_ chatId: String, _ window: ChatWindow?) {
        windows[chatId] = window
        if window?.hasNewer != true, beyondWindow[chatId] != nil { beyondWindow[chatId] = nil }
        // 같은 값을 다시 넣어도 관찰자가 깨므로 바뀔 때만 쓴다.
        if olderAvailable.contains(chatId) != (window?.hasOlder == true) {
            if window?.hasOlder == true { olderAvailable.insert(chatId) } else { olderAvailable.remove(chatId) }
        }
        if newerAvailable.contains(chatId) != (window?.hasNewer == true) {
            if window?.hasNewer == true { newerAvailable.insert(chatId) } else { newerAvailable.remove(chatId) }
        }
    }

    private func updateWindow(_ chatId: String, _ change: (inout ChatWindow) -> Void) {
        guard var w = windows[chatId] else { return }
        change(&w)
        setWindow(chatId, w)
    }

    /// 검색 결과의 메시지를 보이게 한다: 이미 있으면 true, 없으면 한 페이지씩(최대 loadUntilMaxPages) 거슬러 찾는다.
    /// 끝까지 없거나 실패하면 false. 창 크기는 보지 않는다(구 서버의 loadAround 후퇴, 그리고 아직 창을 모르는 SwiftUI 화면).
    func loadUntil(messageId: String, in chatId: String) async -> Bool {
        func has() -> Bool { messages[chatId]?.contains { $0.id == messageId } == true }
        if has() { return true }
        // 스크롤로 시작된 loadOlder가 끝나길 기다렸다가 같은 구간을 겹쳐 받지 않게 자리를 잡는다.
        while loadingOlder.contains(chatId) {
            try? await Task.sleep(for: .milliseconds(20))
            if Task.isCancelled { return false }
        }
        loadingOlder.insert(chatId)
        defer { loadingOlder.remove(chatId) }
        if has() { return true }
        if windows[chatId] == nil, !(await open(chatId)) { return false }
        for _ in 0..<Self.loadUntilMaxPages {
            if has() { return true }
            guard olderAvailable.contains(chatId), let floor = windows[chatId]?.floor else { return false }
            do {
                try await fetchOlderPage(chatId, floor: floor)
                noteSuccess()
            } catch {
                noteFailure(error)
                return false
            }
        }
        return has()
    }

    // MARK: - 대화 관리

    /// 보관함 화면용 보관 대화 목록. 실패하면 nil.
    func archived() async -> [Conversation]? {
        do {
            let list = try await api.conversationsPage(archived: true).conversations
            archivedList = list
            noteSuccess()
            return list
        } catch {
            noteFailure(error)
            return nil
        }
    }

    /// 제목이나 본문 검색. 빈 검색어나 실패는 nil.
    func search(_ query: String) async -> SearchResults? {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return nil }
        do {
            var results = try await api.search(query: q)
            noteSuccess()
            results.conversations.removeAll { $0.secret || secretChatIds.contains($0.chatId) }
            results.messages.removeAll { secretChatIds.contains($0.chatId) }
            // 검색에서 연 보관 대화도 제목과 메뉴가 보이게 보관 목록에 합쳐 둔다.
            for c in results.conversations where c.isArchived && !archivedList.contains(where: { $0.chatId == c.chatId }) {
                archivedList.append(c)
            }
            for hit in results.messages { if let t = hit.title { searchTitles[hit.chatId] = t } }
            return results
        } catch {
            // 검색어가 바뀌어 취소된 요청은 연결 문제가 아니다.
            if !Task.isCancelled { noteFailure(error) }
            return nil
        }
    }

    /// 모델 목록을 받는다. refresh가 false면 이미 있는 목록을 그대로 쓴다.
    /// 못 받으면 있던 목록(없으면 nil)을 돌려준다.
    @discardableResult
    func loadCatalog(refresh: Bool = false) async -> ModelCatalog? {
        if let catalog, !refresh { return catalog }
        do {
            let c = try await api.models()
            catalog = c
            noteSuccess()
            return c
        } catch {
            if !(error is CancellationError) { noteFailure(error) }
            return catalog
        }
    }

    /// 대화의 프로필 이름(기본 프로필이면 nil).
    private func namedProfile(of chatId: String) -> String? {
        guard let name = conversation(chatId)?.profile, name != "default" else { return nil }
        return name
    }

    /// 이 대화가 쓰는 모델 목록. 프로필 대화는 그 프로필의 목록만(못 받았으면 nil, 기본 목록으로 대신하지 않는다).
    func catalog(for chatId: String) -> ModelCatalog? {
        catalog(forProfile: namedProfile(of: chatId))
    }

    /// 프로필(nil·"default" = 기본)의 모델 목록. 새 대화 화면이 고른 프로필로 쓴다.
    func catalog(forProfile name: String?) -> ModelCatalog? {
        guard let name, name != "default" else { return catalog }
        return profileCatalogs[name]
    }

    /// 이 대화가 쓰는 모델 목록을 받는다(`loadCatalog`와 같은 갱신 규칙, 프로필 대화는 프로필 목록).
    @discardableResult
    func loadCatalog(for chatId: String, refresh: Bool = false) async -> ModelCatalog? {
        await loadCatalog(forProfile: namedProfile(of: chatId), refresh: refresh)
    }

    /// 프로필(nil·"default" = 기본)의 모델 목록을 받는다. 기본은 GET /models, 이름 있는 프로필은 GET /profiles/{name}/models.
    @discardableResult
    func loadCatalog(forProfile name: String?, refresh: Bool = false) async -> ModelCatalog? {
        guard let name, name != "default" else { return await loadCatalog(refresh: refresh) }
        if let cached = profileCatalogs[name], !refresh { return cached }
        do {
            let c = try await api.profileModels(name: name)
            profileCatalogs[name] = c
            noteSuccess()
            return c
        } catch {
            if !(error is CancellationError) { noteFailure(error) }
            return profileCatalogs[name]
        }
    }

    /// 프로필 목록을 받는다. 실패하면 있던 목록을 그대로 둔다(옛 서버의 404도 같다: 프로필 표시 없음).
    func loadProfiles() async {
        do {
            profiles = try await api.profiles()
            profilesLoaded = true
        } catch {
            // 목록은 보조 정보라 연결 상태 판단은 대화 요청에 맡긴다.
        }
    }

    /// 서버가 대화별 프로필(M13)을 지원하는지: 프로필 목록에 app_chat이 온다. 아니면 프로필 표시를 하지 않는다.
    var profileChatSupported: Bool { profiles.contains { $0.appChat != nil } }

    /// 이름(nil = 기본)의 프로필 항목.
    func profile(named name: String?) -> ProfileSummary? {
        guard let name, name != "default" else { return profiles.first(where: \.isDefault) }
        return profiles.first { $0.name == name }
    }

    /// 이 대화를 이어 쓸 수 있는지(꺼진·지워진 프로필이면 읽기 전용).
    func profileAvailability(_ chatId: String) -> ProfileAvailability {
        guard let conv = conversation(chatId) else { return .available }
        return ProfileChat.availability(of: conv.profile, in: profiles, loaded: profilesLoaded)
    }

    /// 이 대화의 모델·추론 강도를 서버에서 받아 둔다. 못 받으면 nil.
    @discardableResult
    func settings(for chatId: String) async -> ChatSettings? {
        do {
            let s = try await api.settings(chatId: chatId)
            chatSettings[chatId] = s
            noteSuccess()
            return s
        } catch {
            if !(error is CancellationError) { noteFailure(error) }
            return nil
        }
    }

    /// 바꾼 설정을 낙관적으로 보여 주고 저장한다. 실패하면 이전 값으로 되돌리고, 서버가 값을 거절했으면(400)
    /// `저장 실패 · 입력 확인 필요`, 그 밖에는 `저장 실패 · 연결 확인 필요`.
    func updateSettings(_ new: ChatSettings, for chatId: String) async -> Bool {
        let old = chatSettings[chatId]
        var applied = new
        var rejected = false
        let ok = await mutate({ chatSettings[chatId] = new }, rollback: {
            // 그 사이 WS로 더 새 값이 왔으면 건드리지 않는다.
            if chatSettings[chatId] == new { chatSettings[chatId] = old }
        }) {
            do { applied = try await api.updateSettings(chatId: chatId, new) } catch {
                if case APIError.badRequest = error { rejected = true }
                throw error
            }
        }
        if ok {
            chatSettings[chatId] = applied
            lastMutationError = nil
            lastSuccessNotice = Self.settingsSavedMessage
        } else {
            lastSuccessNotice = nil
            lastMutationError = rejected ? Self.settingsRejectedMessage : Self.settingsFailedMessage
        }
        return ok
    }

    /// 목록이나 마지막으로 받은 보관 목록에서 대화를 찾는다.
    func conversation(_ chatId: String) -> Conversation? {
        conversations.first { $0.chatId == chatId } ?? archivedList.first { $0.chatId == chatId }
    }

    func rename(_ chatId: String, to title: String) async -> Bool {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !conversations.contains(where: { $0.chatId == chatId }),
           let k = archivedList.firstIndex(where: { $0.chatId == chatId }), !trimmed.isEmpty {
            let oldTitle = archivedList[k].title
            return await mutate({ archivedList[k].title = trimmed }, rollback: {
                if let j = archivedList.firstIndex(where: { $0.chatId == chatId }) { archivedList[j].title = oldTitle }
            }) {
                _ = try await api.updateConversation(chatId: chatId, title: trimmed, archived: nil, pinned: nil)
            }
        }
        guard !trimmed.isEmpty, let i = conversations.firstIndex(where: { $0.chatId == chatId }) else { return false }
        let oldTitle = conversations[i].title
        return await mutate({ conversations[i].title = trimmed }, rollback: {
            if let j = conversations.firstIndex(where: { $0.chatId == chatId }) { conversations[j].title = oldTitle }
        }) {
            _ = try await api.updateConversation(chatId: chatId, title: trimmed, archived: nil, pinned: nil)
        }
    }

    func setPinned(_ chatId: String, _ pinned: Bool, reportFailure: Bool = true) async -> Bool {
        guard let i = conversations.firstIndex(where: { $0.chatId == chatId }) else { return false }
        let wasPinned = conversations[i].pinned
        return await mutate(report: reportFailure, {
            var c = conversations.remove(at: i)
            c.pinned = pinned
            // 새로 고정한 대화는 고정 목록의 맨 위로(서버의 pinned_at 최신 순과 같다).
            conversations.insert(c, at: 0)
            conversations = Self.listOrder(conversations)
        }, rollback: {
            // 그 행만 원래 자리로: 그 사이 다른 행에 온 갱신은 건드리지 않는다.
            guard let j = conversations.firstIndex(where: { $0.chatId == chatId }) else { return }
            var c = conversations.remove(at: j)
            c.pinned = wasPinned
            conversations.insert(c, at: min(i, conversations.count))
        }) {
            _ = try await api.updateConversation(chatId: chatId, title: nil, archived: nil, pinned: pinned)
        }
    }

    /// 보관 해제는 보관함 화면에서만 부르므로 목록에 행이 없다: 보관 수만 줄이고 성공하면 목록을 다시 받는다.
    func setArchived(_ chatId: String, _ archived: Bool, reportFailure: Bool = true) async -> Bool {
        let row = conversations.firstIndex(where: { $0.chatId == chatId }).map { ($0, conversations[$0]) }
        // 보관 수는 실제로 바뀐 만큼만 조정한다(목록에 없는 대화를 보관해도 늘지 않는다).
        let delta = archived ? (row == nil ? 0 : 1) : -1
        let ok = await mutate(report: reportFailure, {
            if archived, row != nil { conversations.removeAll { $0.chatId == chatId } }
            adjustArchivedCount(delta)
        }, rollback: {
            if let (index, c) = row, !conversations.contains(where: { $0.chatId == chatId }) {
                conversations.insert(c, at: min(index, conversations.count))
            }
            adjustArchivedCount(-delta)
        }) {
            _ = try await api.updateConversation(chatId: chatId, title: nil, archived: archived, pinned: nil)
        }
        if ok, archived { onConversationRemoved?(chatId) }
        if ok, !archived {
            archivedList.removeAll { $0.chatId == chatId }
            await refresh()
        }
        return ok
    }

    /// fromArchive: 보관함 화면에서 지울 때 true(보관 수가 하나 준다).
    func delete(_ chatId: String, fromArchive: Bool = false, reportFailure: Bool = true) async -> Bool {
        let row = conversations.firstIndex(where: { $0.chatId == chatId }).map { ($0, conversations[$0]) }
        let savedMessages = messages[chatId]
        let delta = fromArchive ? -1 : 0
        let ok = await mutate(report: reportFailure, {
            conversations.removeAll { $0.chatId == chatId }
            messages[chatId] = nil
            deletedChatIds.insert(chatId)
            adjustArchivedCount(delta)
        }, rollback: {
            deletedChatIds.remove(chatId)
            if let (index, c) = row, !conversations.contains(where: { $0.chatId == chatId }) {
                conversations.insert(c, at: min(index, conversations.count))
            }
            messages[chatId] = savedMessages
            adjustArchivedCount(-delta)
        }) {
            do { try await api.deleteConversation(chatId: chatId) } catch APIError.notFound { /* 이미 지워졌다 */ }
        }
        if ok {
            archivedList.removeAll { $0.chatId == chatId }
            unlink(chatId)
            syncCursors[chatId] = nil
            setWindow(chatId, nil)
            stopTyping(chatId)
            onConversationRemoved?(chatId)
        }
        return ok
    }

    /// 지운 대화를 가리키는 이어짐 링크를 비운다(서버 목록도 그 링크를 null로 준다).
    private func unlink(_ chatId: String) {
        func clear(_ c: inout Conversation) {
            if c.continuedFrom?.chatId == chatId { c.continuedFrom = nil }
            if c.continuedTo?.chatId == chatId { c.continuedTo = nil }
        }
        for i in conversations.indices { clear(&conversations[i]) }
        for i in archivedList.indices { clear(&archivedList[i]) }
    }

    // MARK: - 다른 프로필로 이어 가기

    /// 대화를 그 프로필의 새 대화로 넘긴다. 성공하면 새 대화를 목록에 넣고, 원래 대화는 서버처럼 보관함으로 옮긴다
    /// (고정 해제, continued_to는 새 대화). 실패하면 시트에 보일 문구(배너는 쓰지 않는다).
    func handoff(_ chatId: String, to profile: String, clientHandoffId: String) async -> Result<Conversation, HandoffFailure> {
        do {
            let created = try await api.handoff(chatId: chatId, profile: profile, clientHandoffId: clientHandoffId)
            noteSuccess()
            let listed = conversations.contains { $0.chatId == chatId }
            if var source = conversation(chatId) {
                source.archived = 1
                source.pinned = false
                source.answering = false
                source.continuedTo = ChatLink(chatId: created.chatId, profile: created.profile)
                // 서버 보관 목록과 같은 최근 활동 순 자리(넘기기는 원래 대화의 활동 시각을 바꾸지 않는다).
                archivedList = Self.listOrder([source] + archivedList.filter { $0.chatId != chatId })
            }
            conversations = Self.listOrder([created] + conversations.filter { $0.chatId != chatId && $0.chatId != created.chatId })
            if listed { adjustArchivedCount(1) }
            return .success(created)
        } catch {
            noteFailure(error)
            return .failure(HandoffFailure(text: ProfileHandoff.failureText(error)))
        }
    }

    // MARK: - 그룹

    /// 그룹 고치기(바꾼 필드만 보낸다). 성공하면 목록의 그 행을 서버 값으로 맞춘다.
    func updateGroup(_ chatId: String, title: String?, facilitator: String?, members: [String]?,
                     planConfirm: Bool?) async -> Result<Conversation, GroupFailure> {
        do {
            let conv = try await api.updateGroup(chatId: chatId, title: title, facilitator: facilitator,
                                                 members: members, planConfirm: planConfirm)
            if let i = conversations.firstIndex(where: { $0.chatId == chatId }) {
                conversations[i].title = conv.title
                conversations[i].group = conv.group
            }
            noteSuccess()
            return .success(conv)
        } catch {
            noteFailure(error)
            return .failure(GroupFailure(text: GroupPresentation.failureText(error)))
        }
    }

    /// 선택한 대화들에 같은 동작을 차례로 한다. 성공한 것은 그대로 두고 실패한 것만 되돌리며, 실패 개수를 돌려준다.
    /// 오류 안내는 배치 전체에 한 번만 낸다(성공하면 이전 안내를 거둔다).
    func bulk(_ action: BulkAction, ids: [String]) async -> Int {
        var failed = 0
        for id in ids {
            guard let c = conversations.first(where: { $0.chatId == id }) else { continue }
            let ok: Bool
            switch action {
            case .pin:
                if c.pinned { continue }
                ok = await setPinned(id, true, reportFailure: false)
            case .unpin:
                if !c.pinned { continue }
                ok = await setPinned(id, false, reportFailure: false)
            case .archive: ok = await setArchived(id, true, reportFailure: false)
            case .delete: ok = await delete(id, reportFailure: false)
            }
            if !ok { failed += 1 }
        }
        lastMutationError = failed > 0 ? Self.bulkFailedMessage(failed) : nil
        return failed
    }

    static func bulkFailedMessage(_ count: Int) -> String { "\(count)개 변경 실패 · 연결 확인 필요" }

    /// 실패 안내를 거둔다(화면이 몇 초 보여 준 뒤 부른다).
    func clearMutationError() { lastMutationError = nil; lastSuccessNotice = nil }

    private func adjustArchivedCount(_ delta: Int) { archivedCount = max(0, archivedCount + delta) }

    /// 로컬을 먼저 고치고 서버에 보낸다. 실패하면 rollback이 바꾼 것만 되돌리고(그 사이 WS로 온 갱신은 남긴다) 오류를 남긴다.
    /// report가 false면 오류 문구를 건드리지 않는다(일괄 동작이 배치 전체에 한 번만 알린다).
    private func mutate(report: Bool = true, _ change: () -> Void, rollback: () -> Void,
                        _ call: () async throws -> Void) async -> Bool {
        change()
        do {
            try await call()
            if report { lastMutationError = nil }
            noteSuccess()
            return true
        } catch {
            rollback()
            if report { lastMutationError = Self.mutationFailedMessage }
            noteFailure(error)
            return false
        }
    }

    /// 고정된 대화는 현재 순서 그대로 맨 위, 나머지는 최근 활동 순(서버 목록과 같다).
    private static func listOrder(_ list: [Conversation]) -> [Conversation] {
        list.filter(\.pinned) + list.filter { !$0.pinned }.sorted { $0.lastActiveAt > $1.lastActiveAt }
    }

    // MARK: - 보내기

    /// 낙관적으로 먼저 보여 주고 보낸다. 새 대화(chatId nil)면 서버 라우터가 기존 대화로 보내거나(.sent의 autoRouted),
    /// 확신이 없으면 묻는다(.ask: 낙관적 메시지는 draft에 남는다).
    /// route를 생략하면 새 대화(chatId nil)일 때만 라우팅한다. false면 라우터를 거치지 않고 새 대화로 보낸다.
    /// profile: 새 대화를 이 프로필로 고정한다("default" = 기본). nil이면 서버가 자동 연결을 판단한다.
    /// via: 음성 통화에서 말로 보낸 메시지면 "voice". 다시 보내기·질문 답에도 같은 값을 보낸다(메시지에 남는다).
    /// settings: 새 대화를 이 모델·추론 강도로 시작한다(시크릿·기존 대화에는 보내지 않는다).
    /// secret: 새 대화를 시크릿으로 시작한다(라우터·프로필 고르기를 거치지 않는다. 서버가 시크릿 프로필로 고정한다).
    @discardableResult
    func send(text: String, attachments: [DraftAttachment] = [], in chatId: String?, route: Bool? = nil,
              profile: String? = nil, via: String? = nil, settings: ChatSettings? = nil,
              secret: Bool = false) async -> SendOutcome {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || !attachments.isEmpty else { return .failed }
        let clientMsgId = UUID().uuidString
        var local = ChatMessage(id: clientMsgId, chatId: chatId ?? Self.draftChatId, role: .user, content: trimmed,
                                status: .final, createdAt: "", updatedAt: "", clientMsgId: clientMsgId)
        local.via = via
        local.attachments = attachments.map(\.asAttachment)
        if !attachments.isEmpty { drafts[clientMsgId] = attachments }
        let secret = secret && chatId == nil
        if secret { draftSecrets.insert(clientMsgId) }
        if chatId == nil, !secret, let profile { draftProfiles[clientMsgId] = profile }
        if chatId == nil, !secret, let settings { draftSettings[clientMsgId] = settings }
        messages[local.chatId, default: []].append(local)
        return await deliver(local, to: chatId, route: !secret && (route ?? (chatId == nil)))
    }

    /// 음성 통화 시작·끝 표시를 남긴다(event: "start" | "end", 끝은 걸린 초). 서버가 남긴 시스템 메시지를 바로 넣는다.
    /// 같은 call_id·event를 다시 보내도 서버는 한 번만 남긴다. 실패하면 false(통화는 그대로 이어진다).
    @discardableResult
    func postCallMarker(chatId: String, event: String, callId: String, durationS: Int? = nil) async -> Bool {
        do {
            let marker = try await api.callMarker(chatId: chatId, event: event, callId: callId, durationS: durationS)
            upsert(marker)
            noteSuccess()
            return true
        } catch {
            noteFailure(error)
            return false
        }
    }

    /// 사용자에게 알릴 결과 문구를 배너로 띄운다(첨부 검사 실패 등).
    func report(_ message: String) { lastMutationError = message }

    /// 사용자가 방금 시작한 대화를 알린다(onUserStartedConversation). 프로필은 서버 응답이 준 값, 없으면 목록의 값.
    /// 보내기 밖에서 대화를 만든 쪽(편지함 후속 대화)도 목록을 받은 뒤 부른다.
    func noteUserStarted(_ chatId: String, profile: String? = nil) {
        onUserStartedConversation?(chatId, profile ?? conversation(chatId)?.profile)
    }

    /// 이 첨부의 원본을 임시 폴더(첨부 id별 한 폴더)에 원래 이름으로 저장해 QuickLook이 열 URL을 돌려준다.
    /// 같은 첨부를 동시에 눌러도 한 번만 받는다. 받지 못하면 `불러오기 실패`를 알리고 nil.
    func localFile(for attachment: Attachment) async -> URL? {
        let task: Task<URL?, Never>
        if let running = fileTasks[attachment.id] {
            task = running
        } else {
            let draftData = drafts.values.joined().first { $0.id.uuidString == attachment.id }?.data
            task = Task { [api] in await Self.materialize(attachment, draftData: draftData, api: api) }
            fileTasks[attachment.id] = task
        }
        let url = await task.value
        fileTasks[attachment.id] = nil
        if url == nil { lastMutationError = Self.loadFailedMessage }
        return url
    }

    nonisolated private static func materialize(_ attachment: Attachment, draftData: Data?, api: HermesAPI) async -> URL? {
        let name = (attachment.name as NSString).lastPathComponent
        let dir = attachmentsTempDir.appendingPathComponent(attachment.id.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
        let url = dir.appendingPathComponent(name.isEmpty ? "file" : name)
        if FileManager.default.fileExists(atPath: url.path) { return url }
        var bytes = draftData
        if bytes == nil { bytes = try? await api.attachmentData(id: attachment.id) }
        guard let data = bytes else { return nil }
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)  // 중간에 끊겨도 반쪽 파일이 "이미 받음"으로 남지 않게
            return url
        } catch { return nil }
    }

    nonisolated private static var attachmentsTempDir: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("attachments", isDirectory: true)
    }

    /// 하루 넘은 임시 첨부 폴더를 지운다(시작할 때).
    nonisolated private static func cleanOldAttachmentFiles() {
        Task.detached(priority: .background) {
            let fm = FileManager.default
            let cutoff = Date().addingTimeInterval(-24 * 3600)
            let dirs = (try? fm.contentsOfDirectory(at: attachmentsTempDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for dir in dirs {
                let modified = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                if let modified, modified < cutoff { try? fm.removeItem(at: dir) }
            }
        }
    }

    /// 실패한 메시지를 같은 client_msg_id로 다시 보낸다(서버가 중복을 막고, Hermes 전달에 실패한 것만 다시 넘긴다).
    /// 새 대화의 메시지는 다시 라우팅한다.
    @discardableResult
    func retry(_ messageId: String) async -> SendOutcome {
        guard case let (key, index)? = locate(messageId), var local = messages[key]?[index],
              local.isLocal || local.dispatchState == "failed" else { return .failed }
        local.status = .final
        messages[key]?[index] = local
        let target = local.chatId == Self.draftChatId ? nil : local.chatId
        return await deliver(local, to: target, route: target == nil)
    }

    /// 새 대화 칩에서 사용자가 프로필을 골랐다: 서버가 프로필을 거절해 남은 메시지를 그 프로필로 다시 보낸다.
    /// 다른 까닭으로 못 보낸 메시지는 처음 고른 프로필을 지킨다.
    func rechooseProfile(_ choice: NewChatChoice) {
        for id in profileRejected {
            draftProfiles[id] = choice.profile
            draftSettings[id] = NewChatModel.requestSettings(choice.settings)
        }
    }

    /// 칩에서 모델만 바꿨다: 거절된 메시지 가운데 칩과 같은 프로필로 갈 것에만 쓴다(프로필은 건드리지 않는다).
    func rechooseModel(_ choice: NewChatChoice) {
        for id in profileRejected where draftProfiles[id] == choice.profile {
            draftSettings[id] = NewChatModel.requestSettings(choice.settings)
        }
    }

    /// ask에 대한 답: chatId가 있으면 그 대화로, nil이면 새 대화로(라우팅 없이) 같은 client_msg_id를 다시 보낸다.
    @discardableResult
    func confirmRoute(_ localId: String, continueIn chatId: String?) async -> SendOutcome {
        // 결과와 상관없이 질문은 끝난다. 보내기에 실패하면 메시지가 실패로 남아 다시 보내기(재라우팅)로 이어진다.
        pendingAsks[localId] = nil
        guard case let (key, index)? = locate(localId), let local = messages[key]?[index], local.isLocal else {
            return .failed
        }
        return await deliver(local, to: chatId, route: false)
    }

    /// 프로필 질문에 대한 답: 고른 프로필(기본은 "default")로 같은 client_msg_id를 다시 보낸다(서버는 두 라우터를 건너뛴다).
    @discardableResult
    func confirmProfile(_ localId: String, profile: String) async -> SendOutcome {
        pendingProfileAsks[localId] = nil
        guard case let (key, index)? = locate(localId), let local = messages[key]?[index], local.isLocal else {
            return .failed
        }
        draftProfiles[localId] = profile
        // 자동에서 고른 모델은 기본 프로필의 목록에서 왔다: 기본을 고르면 두고, 다른 프로필이면 버린다.
        if profile != "default" { draftSettings[localId] = nil }
        return await deliver(local, to: nil, route: false)
    }

    /// 자동 라우팅을 되돌려 메시지를 새 대화로 옮기고, 그 chat_id를 돌려준다. 실패하면 nil.
    /// client_msg_id는 메시지마다 고정이라 응답을 놓치고 다시 눌러도 서버가 한 번만 옮긴다.
    func undoRoute(_ messageId: String) async -> String? {
        do {
            let resp = try await api.undoRoute(messageId: messageId, clientMsgId: "undo-\(messageId)")
            guard let chatId = resp.chatId, let message = resp.message else { return nil }
            upsert(message)
            noteSuccess()
            await refresh()
            noteUserStarted(chatId, profile: resp.profile)
            return chatId
        } catch {
            noteFailure(error)
            return nil
        }
    }

    /// 아직 올라가지 않은(대기·실패) 첨부를 하나씩 올린다. 올라간 것은 건너뛴다(다시 보내기가 실패한 것만 올리는 이유).
    /// 실패하면 그 첨부를 .failed로 두고 던진다. 모두 올라가면 서버 첨부 id를 순서대로 돌려준다.
    private func uploadDrafts(of messageId: String) async throws -> [String] {
        var ids: [String] = []
        for draft in drafts[messageId] ?? [] {
            if case .uploaded(let id) = draft.state { ids.append(id); continue }
            setDraftState(.uploading(0), draft.id, of: messageId)
            do {
                let throttle = ProgressThrottle()
                let uploaded = try await api.upload(draft) { [weak self] fraction in
                    guard throttle.shouldReport(fraction) else { return }
                    Task { @MainActor in self?.setProgress(fraction, draft.id, of: messageId) }
                }
                if draft.isImage { await images.prime(uploaded.id, data: draft.data) }
                setDraftState(.uploaded(uploaded.id), draft.id, of: messageId)
                ids.append(uploaded.id)
            } catch {
                setDraftState(.failed, draft.id, of: messageId)
                throw error
            }
        }
        return ids
    }

    private func setDraftState(_ state: DraftAttachment.State, _ draftId: UUID, of messageId: String) {
        guard let i = drafts[messageId]?.firstIndex(where: { $0.id == draftId }) else { return }
        drafts[messageId]?[i].state = state
    }

    /// 진행률은 아직 올리는 중일 때만 반영한다(늦게 도착한 값이 끝난·실패한 상태를 덮지 않게).
    private func setProgress(_ fraction: Double, _ draftId: UUID, of messageId: String) {
        guard let i = drafts[messageId]?.firstIndex(where: { $0.id == draftId }),
              case .uploading = drafts[messageId]?[i].state else { return }
        drafts[messageId]?[i].state = .uploading(fraction)
    }

    private func deliver(_ local: ChatMessage, to target: String?, route: Bool) async -> SendOutcome {
        profileRejected.remove(local.id)  // 이번 결과로 다시 정한다: 가는 중이거나 다른 까닭으로 실패하면 칩을 따라가지 않는다
        // 보낸 내 메시지는 언제나 최신 끝에 보여야 한다: 최신에 붙지 않은 창이면 먼저 최신으로 바꾼다(로컬은 남는다).
        // 최신을 받지 못하면 보내지 않고 실패로 둔다(옛 구간 끝에 붙지 않게). 다시 보내기가 같은 길을 다시 탄다.
        if let target, hasNewer(target), await !jumpToLatest(target) || hasNewer(target) {
            if case let (key, index)? = locate(local.id), messages[key]?[index].isLocal == true {
                messages[key]?[index].status = .failed
            }
            return .failed
        }
        let secret = target == nil && draftSecrets.contains(local.id)
        if secret {
            secretSendsInFlight += 1
            // 앱 시작 때의 시크릿 전체 삭제가 아직 가는 중이면 끝난 뒤에 만든다(새 대화가 함께 지워지지 않게).
            await secretSweep?.value
        }
        defer { if secret { secretSendsInFlight -= 1 } }
        do {
            let attachmentIds = try await uploadDrafts(of: local.id)
            let resp = try await api.send(chatId: target, text: local.content,
                                          clientMsgId: local.clientMsgId ?? local.id, route: route && !secret,
                                          attachmentIds: attachmentIds,
                                          profile: target == nil && !secret ? draftProfiles[local.id] : nil, via: local.via,
                                          secret: secret, settings: target == nil && !secret ? draftSettings[local.id] : nil)
            noteSuccess()
            guard let chatId = resp.chatId, let message = resp.message else {
                // ask: 서버는 아무것도 저장하지 않았다. 낙관적 메시지를 그대로 두고 후보를 알린다.
                if resp.profileRoute == "asked", let names = resp.profileCandidates, !names.isEmpty {
                    pendingProfileAsks[local.id] = names
                    // 후보의 표시 이름·아이콘을 보이려고 목록을 새로 받는다(그 사이 켠 프로필일 수 있다).
                    if names.contains(where: { profile(named: $0) == nil }) { await loadProfiles() }
                    return .askProfile(names, localId: local.id)
                }
                guard let candidate = resp.candidate else { throw APIError.server(200) }
                pendingAsks[local.id] = candidate
                return .ask(candidate, localId: local.id)
            }
            // 시크릿 대화는 목록에 넣지 않는다: 먼저 표시해 두어 목록을 다시 받지 않고(touch 실패) 이벤트도 목록을 건드리지 않게 한다.
            if secret {
                secretChatIds.insert(chatId)
                draftSecrets.remove(local.id)
            }
            // 서버는 새로 만든 대화에만 고른 모델을 쓴다: 그 대화의 칩이 설정을 다시 받기 전에도 고른 값을 보인다.
            // 고른 프로필(chosen)일 때만: 자동으로 정한 프로필은 그 프로필의 기본으로 바뀌었을 수 있어 서버 값을 받는다.
            if let chosen = draftSettings.removeValue(forKey: local.id), target == nil, resp.routed == "new",
               resp.profileRoute == "chosen" {
                chatSettings[chatId] = chosen
            }
            if chatId != local.chatId { remove(local.id, from: local.chatId) }
            upsert(message)
            // 시크릿은 푸시 대상이 아니라 알림 권한을 묻는 계기로 쓰지 않는다.
            if !secretChatIds.contains(chatId) { onMessageSent?() }
            drafts[local.id] = nil
            draftProfiles[local.id] = nil
            if !secretChatIds.contains(chatId), !touchConversation(with: message, created: true) { await refresh() }
            // 새 대화 자리(draft)에서 보낸 메시지: 새 대화든 자동 연결·`이어가기`로 들어간 기존 대화든 사용자가 방금 시작했다.
            // 시크릿은 목록 칩·알림 같은 바깥 반응을 일으키지 않는다.
            if local.chatId == Self.draftChatId, !secret { noteUserStarted(chatId, profile: resp.profile) }
            let profileAuto = resp.profileRoute == "auto" ? resp.profile : nil
            return .sent(chatId: chatId, messageId: message.id, autoRouted: resp.candidate, profileAuto: profileAuto)
        } catch APIError.secretProfileMissing where secret {
            // 시크릿 프로필이 없다: 낙관적 메시지를 지우고 글·첨부를 돌려준다(화면이 입력창에 되돌리고 일반으로 바꾼다).
            let attachments = takeBack(local)
            draftSecrets.remove(local.id)
            lastMutationError = Self.secretProfileMissingMessage
            return .secretUnavailable(text: local.content, attachments: attachments)
        } catch APIError.badRequest(let reason) where target == nil && draftSettings[local.id] != nil
                    && Self.settingsRejections.contains(reason) {
            // 고른 모델·강도를 서버가 거절했다(그 사이 목록에서 빠짐 등): 보내지 않은 채 글·첨부를 돌려주고 다시 고르게 한다.
            let profile = draftProfiles[local.id]
            let attachments = takeBack(local)
            lastMutationError = Self.settingsRejectedOnSendMessage
            return .settingsRejected(text: local.content, attachments: attachments, profile: profile)
        } catch {
            if case let (key, index)? = locate(local.id), messages[key]?[index].isLocal == true {
                messages[key]?[index].status = .failed
            }
            noteFailure(error)
            // 고른 프로필을 쓸 수 없다(꺼짐·지워짐·서버가 아직 모름): 말없이 `자동`으로 바꾸지 않고 알린다. 다시 보내기는 같은
            // 프로필로 가고, 칩에서 다시 고르면(rechoose) 그 프로필로 간다. 고를 수 있는 목록을 새로 받는다.
            if target == nil, draftProfiles[local.id] != nil,
               case .badRequest("profile not available") = error as? APIError {
                profileRejected.insert(local.id)
                lastMutationError = ProfileChat.chosenRejected
                await loadProfiles()
            }
            return .failed
        }
    }

    /// 보내지 못한 낙관적 메시지를 지우고 그 첨부를 다시 보낼 수 있는 상태로 돌려준다(입력창에 되돌릴 때).
    private func takeBack(_ local: ChatMessage) -> [DraftAttachment] {
        let attachments = (drafts[local.id] ?? []).map { draft -> DraftAttachment in
            var d = draft
            d.state = .pending
            return d
        }
        remove(local.id, from: local.chatId)
        drafts[local.id] = nil
        return attachments
    }

    // MARK: - 시크릿 대화

    static let secretProfileMissingMessage = "시크릿 프로필 없음"
    /// 첫 메시지의 모델·추론 강도를 서버가 거절한 이유(POST /messages 400 error).
    /// "model settings unavailable": 서버가 모델 목록을 읽지 못해 확인하지 못함(다시 고르거나 기본으로 보내면 된다).
    static let settingsRejections: Set<String> = ["unknown model", "reasoning not offered by this model",
                                                  "model settings unavailable"]
    static let settingsRejectedOnSendMessage = "모델 설정 실패 · 다시 선택 필요"

    /// 이 기기가 시작한 시크릿 대화인지.
    func isSecret(_ chatId: String) -> Bool { secretChatIds.contains(chatId) }

    func clearSecretNotice() { secretNotice = nil }

    /// 화면을 떠난 시크릿 대화를 지운다(확인 없이). 이 기기의 메시지·창·사진 캐시·임시 첨부는 바로 버리고,
    /// 먼저 멈춘 뒤(답이 없으면 서버가 무시한다) 서버에 삭제를 보낸다. 성공하면 `시크릿 대화 삭제됨`, 실패하면 다음 활성화 때 다시 보낸다.
    @discardableResult
    func purgeSecret(_ chatId: String) async -> Bool {
        guard secretChatIds.contains(chatId), !deletedChatIds.contains(chatId) || pendingSecretDeletes.contains(chatId) else {
            return true
        }
        forgetLocally(chatId)
        // 답이 만들어지는 중인지 이 기기가 다 알 수는 없다(이벤트를 놓쳤을 수 있다): 늘 먼저 멈춘 뒤 지운다.
        _ = try? await api.stop(chatId: chatId)
        let ok = await deleteSecretOnServer(chatId)
        secretNotice = ok ? .deleted : .deleteFailed
        return ok
    }

    /// 첫 메시지 전·가는 중에 떠난 시크릿 새 대화: 새 대화 자리에 남은 시크릿 낙관적 메시지와 첨부를 버린다.
    /// 가는 중이던 요청이 나중에 대화를 만들면 화면 쪽(AppNavigation)이 그 대화를 지운다.
    func discardSecretDraft() {
        for id in draftSecrets {
            remove(id, from: Self.draftChatId)
            drafts[id] = nil
            pendingAsks[id] = nil
            pendingProfileAsks[id] = nil
        }
        draftSecrets.removeAll()
    }

    /// 앱 시작 때 한 번: 지난 실행에서 남은 시크릿 대화를 서버에서 모두 지운다.
    func beginSecretSweep() {
        secretSweep = Task { await sweepSecrets() }
    }

    /// 앱이 다시 앞으로 왔을 때: 실패한 시크릿 삭제를 다시 보낸다. 전체 삭제는 지금 열린 시크릿 대화가 없을 때만 다시 한다.
    func retrySecretCleanup() async {
        await secretSweep?.value
        for id in pendingSecretDeletes { _ = await deleteSecretOnServer(id) }
        let live = secretChatIds.subtracting(deletedChatIds)
        guard secretSweepPending, live.isEmpty, draftSecrets.isEmpty, secretSendsInFlight == 0 else { return }
        beginSecretSweep()
        await secretSweep?.value
    }

    private func sweepSecrets() async {
        do {
            _ = try await api.deleteSecretConversations()
            secretSweepPending = false
        } catch APIError.notFound {
            secretSweepPending = false  // 시크릿을 모르는 옛 서버: 지울 것이 없다
        } catch {
            secretSweepPending = true
        }
    }

    private func deleteSecretOnServer(_ chatId: String) async -> Bool {
        do {
            do { try await api.deleteConversation(chatId: chatId) } catch APIError.notFound { /* 이미 지워졌다 */ }
            pendingSecretDeletes.remove(chatId)
            noteSuccess()
            return true
        } catch {
            pendingSecretDeletes.insert(chatId)
            noteFailure(error)
            return false
        }
    }

    /// 이 기기에서 그 대화의 흔적(메시지·창·커서·설정·사진 캐시·임시 첨부 파일)을 버린다. 늦게 온 이벤트는 deletedChatIds가 막는다.
    private func forgetLocally(_ chatId: String) {
        let attachmentIds = (messages[chatId] ?? []).flatMap(\.attachments).map(\.id)
        messages[chatId] = nil
        deletedChatIds.insert(chatId)
        syncCursors[chatId] = nil
        setWindow(chatId, nil)
        beyondWindow[chatId] = nil
        stopTyping(chatId)
        chatSettings[chatId] = nil
        answeringEndedAt[chatId] = nil
        guard !attachmentIds.isEmpty else { return }
        images.forget(attachmentIds)
        Task.detached(priority: .utility) {
            for id in attachmentIds {
                let dir = Self.attachmentsTempDir.appendingPathComponent(id.replacingOccurrences(of: "/", with: "_"), isDirectory: true)
                try? FileManager.default.removeItem(at: dir)
            }
        }
    }

    // MARK: - 멈추기와 대기열

    /// 진행 중인 답변을 멈춘다. 멈춘 결과(중단된 답변·시스템 줄)는 WS로 들어온다. 멈출 턴이 없었거나 실패하면 false.
    /// 멈출 턴이 없었거나(false) 실패하면 lastMutationError로 알린다. report: false면 알리지 않는다(통화가 새 말 앞에서 멈출 때).
    @discardableResult
    func stop(_ chatId: String, report: Bool = true) async -> Bool {
        do {
            let stopped = try await api.stop(chatId: chatId)
            noteSuccess()
            if report { lastMutationError = stopped ? nil : Self.nothingToStopMessage }
            return stopped
        } catch {
            if report { lastMutationError = Self.stopFailedMessage }
            noteFailure(error)
            return false
        }
    }

    /// 멈추기를 누를 수 있나: 답변 중이고, 내 마지막 메시지가 아직 서버에 가는 중이 아니다
    /// (그때 멈추기가 먼저 도착하면 멈출 턴이 없어 무시된다).
    func canStop(_ chatId: String) -> Bool {
        guard isAnswering(chatId) else { return false }
        let last = messages[chatId]?.last { ($0.role == .user || $0.role == .assistant) && !$0.isQueued }
        return !(last?.isLocal == true && last?.status != .failed)
    }

    /// 대기 중인 메시지를 취소한다. 이미 전달됐으면(409) 메시지를 남기고 안내만 한다.
    func cancelQueued(_ messageId: String) async -> Bool {
        do {
            try await api.cancelQueued(messageId: messageId)
            removeEverywhere(messageId)
            lastMutationError = nil
            noteSuccess()
            return true
        } catch APIError.conflict {
            lastMutationError = Self.alreadySentMessage
            return false
        } catch APIError.notFound {
            removeEverywhere(messageId)  // 이미 지워졌다
            return true
        } catch {
            lastMutationError = Self.mutationFailedMessage
            noteFailure(error)
            return false
        }
    }

    private func removeEverywhere(_ messageId: String) {
        if case let (key, _)? = locate(messageId) { remove(messageId, from: key) }
    }

    // MARK: - 실시간

    func apply(_ event: ServerEvent) {
        switch event {
        case .messageCreated(let m) where !deletedChatIds.contains(m.chatId):
            receive(m, created: true)
        case .messageUpdated(let m) where !deletedChatIds.contains(m.chatId):
            receive(m, created: false)
        case .messageDeleted(let id, let chatId) where !deletedChatIds.contains(chatId):
            remove(id, from: chatId)
        case .typing(let chatId) where !deletedChatIds.contains(chatId):
            startTyping(chatId)
        case .messageCreated, .messageUpdated, .messageDeleted, .typing:
            break  // 지운 대화
        case .typingStopped(let chatId):
            // 8초 타이머는 이 이벤트를 놓쳤을 때(끊김, 예전 플러그인)만 쓰인다. 코어는 턴 중간에도 한 번 보낸다(실서버에서는
            // 질문 직후, 답이 나오기 전): 아직 답이 하나도 없으면 입력 중 표시만 내리고 턴은 다음 틱까지 열어 둔다.
            if awaitsFirstAnswer(chatId) { hideTyping(chatId) } else { stopTyping(chatId) }
            onChatChange?(.typingStopped(chatId: chatId))
        case .conversationUpdated(let chatId, let settings) where !deletedChatIds.contains(chatId):
            chatSettings[chatId] = settings
            if let i = conversations.firstIndex(where: { $0.chatId == chatId }) {
                conversations[i].model = settings.model
                conversations[i].reasoning = settings.reasoning
            }
        case .conversationUpdated:
            break
        case .conversationTitle(let chatId, let title) where !deletedChatIds.contains(chatId) && !secretChatIds.contains(chatId):
            // 화면의 제목 편집 칸(titleDraft)은 편집을 시작할 때 한 번 채워지므로 여기서 바뀌지 않는다.
            if let i = conversations.firstIndex(where: { $0.chatId == chatId }) { conversations[i].title = title }
            if searchTitles[chatId] != nil { searchTitles[chatId] = title }
        case .conversationTitle:
            break
        case .groupUpdated(let chatId, let state) where !deletedChatIds.contains(chatId):
            if let i = conversations.firstIndex(where: { $0.chatId == chatId }), conversations[i].group != nil {
                conversations[i].group?.requestState = state
            }
        case .groupUpdated:
            break
        case .inboxCreated, .inboxRead, .inboxUnread, .inboxDeleted, .promptCreated, .promptResolved, .promptUpdated:
            onInboxEvent?(event)
        case .roomUpdated, .roomDeleted, .roomsStatus:
            onRoomEvent?(event)
        case .unknown:
            break
        }
    }

    /// WS를 붙인다(이미 붙어 있으면 그대로). 연결될 때마다 resync한다.
    func start() {
        guard streamTask == nil else { return }
        let api = api
        let stream = EventStream { try await api.webSocketRequest() }
        streamTask = Task { [weak self] in
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await stream.run() }
                group.addTask {
                    for await state in stream.states { await self?.connectionChanged(state) }
                }
                group.addTask {
                    for await event in stream.events { await self?.apply(event) }
                }
            }
        }
    }

    func stop() {
        streamTask?.cancel()
        streamTask = nil
    }

    /// 설정(서버 주소·토큰)이 바뀌었을 때 처음부터 다시 붙는다.
    func reconnect() async {
        stop()
        streamState = .connecting
        connection = .connecting
        start()
        await refresh()
    }

    private func connectionChanged(_ state: ConnectionState) async {
        streamState = state
        connection = state
        if state == .connected {
            await resync()
            await loadProfiles()
            await onConnected?()
        }
    }

    // MARK: - 내부

    private func receive(_ m: ChatMessage, created: Bool) {
        upsert(m)
        // 창 아래 밖이라 창에 넣지 않은 행(자른 스트리밍 답의 갱신, 창 밖에서 시작한 새 답): 답변 중 판단에 쓴다.
        if windows[m.chatId]?.hasNewer == true, Self.decidesAnswering(m),
           messages[m.chatId]?.contains(where: { $0.id == m.id }) != true {
            noteBeyondWindow(m.chatId, m)
        }
        if (m.role == .assistant && m.status != .streaming) || m.isStopLine { answeringEndedAt[m.chatId] = .now }
        // 처음 보는 대화는 생성 이벤트에서 한 번만 목록을 다시 받는다(스트리밍 갱신마다 받지 않게).
        if !secretChatIds.contains(m.chatId), !touchConversation(with: m, created: created), created { Task { await refresh() } }
        // 프로필을 쓸 수 없어 전달 실패: 꺼짐·없음을 보이려고 프로필 목록을 새로 받는다.
        if m.dispatchError == ProfileChat.unavailableCode { Task { await loadProfiles() } }
        if m.isStopLine {
            stopTyping(m.chatId)
        } else if m.role == .assistant {
            // 답이 오면 입력 중 표시는 내리지만 턴은 닫지 않는다(중간 답일 수 있다). 턴은 typing.stopped에서 닫는다
            // (끝 이벤트가 없는 예전 플러그인은 마지막 틱 뒤 typingTimeout).
            hideTyping(m.chatId)
        }
    }

    private func noteSuccess() {
        if connection == .offline || connection == .unauthorized { connection = streamState }
    }

    /// 취소(CancellationError)는 APIError가 아니라 연결 상태를 바꾸지 않는다.
    private func noteFailure(_ error: Error) {
        switch error as? APIError {
        case .unreachable: connection = .offline
        case .unauthorized: connection = .unauthorized
        default: break
        }
    }

    private func upsert(_ m: ChatMessage) {
        // 지운 대화의 행(늦게 온 응답·페이지)은 버린다.
        guard !deletedChatIds.contains(m.chatId) else { return }
        var list = messages[m.chatId] ?? []
        if let i = list.firstIndex(where: { $0.id == m.id }) {
            guard m.updatedAt >= list[i].updatedAt else { return }
            // 창에 남은 내 대기 메시지가 넘겨지면 서버가 created_at을 넘긴 시각으로 바꾼다. 최신에 붙지 않은 창(hasNewer)에서
            // 그 시각이 ceiling 뒤면 사이의 행 없이 창 끝에 붙으므로 뺀다: loadNewer(after)가 제자리로 다시 가져온다.
            if !m.isLocal, !m.isQueued, let w = windows[m.chatId], w.windowed, w.hasNewer, let ceiling = w.ceiling,
               m.createdAt > ceiling {
                list.remove(at: i)
            } else {
                list[i] = m
            }
        } else if let cid = m.clientMsgId, let i = list.firstIndex(where: { $0.isLocal && $0.clientMsgId == cid }) {
            list[i] = m
            // 서버 메시지가 이어받는다. 올리는 중이면 deliver가 끝까지 가서 정리하므로 올라가지 않은 첨부는 남긴다.
            if drafts[cid]?.allSatisfy({ if case .uploaded = $0.state { true } else { false } }) == true { drafts[cid] = nil }
        } else {
            // 창 밖(floor 앞·ceiling 뒤)의 새 행은 넣지 않는다: 그 구간은 before/after가 빈틈 없이 준다.
            if let window = windows[m.chatId], !window.admits(m, known: false) { return }
            list.append(m)
        }
        messages[m.chatId] = Self.ordered(list)
        onChatChange?(.message(m))
    }

    /// 서버 메시지는 created_at 순, 그 뒤에 대기 중인 내 메시지(보낸 순서), 맨 뒤에 아직 확인 안 된 내 메시지.
    /// 대기 메시지는 진행 중인 턴의 답보다 먼저 보냈어도 답 아래에 둔다(넘겨지면 서버가 created_at을 넘긴 시각으로 바꾼다).
    nonisolated static func ordered(_ list: [ChatMessage]) -> [ChatMessage] {
        let byCreated: (ChatMessage, ChatMessage) -> Bool = { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
        let confirmed = list.filter { !$0.isLocal && !$0.isQueued }.sorted(by: byCreated)
        let queued = list.filter { !$0.isLocal && $0.isQueued }.sorted(by: byCreated)
        return confirmed + queued + list.filter(\.isLocal)
    }

    private func locate(_ messageId: String) -> (String, Int)? {
        for (key, list) in messages {
            if let i = list.firstIndex(where: { $0.id == messageId }) { return (key, i) }
        }
        return nil
    }

    private func remove(_ messageId: String, from key: String) {
        drafts[messageId] = nil
        draftProfiles[messageId] = nil
        profileRejected.remove(messageId)
        draftSettings[messageId] = nil
        messages[key]?.removeAll { $0.id == messageId }
        if key == Self.draftChatId, messages[key]?.isEmpty == true { messages[key] = nil }
    }

    /// 목록의 마지막 메시지·시각을 갱신한다. 미리보기는 서버와 같이 완료된 user/assistant 행만 쓴다.
    /// 보관된 채로 남는 보관 대화(다른 프로필로 넘긴 원래 대화, 또는 내 메시지가 아닌 행)는 보관 목록의 행을 고친다.
    /// 목록에 없는 대화, 또는 내 메시지로 서버가 보관을 푼 대화면 false(호출한 쪽이 목록을 다시 받는다).
    @discardableResult
    private func touchConversation(with m: ChatMessage, created: Bool) -> Bool {
        if let i = conversations.firstIndex(where: { $0.chatId == m.chatId }) {
            Self.touch(&conversations[i], with: m, created: created)
            conversations = Self.listOrder(conversations)
            return true
        }
        // 서버는 넘긴 적 없는 보관 대화에 내 메시지가 오면 보관을 푼다(store.add_message와 같은 조건).
        guard let i = archivedList.firstIndex(where: { $0.chatId == m.chatId }),
              archivedList[i].continuedTo != nil || m.role != .user else { return false }
        Self.touch(&archivedList[i], with: m, created: created)
        archivedList = Self.listOrder(archivedList)
        return true
    }

    private static func touch(_ c: inout Conversation, with m: ChatMessage, created: Bool) {
        if created, m.createdAt >= c.lastActiveAt { c.lastActiveAt = m.createdAt }
        if m.role == .user || m.role == .assistant, m.status != .streaming, m.createdAt >= c.lastMessageAt ?? "" {
            c.lastMessage = String(m.content.prefix(previewLength))
            c.lastMessageAt = m.createdAt
        }
        if m.role == .assistant { c.answering = m.status == .streaming }
        if m.isStopLine { c.answering = false }
    }

    private func startTyping(_ chatId: String) {
        typingChatIds.insert(chatId)
        typingTimers[chatId]?.cancel()
        typingTimers[chatId] = Task { [weak self] in
            try? await self?.sleep(Self.typingTimeout)
            guard !Task.isCancelled, let self else { return }
            if self.typingChatIds.remove(chatId) != nil { self.onChatChange?(.typing(chatId: chatId, active: false)) }
        }
        openTurn(chatId)
        onChatChange?(.typing(chatId: chatId, active: true))
    }

    /// 마지막 대화 메시지(대기 중 제외)가 서버에 넘어간 내 질문이다: 이 턴의 답이 아직 하나도 없다.
    private func awaitsFirstAnswer(_ chatId: String) -> Bool {
        guard let last = messages[chatId]?.last(where: { ($0.role == .user || $0.role == .assistant) && !$0.isQueued })
        else { return false }
        return last.role == .user && !last.isLocal && !last.needsRetry
    }

    /// 열린 턴인가(입력 중 틱이 왔고 끝 이벤트·멈춤·시간 초과 전). 최신에 붙은 창에서만.
    func isTurnOpen(_ chatId: String) -> Bool { openTurnChatIds.contains(chatId) && !hasNewer(chatId) }

    /// 입력 중 표시만 내린다(턴은 열린 채).
    private func hideTyping(_ chatId: String) {
        typingTimers[chatId]?.cancel()
        typingTimers[chatId] = nil
        if typingChatIds.remove(chatId) != nil { onChatChange?(.typing(chatId: chatId, active: false)) }
    }

    /// 입력 중 표시를 내리고 턴도 닫는다(끝 이벤트·멈춤 줄·대화 지움).
    private func stopTyping(_ chatId: String) {
        hideTyping(chatId)
        openTurnTimers[chatId]?.cancel()
        openTurnTimers[chatId] = nil
        openTurnChatIds.remove(chatId)
    }

    /// 턴을 열어 두고, 입력 중 틱이 typingTimeout 동안 없으면 닫는다(틱마다 다시 잰다). 끝 이벤트가 없는 예전 플러그인용.
    private func openTurn(_ chatId: String) {
        openTurnChatIds.insert(chatId)
        openTurnTimers[chatId]?.cancel()
        openTurnTimers[chatId] = Task { [weak self] in
            try? await self?.sleep(Self.typingTimeout)
            guard !Task.isCancelled, let self else { return }
            self.openTurnChatIds.remove(chatId)
            self.openTurnTimers[chatId] = nil
        }
    }
}

/// 업로드 진행률 보고를 줄인다: 5% 이상 바뀌고 100ms가 지났을 때, 또는 끝났을 때만 통과.
final class ProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var lastValue = 0.0
    private var lastTime = Date.distantPast

    func shouldReport(_ fraction: Double, now: Date = .now) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard fraction >= 1 || (fraction - lastValue >= 0.05 && now.timeIntervalSince(lastTime) >= 0.1) else { return false }
        lastValue = fraction
        lastTime = now
        return true
    }
}

/// 그룹 고치기 실패: 시트 안에 보일 문구.
struct GroupFailure: Error, Equatable {
    let text: String
}

/// 넘기기 실패: 프로필 시트 안에 보일 문구.
struct HandoffFailure: Error, Equatable {
    let text: String
}

import XCTest
@testable import Hermes

/// 서버처럼 동작하는 가짜 API: 보관한 메시지를 `since`(updated_at 초과, updated_at 오름차순)로 돌려준다.
/// 메인 액터에 묶어 둔다: 테스트가 기다리는 동안 호출 기록(sendCalls 등)을 읽어도 경합이 없다.
@MainActor
final class FakeAPI: HermesAPI {
    var conversationsList: [Conversation] = []
    var serverMessages: [ChatMessage] = []
    var sendError: APIError?
    var conversationsError: APIError?
    /// 이 대화의 messages 호출은 실패한다.
    var failingChats: Set<String> = []
    /// failingChats 대화가 던지는 오류. unreachable이면 연결이 오프라인이 된다.
    var failingError: APIError = .unreachable
    var newChatId = "c_new"
    /// chat_id가 nil이고 route가 true인 다음 요청에 한 번 돌려줄 라우팅 결과(자동 라우팅/ask).
    var routeNext: PostMessageResponse?
    static let pageSize = 50
    private(set) var messageCalls: [(chatId: String, since: String?, before: String?, after: String?, around: String?, limit: Int?)] = []
    /// true면 새 서버처럼 has_older/has_newer를 채우고 after/around를 지원한다(기본은 구 서버: 플래그 nil).
    var windowedServer = false
    private(set) var sendCalls: [(chatId: String?, text: String, clientMsgId: String, route: Bool)] = []
    private(set) var undoCalls: [(messageId: String, clientMsgId: String)] = []

    var inboxItems: [InboxItem] = []
    var inboxUnread = 0
    var answerResult: Result<Prompt, APIError> = .failure(.notFound)
    var markReadError: APIError?
    var followupConversation = conv("c_follow")
    var followupError: APIError?
    private(set) var inboxCalls = 0
    private(set) var markReadCalls: [String] = []
    private(set) var answerCalls: [(id: String, choice: String?, text: String?)] = []

    /// true면 읽기 호출(conversations·messages·inbox·jobs)이 취소된 것처럼 CancellationError를 던진다.
    var cancelReads = false

    var inboxError: APIError?
    /// 있으면 inbox() 응답을 돌려주기 전에 기다린다(진행 중인 refresh 흉내).
    var inboxHook: (@MainActor () async -> Void)?
    func inbox(unreadOnly: Bool) async throws -> InboxEnvelope {
        inboxCalls += 1
        if cancelReads { throw CancellationError() }
        if let inboxError { throw inboxError }
        let env = InboxEnvelope(items: inboxItems, unread: inboxUnread)
        // 응답을 만든 뒤 기다린다: 그사이 다른 변경이 일어나도 이 응답은 그 전 목록이다.
        if let inboxHook { await inboxHook() }
        return env
    }
    func markInboxRead(id: String) async throws -> InboxItem {
        markReadCalls.append(id)
        if let markReadError { throw markReadError }
        guard var item = inboxItems.first(where: { $0.id == id }) else { throw APIError.notFound }
        item.readAt = "2026-11-14T10:00:00.000000+09:00"
        return item
    }
    var markUnreadError: APIError?
    private(set) var markUnreadCalls: [String] = []
    func markInboxUnread(id: String) async throws -> InboxItem {
        markUnreadCalls.append(id)
        if let markUnreadError { throw markUnreadError }
        guard var item = inboxItems.first(where: { $0.id == id }) else { throw APIError.notFound }
        item.readAt = nil
        return item
    }
    var deleteInboxError: APIError?
    private(set) var deleteInboxCalls: [String] = []
    func deleteInboxItem(id: String) async throws {
        deleteInboxCalls.append(id)
        if let deleteInboxError { throw deleteInboxError }
        inboxItems.removeAll { $0.id == id }
    }
    /// 일괄 동작: 기본은 서버처럼 처리한다(답을 기다리는 항목은 지우지 않고 skipped, 없는 id는 unknown).
    var batchError: APIError?
    /// 이 횟수 뒤의 일괄 호출은 실패한다(여러 묶음 중간 실패).
    var batchFailAfter: Int?
    var batchReadAt = "2026-11-14T11:00:00.000000+09:00"
    private(set) var batchCalls: [(ids: [String], action: InboxBatchAction)] = []
    func inboxBatch(ids: [String], action: InboxBatchAction) async throws -> InboxBatchResult {
        batchCalls.append((ids, action))
        if let batchError { throw batchError }
        if let n = batchFailAfter, batchCalls.count > n { throw APIError.unreachable }
        var done: [String] = [], skipped: [String] = [], unknown: [String] = []
        for id in ids {
            guard let i = inboxItems.firstIndex(where: { $0.id == id }) else { unknown.append(id); continue }
            switch action {
            case .read: if inboxItems[i].readAt == nil { inboxItems[i].readAt = batchReadAt }
            case .unread: inboxItems[i].readAt = nil
            case .delete:
                if inboxItems[i].prompt?.isOpen == true { skipped.append(id); continue }
            }
            done.append(id)
        }
        if action == .delete { inboxItems.removeAll { done.contains($0.id) } }
        inboxUnread = inboxItems.filter { $0.readAt == nil }.count
        return InboxBatchResult(action: action, ids: done, skipped: skipped, unknown: unknown, unread: inboxUnread,
                                readAt: action == .read ? batchReadAt : nil)
    }
    func followup(itemId: String) async throws -> Conversation {
        if let followupError { throw followupError }
        return followupConversation
    }
    var groupResult: Result<Conversation, APIError> = .failure(.notFound)
    private(set) var groupCalls: [String] = []
    func createGroup(title: String, facilitator: String, members: [String], planConfirm: Bool) async throws -> Conversation {
        groupCalls.append("create"); return try groupResult.get()
    }
    func updateGroup(chatId: String, title: String?, facilitator: String?, members: [String]?, planConfirm: Bool?) async throws -> Conversation {
        groupCalls.append("update:\(chatId)"); return try groupResult.get()
    }
    func group(chatId: String) async throws -> Conversation {
        groupCalls.append("get:\(chatId)"); return try groupResult.get()
    }
    // 다른 프로필로 이어 가기
    var handoffResult: Result<Conversation, APIError> = .failure(.notFound)
    /// 설정하면 넘기기가 기록한 뒤 이 클로저가 끝날 때까지 응답을 미룬다(넘기는 중 상태를 본다).
    var handoffGate: (@Sendable () async -> Void)?
    private(set) var handoffCalls: [(chatId: String, profile: String, clientHandoffId: String)] = []
    func handoff(chatId: String, profile: String, clientHandoffId: String) async throws -> Conversation {
        handoffCalls.append((chatId, profile, clientHandoffId))
        if let handoffGate { await handoffGate() }
        return try handoffResult.get()
    }
    func answerPrompt(id: String, choice: String?, text: String?) async throws -> Prompt {
        answerCalls.append((id, choice, text))
        return try answerResult.get()
    }

    // 작업 탭
    /// jobs() 호출마다 하나씩 꺼내 돌려준다. 마지막 것은 계속 반복한다.
    var jobsScript: [[CronJob]] = []
    var jobsTickerStale = false
    var jobsError: APIError?
    var jobActionResult: Result<CronJob, APIError> = .failure(.notFound)
    private(set) var jobsCalls = 0
    private(set) var jobActionCalls: [String] = []

    /// 설정하면 jobs()가 목록을 정한 뒤 이 클로저가 끝날 때까지 응답을 미룬다(느린 폴링).
    var jobsGate: (@Sendable () async -> Void)?

    func jobs() async throws -> JobsEnvelope {
        jobsCalls += 1
        if cancelReads { throw CancellationError() }
        if let jobsError { throw jobsError }
        let list = jobsScript.count > 1 ? jobsScript.removeFirst() : (jobsScript.first ?? [])
        if let jobsGate { await jobsGate() }
        return JobsEnvelope(jobs: list, tickerStale: jobsTickerStale)
    }
    func pauseJob(id: String) async throws -> CronJob { jobActionCalls.append("pause:\(id)"); return try jobActionResult.get() }
    func resumeJob(id: String) async throws -> CronJob { jobActionCalls.append("resume:\(id)"); return try jobActionResult.get() }
    func runJob(id: String) async throws -> CronJob { jobActionCalls.append("run:\(id)"); return try jobActionResult.get() }

    // 모델 선택
    var catalogValue = testCatalog
    var catalogError: APIError?
    private(set) var catalogCalls = 0
    private(set) var profileModelsCalls = 0
    var settingsValue = ChatSettings(model: nil, reasoning: nil)
    var settingsError: APIError?
    private(set) var settingsUpdates: [(chatId: String, settings: ChatSettings)] = []
    var jobDetailResult: Result<JobDetail, APIError> = .failure(.notFound)
    var createJobResult: Result<CronJob, APIError> = .failure(.notFound)
    var updateJobResult: Result<CronJob, APIError> = .failure(.notFound)
    var deleteJobError: APIError?
    var targetsValue: [JobTarget] = []
    var previewResult: Result<SchedulePreview, APIError> = .failure(.badRequest(""))
    private(set) var createJobBodies: [[String: Any]] = []
    private(set) var updateJobCalls: [(id: String, body: [String: Any])] = []
    private(set) var deletedJobs: [String] = []
    func jobDetail(id: String) async throws -> JobDetail { try jobDetailResult.get() }
    func createJob(_ body: [String: Any]) async throws -> CronJob { createJobBodies.append(body); return try createJobResult.get() }
    func updateJob(id: String, _ body: [String: Any]) async throws -> CronJob {
        updateJobCalls.append((id, body)); return try updateJobResult.get()
    }
    func deleteJob(id: String) async throws {
        if let deleteJobError { throw deleteJobError }
        deletedJobs.append(id)
    }
    func jobTargets() async throws -> [JobTarget] { targetsValue }
    var runsResult: Result<[JobRun], APIError> = .success([])
    var runDetailResult: Result<JobRunDetail, APIError> = .failure(.notFound)
    private(set) var runsCalls: [(id: String, limit: Int)] = []
    func jobRuns(id: String, limit: Int) async throws -> [JobRun] { runsCalls.append((id, limit)); return try runsResult.get() }
    func jobRunDetail(id: String, runId: String) async throws -> JobRunDetail { try runDetailResult.get() }
    func schedulePreview(_ schedule: [String: Any]) async throws -> SchedulePreview { try previewResult.get() }
    func models() async throws -> ModelCatalog {
        catalogCalls += 1
        if let catalogError { throw catalogError }
        return catalogValue
    }
    func settings(chatId: String) async throws -> ChatSettings {
        if let settingsError { throw settingsError }
        return settingsValue
    }
    func updateSettings(chatId: String, _ settings: ChatSettings) async throws -> ChatSettings {
        settingsUpdates.append((chatId, settings))
        if let settingsError { throw settingsError }
        return settings
    }

    // 프로필
    var profilesList: [ProfileSummary] = []
    var profileDetails: [String: ProfileDetail] = [:]
    var profilesError: APIError?
    private(set) var profilesCalls = 0
    func profiles() async throws -> [ProfileSummary] {
        profilesCalls += 1
        if let profilesError { throw profilesError }
        return profilesList
    }
    func profileDetail(name: String) async throws -> ProfileDetail {
        if let profilesError { throw profilesError }
        guard let detail = profileDetails[name] else { throw APIError.notFound }
        return detail
    }

    // 프로필 편집
    var soulValue = ProfileSoul(text: "", etag: "e1")
    var profileEditError: APIError?
    var profileModelsValue = ModelCatalog(defaultModel: .init(provider: nil, model: nil, reasoning: nil), providers: [])
    private(set) var soulSaves: [(name: String, text: String, etag: String)] = []
    private(set) var metaSaves: [(name: String, displayName: String?, description: String?, etag: String)] = []
    private(set) var configSaves: [(name: String, model: ModelRef?, reasoning: String?, etag: String)] = []
    /// 저장 성공 때 돌려줄 상세(없으면 기존 상세에 etag만 바꾼다).
    var savedDetail: ProfileDetail?
    func profileSoul(name: String) async throws -> ProfileSoul {
        if let profileEditError { throw profileEditError }
        return soulValue
    }
    func saveProfileSoul(name: String, text: String, etag: String) async throws -> ProfileSoul {
        soulSaves.append((name, text, etag))
        if let profileEditError { throw profileEditError }
        return ProfileSoul(text: text, etag: "e2")
    }
    // 기억
    var memoryValue = ProfileMemory(profile: "p", etag: "m1", writeApproval: false, pending: 0, targets: MemoryTargets(
        user: MemoryTargetState(enabled: true, limit: 100, chars: 0, entries: []),
        memory: MemoryTargetState(enabled: true, limit: 100, chars: 0, entries: [])))
    var memoryResults: [MemoryScopeResult] = []
    /// 앞에서부터 하나씩 던진다(읽기·쓰기 공통).
    var memoryErrors: [APIError] = []
    private(set) var memoryLoads = 0
    private(set) var memoryWrites: [(op: String, target: MemoryTarget, old: String?, content: String?, all: Bool)] = []
    private(set) var memorySettingSaves: [(etag: String, memory: Bool?, user: Bool?, approval: Bool?)] = []
    private func nextMemoryError() -> APIError? { memoryErrors.isEmpty ? nil : memoryErrors.removeFirst() }
    func profileMemory(name: String) async throws -> ProfileMemory {
        memoryLoads += 1
        if let e = nextMemoryError() { throw e }
        return memoryValue
    }
    func addMemory(name: String, target: MemoryTarget, content: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        memoryWrites.append(("add", target, nil, content, allProfiles))
        if let e = nextMemoryError() { throw e }
        return MemoryWriteResult(memory: memoryValue, results: memoryResults)
    }
    func replaceMemory(name: String, target: MemoryTarget, old: String, content: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        memoryWrites.append(("replace", target, old, content, allProfiles))
        if let e = nextMemoryError() { throw e }
        return MemoryWriteResult(memory: memoryValue, results: memoryResults)
    }
    func removeMemory(name: String, target: MemoryTarget, old: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        memoryWrites.append(("remove", target, old, nil, allProfiles))
        if let e = nextMemoryError() { throw e }
        return MemoryWriteResult(memory: memoryValue, results: memoryResults)
    }
    func saveMemorySettings(name: String, etag: String, memoryEnabled: Bool?, userEnabled: Bool?, writeApproval: Bool?) async throws -> ProfileMemory {
        memorySettingSaves.append((etag, memoryEnabled, userEnabled, writeApproval))
        if let e = nextMemoryError() { throw e }
        return memoryValue
    }
    func saveProfileMeta(name: String, displayName: String?, description: String?, etag: String) async throws -> ProfileDetail {
        metaSaves.append((name, displayName, description, etag))
        if let profileEditError { throw profileEditError }
        if let savedDetail { return savedDetail }
        return try await profileDetail(name: name)
    }
    func saveProfileConfig(name: String, model: ModelRef?, reasoning: String?, etag: String) async throws -> ProfileDetail {
        configSaves.append((name, model, reasoning, etag))
        if let profileEditError { throw profileEditError }
        if let savedDetail { return savedDetail }
        return try await profileDetail(name: name)
    }
    func system() async throws -> SystemStatus { throw APIError.notFound }
    func tts(text: String) async throws -> ServerAudio { throw APIError.server(501) }
    func ttsInfo() async throws -> TTSInfo { TTSInfo(provider: nil, available: false) }
    func ttsSettings() async throws -> TTSSettings { TTSSettings(engine: .heygen, voice: "nadine") }
    func setTTSSettings(_ settings: TTSSettings) async throws -> TTSSettings { settings }
    private(set) var registerDeviceCalls: [(token: String, environment: String, settings: PushSettings)] = []
    private(set) var updateDeviceSettingsCalls: [(token: String, settings: PushSettings)] = []
    var registerDeviceError: APIError?
    var updateDeviceSettingsError: APIError?
    func registerDevice(token: String, environment: String, settings: PushSettings) async throws {
        registerDeviceCalls.append((token, environment, settings))
        if let registerDeviceError { throw registerDeviceError }
    }
    func updateDeviceSettings(token: String, settings: PushSettings) async throws {
        updateDeviceSettingsCalls.append((token, settings))
        if let updateDeviceSettingsGate { try await updateDeviceSettingsGate() }
        if let updateDeviceSettingsError { throw updateDeviceSettingsError }
    }
    /// 있으면 updateDeviceSettings가 돌려주기 전에 기다린다(보내는 중인 요청 흉내).
    var updateDeviceSettingsGate: (() async throws -> Void)?
    private(set) var deleteDeviceCalls: [String] = []
    func deleteDevice(token: String) async throws { deleteDeviceCalls.append(token) }
    func profileModels(name: String) async throws -> ModelCatalog {
        profileModelsCalls += 1
        if let profileEditError { throw profileEditError }
        return profileModelsValue
    }

    // 새 프로필
    var createError: APIError?
    private(set) var creates: [(name: String, displayName: String?, description: String?, cloneFrom: String?)] = []
    func createProfile(name: String, displayName: String?, description: String?, cloneFrom: String?) async throws -> ProfileDetail {
        creates.append((name, displayName, description, cloneFrom))
        if let createError { throw createError }
        var s = profilesList.first ?? ProfileSummary(name: name, displayName: "", description: "", isDefault: false, model: nil,
                                                    provider: nil, standalone: false, parked: false, served: true,
                                                    skillCount: 0, cronCount: 0, alias: nil)
        s.name = name
        s.displayName = displayName ?? ""
        s.description = description ?? ""
        s.isDefault = false
        return ProfileDetail(summary: s, reasoningEffort: nil, soulBytes: 0, etag: "n1")
    }

    // 끄기·켜기
    var parkError: APIError?
    var parkConfirmed = true
    private(set) var parkCalls: [(name: String, park: Bool)] = []
    func parkProfile(name: String) async throws -> ProfileParkResult {
        parkCalls.append((name, true))
        if let parkError { throw parkError }
        return ProfileParkResult(parked: true, served: false, confirmed: parkConfirmed)
    }
    func unparkProfile(name: String) async throws -> ProfileParkResult {
        parkCalls.append((name, false))
        if let parkError { throw parkError }
        return ProfileParkResult(parked: false, served: true, confirmed: parkConfirmed)
    }

    // 삭제
    var deleteCheckValue = ProfileDeleteCheck(blockedReason: nil, routedChannels: 0, cronCount: 2, stateDbBytes: 184 * 1024 * 1024,
                                              standalone: false)
    var deleteCheckError: APIError?
    var deleteProfileError: APIError?
    var deleteSettlementPending = false
    private(set) var profileDeletes: [(name: String, confirmName: String)] = []
    func profileDeleteCheck(name: String) async throws -> ProfileDeleteCheck {
        if let deleteCheckError { throw deleteCheckError }
        return deleteCheckValue
    }
    func deleteProfile(name: String, confirmName: String) async throws -> ProfileDeleteResult {
        profileDeletes.append((name, confirmName))
        if let deleteProfileError { throw deleteProfileError }
        return ProfileDeleteResult(settlementPending: deleteSettlementPending)
    }

    func health() async throws -> Bool { true }
    func conversations() async throws -> [Conversation] {
        if cancelReads { throw CancellationError() }
        if let conversationsError { throw conversationsError }
        return conversationsList
    }

    // 대화 관리
    var archivedList: [Conversation] = []
    var archivedCountValue = 0
    /// 설정하면 변경(이름·고정·보관·삭제) 호출이 이 오류로 실패한다.
    var mutationError: APIError?
    /// 설정하면 이 id의 변경 호출만 실패한다.
    var failingMutationIds: Set<String> = []
    /// 설정하면 이 id의 삭제 호출만 실패한다.
    var deleteFailingIds: Set<String> = []
    /// 설정하면 변경 호출이 기록한 뒤 이 클로저가 끝날 때까지 응답을 미룬다(그 사이 WS 이벤트를 흉내 낸다).
    var mutationGate: (@Sendable () async -> Void)?
    var searchResults = SearchResults(conversations: [], messages: [])
    private(set) var updateCalls: [(chatId: String, title: String?, archived: Bool?, pinned: Bool?)] = []
    private(set) var deleteCalls: [String] = []
    private(set) var searchCalls: [String] = []

    /// 설정하면 목록 요청이 응답 내용을 정한 뒤 이 클로저가 끝날 때까지 응답을 미룬다(그 사이 WS 이벤트를 흉내 낸다).
    var conversationsGate: (@Sendable () async -> Void)?

    private(set) var conversationsPageCalls = 0
    func conversationsPage(archived: Bool) async throws -> ConversationsEnvelope {
        conversationsPageCalls += 1
        if cancelReads { throw CancellationError() }
        if let conversationsError { throw conversationsError }
        if let conversationsGate {
            let page = ConversationsEnvelope(conversations: archived ? archivedList : conversationsList,
                                             archivedCount: archivedCountValue)
            await conversationsGate()
            return page
        }
        return ConversationsEnvelope(conversations: archived ? archivedList : conversationsList,
                                     archivedCount: archivedCountValue)
    }
    func updateConversation(chatId: String, title: String?, archived: Bool?, pinned: Bool?) async throws -> Conversation {
        updateCalls.append((chatId, title, archived, pinned))
        if let mutationGate { await mutationGate() }
        if failingMutationIds.contains(chatId) { throw APIError.unreachable }
        if let mutationError { throw mutationError }
        return conv(chatId)
    }
    func deleteConversation(chatId: String) async throws {
        deleteCalls.append(chatId)
        callOrder.append("delete:\(chatId)")
        if let mutationGate { await mutationGate() }
        if deleteFailingIds.contains(chatId) { throw APIError.unreachable }
        if let mutationError { throw mutationError }
    }
    // 시크릿 대화
    private(set) var secretSweepCalls = 0
    var secretSweepError: APIError?
    /// 설정하면 시크릿 전체 삭제가 기록한 뒤 이 클로저가 끝날 때까지 응답을 미룬다.
    var secretSweepGate: (@Sendable () async -> Void)?
    func deleteSecretConversations() async throws -> Int {
        secretSweepCalls += 1
        callOrder.append("sweep")
        if let secretSweepGate { await secretSweepGate() }
        if let secretSweepError { throw secretSweepError }
        return 0
    }
    func search(query: String) async throws -> SearchResults {
        searchCalls.append(query)
        return searchResults
    }
    func webSocketRequest() async throws -> URLRequest { URLRequest(url: URL(string: "wss://h/app/ws")!) }

    /// 서버처럼: since는 updated_at 오름차순(플래그 없음), after는 created_at 이후 오름차순, around는 앞뒤 N/2 + 같은 created_at 전부,
    /// 아니면 (before 이전의) 최신 N개를 created_at 오름차순으로(N = limit, 없으면 50). windowedServer면 has_older/has_newer를 채운다.
    /// 있으면 messages 응답을 만든 뒤 돌려주기 전에 부른다(받는 중에 WS 이벤트가 오거나 창이 바뀌는 흉내).
    var messagesHook: (@MainActor (_ since: String?, _ before: String?, _ after: String?, _ around: String?) async -> Void)?
    func messages(chatId: String, since: String?, before: String?, after: String?, around: String?,
                  limit: Int?) async throws -> MessagesPage {
        messageCalls.append((chatId, since, before, after, around, limit))
        if cancelReads { throw CancellationError() }
        if failingChats.contains(chatId) { throw failingError }
        let page = try messagesPage(chatId: chatId, since: since, before: before, after: after, around: around,
                                    size: limit ?? Self.pageSize)
        if let messagesHook { await messagesHook(since, before, after, around) }
        return page
    }

    private func messagesPage(chatId: String, since: String?, before: String?, after: String?, around: String?,
                              size: Int) throws -> MessagesPage {
        let rows = serverMessages.filter { $0.chatId == chatId }.sorted { $0.createdAt < $1.createdAt }
        if let since {
            return MessagesPage(messages: Array(rows.filter { $0.updatedAt > since }.sorted { $0.updatedAt < $1.updatedAt }.prefix(Self.pageSize)),
                                hasOlder: nil, hasNewer: nil)
        }
        let window: [ChatMessage]
        if let around {
            guard let target = rows.first(where: { $0.id == around }) else { throw APIError.notFound }
            let half = size / 2
            window = Array(rows.filter { $0.createdAt < target.createdAt }.suffix(half))
                + rows.filter { $0.createdAt == target.createdAt }
                + Array(rows.filter { $0.createdAt > target.createdAt }.prefix(half))
        } else if let after {
            window = Array(rows.filter { $0.createdAt > after }.prefix(size))
        } else {
            window = Array(rows.filter { before == nil || $0.createdAt < before! }.suffix(size))
        }
        guard windowedServer else { return MessagesPage(messages: window, hasOlder: nil, hasNewer: nil) }
        let older = window.first.map { f in rows.contains { $0.createdAt < f.createdAt } } ?? false
        let newer = window.last.map { l in rows.contains { $0.createdAt > l.createdAt } } ?? false
        return MessagesPage(messages: window, hasOlder: older, hasNewer: newer)
    }

    /// true면 send가 대기열(202)처럼 dispatch_state queued 메시지를 돌려준다.
    var sendQueued = false
    var stopResult: Result<Bool, APIError> = .success(true)
    var cancelQueuedError: APIError?
    private(set) var stopCalls: [String] = []
    private(set) var cancelQueuedCalls: [String] = []
    /// 보내기·멈추기 호출 순서(`send:<글>`, `stop:<chat_id>`).
    private(set) var callOrder: [String] = []
    /// 설정하면 멈추기가 기록한 뒤 이 클로저가 끝날 때까지 응답을 미룬다(느린 /stop).
    var stopGate: (@Sendable () async -> Void)?
    func stop(chatId: String) async throws -> Bool {
        stopCalls.append(chatId)
        callOrder.append("stop:\(chatId)")
        if let stopGate { await stopGate() }
        return try stopResult.get()
    }
    func cancelQueued(messageId: String) async throws {
        cancelQueuedCalls.append(messageId)
        if let cancelQueuedError { throw cancelQueuedError }
    }

    func undoRoute(messageId: String, clientMsgId: String) async throws -> PostMessageResponse {
        undoCalls.append((messageId, clientMsgId))
        let msg = ChatMessage(id: "m_undo", chatId: "c_undo", role: .user, content: "되돌린 메시지", status: .final,
                              createdAt: "2026-11-14T09:05:00.000000+09:00",
                              updatedAt: "2026-11-14T09:05:00.000000+09:00", clientMsgId: clientMsgId)
        serverMessages.append(msg)
        conversationsList.insert(conv("c_undo"), at: 0)
        return PostMessageResponse(chatId: "c_undo", message: msg, routed: "new")
    }

    /// 설정하면 send가 기록한 뒤 이 클로저가 끝날 때까지 응답을 미룬다. 던지면(취소 등) 그 오류로 실패한다.
    var sendGate: (@Sendable () async throws -> Void)?

    /// send마다 받은 attachment_ids(sendCalls와 같은 순서).
    private(set) var sendAttachmentIds: [[String]] = []
    /// 올리려고 받은 첨부 이름(실패한 것 포함, 순서대로).
    private(set) var uploadCalls: [String] = []
    /// 이 이름의 첨부 업로드는 실패한다(한 번 쓰면 비워 다음 시도는 성공).
    var failUploadNames: Set<String> = []
    func upload(_ draft: DraftAttachment, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment {
        uploadCalls.append(draft.name)
        progress(0.5)
        if failUploadNames.contains(draft.name) {
            failUploadNames.remove(draft.name)
            throw APIError.unreachable
        }
        return Attachment(id: "a_\(draft.name)", kind: draft.kind, name: draft.name, mime: draft.mime, size: draft.size)
    }
    var attachmentDataError: APIError?
    private(set) var attachmentDataCalls: [String] = []
    func attachmentData(id: String) async throws -> Data {
        attachmentDataCalls.append(id)
        if let attachmentDataError { throw attachmentDataError }
        return Data("bytes".utf8)
    }

    /// send마다 받은 profile(sendCalls와 같은 순서).
    private(set) var sendProfiles: [String?] = []
    /// chat_id·profile이 모두 없는 다음 새 대화 요청에 한 번 돌려줄 프로필 판단 결과(자동 연결/물음).
    var profileRouteNext: PostMessageResponse?

    /// send마다 받은 via(sendCalls와 같은 순서).
    private(set) var sendVias: [String?] = []
    /// 설정하면 n번째 서버 메시지의 created_at을 이 값으로 정한다(턴마다 시각이 달라야 하는 테스트용).
    var sentAt: ((Int) -> String)?

    /// 서버가 시크릿으로 만든 대화(목록에 내지 않는다).
    private(set) var secretChatIds: Set<String> = []
    /// send마다 받은 secret(sendCalls와 같은 순서).
    private(set) var sendSecrets: [Bool] = []
    /// true면 시크릿 새 대화 요청이 409 secret_profile_missing으로 거절된다.
    var secretProfileMissing = false

    /// send마다 받은 settings(sendCalls와 같은 순서).
    private(set) var sendSettings: [ChatSettings?] = []

    func send(chatId: String?, text: String, clientMsgId: String, route: Bool,
              attachmentIds: [String], profile: String?, via: String?, secret: Bool,
              settings: ChatSettings?) async throws -> PostMessageResponse {
        sendCalls.append((chatId, text, clientMsgId, route))
        sendSettings.append(settings)
        callOrder.append("send:\(text)")
        sendAttachmentIds.append(attachmentIds)
        sendProfiles.append(profile)
        sendVias.append(via)
        sendSecrets.append(secret)
        if let sendGate { try await sendGate() }
        if let sendError { throw sendError }
        if secret, chatId == nil, secretProfileMissing { throw APIError.secretProfileMissing }
        if chatId == nil, route, let routeNext {
            self.routeNext = nil
            return routeNext
        }
        if chatId == nil, profile == nil, let next = profileRouteNext {
            profileRouteNext = nil
            if let m = next.message { serverMessages.append(m) }
            return next
        }
        if let existing = serverMessages.first(where: { $0.clientMsgId == clientMsgId }) {
            return PostMessageResponse(chatId: existing.chatId, message: existing, routed: "existing")
        }
        let target = chatId ?? newChatId
        let stamp = sentAt?(serverMessages.count + 1) ?? "2026-11-14T09:00:00.000000+09:00"
        var msg = ChatMessage(id: "m_\(serverMessages.count + 1)", chatId: target, role: .user, content: text,
                              status: .final, createdAt: stamp, updatedAt: stamp, clientMsgId: clientMsgId)
        msg.via = via
        if sendQueued { msg.dispatchState = "queued" }
        serverMessages.append(msg)
        let pinned = chatId == nil && profile != nil && profile != "default" ? profile : nil
        if secret, chatId == nil { secretChatIds.insert(target) }
        if !secretChatIds.contains(target), !conversationsList.contains(where: { $0.chatId == target }) {
            var c = conv(target)
            c.profile = pinned
            conversationsList.insert(c, at: 0)
        }
        return PostMessageResponse(chatId: target, message: msg, routed: chatId == nil ? "new" : "existing",
                                   profile: pinned ?? conversationsList.first { $0.chatId == target }?.profile,
                                   profileRoute: chatId == nil && profile != nil ? "chosen" : "none", profileCandidates: [])
    }

    // 음성 통화 표시
    private(set) var callMarkerCalls: [(chatId: String, event: String, callId: String, durationS: Int?)] = []
    var callMarkerError: APIError?
    /// 설정하면 callMarker가 이 클로저가 끝날 때까지 응답을 미룬다(느린 시작 표시).
    var callMarkerGate: (@Sendable () async -> Void)?
    func callMarker(chatId: String, event: String, callId: String, durationS: Int?) async throws -> ChatMessage {
        callMarkerCalls.append((chatId, event, callId, durationS))
        if let callMarkerGate { await callMarkerGate() }
        if let callMarkerError { throw callMarkerError }
        let content = event == "start" ? "음성 통화 시작" : "음성 통화 · \(durationS ?? 0)초"
        return ChatMessage(id: "m_call_\(event)_\(callId)", chatId: chatId, role: .system, content: content, status: .final,
                           createdAt: "2026-11-14T09:30:00.000000+09:00", updatedAt: "2026-11-14T09:30:00.000000+09:00",
                           clientMsgId: "call_\(callId)_\(event)")
    }

    // 프로필 사진
    /// 이름 → (etag, 바이트). 없으면 404.
    var avatars: [String: (etag: String, data: Data)] = [:]
    private(set) var avatarCalls: [(name: String, etag: String?)] = []
    func profileAvatar(name: String, etag: String?) async throws -> ProfileAvatarResponse {
        avatarCalls.append((name, etag))
        guard let avatar = avatars[name] else { throw APIError.notFound }
        if etag == avatar.etag { return .notModified }
        return .image(avatar.data, etag: avatar.etag)
    }

    // 프로필 아이콘·앱 대화·설명 생성(M13)
    var appChatResult: ProfileAppChatResult?
    var appChatError: APIError?
    private(set) var appChatCalls: [(name: String, enabled: Bool, autoRoute: Bool?)] = []
    func setProfileAppChat(name: String, enabled: Bool, autoRoute: Bool?) async throws -> ProfileAppChatResult {
        appChatCalls.append((name, enabled, autoRoute))
        if let appChatError { throw appChatError }
        if let appChatResult { return appChatResult }
        var d = try await profileDetail(name: name)
        d.summary.appChat = ProfileAppChat(enabled: enabled, autoRoute: enabled && (autoRoute ?? d.summary.appChat?.autoRoute ?? false))
        profileDetails[name] = d
        return ProfileAppChatResult(detail: d, restartRequired: false)
    }

    /// 차례로 던질 오류(비면 성공). 성공하면 describedText를 생성 설명으로 넣은 상세.
    var describeErrors: [APIError] = []
    var describedText = "자동 생성 설명"
    /// 설정하면 응답 전에 이 클로저가 끝날 때까지 기다린다(진행 중 상태를 본다).
    var describeGate: (@Sendable () async -> Void)?
    private(set) var describeCalls: [(name: String, overwrite: Bool)] = []
    func describeProfile(name: String, overwrite: Bool) async throws -> ProfileDetail {
        describeCalls.append((name, overwrite))
        if let describeGate { await describeGate() }
        if !describeErrors.isEmpty { throw describeErrors.removeFirst() }
        var d = try await profileDetail(name: name)
        d.summary.description = describedText
        d.summary.descriptionAuto = true
        d.etag += "d"
        profileDetails[name] = d
        return d
    }

    var iconError: APIError?
    private(set) var iconSaves: [(name: String, emoji: String?, color: String?, etag: String)] = []
    func saveProfileIcon(name: String, emoji: String?, color: String?, etag: String) async throws -> ProfileDetail {
        iconSaves.append((name, emoji, color, etag))
        if let iconError { throw iconError }
        var d = try await profileDetail(name: name)
        var icon = d.summary.icon ?? ProfileIcon()
        icon.emoji = emoji
        icon.color = color
        d.summary.icon = icon
        d.etag += "i"
        profileDetails[name] = d
        return d
    }

    var avatarUploadError: APIError?
    private(set) var avatarUploads: [(name: String, bytes: Int, mime: String)] = []
    private(set) var avatarDeletes: [String] = []
    func uploadProfileAvatar(name: String, data: Data, mime: String) async throws -> ProfileDetail {
        avatarUploads.append((name, data.count, mime))
        if let avatarUploadError { throw avatarUploadError }
        var d = try await profileDetail(name: name)
        var icon = d.summary.icon ?? ProfileIcon()
        icon.avatarEtag = "a\(avatarUploads.count)"
        d.summary.icon = icon
        profileDetails[name] = d
        return d
    }
    func deleteProfileAvatar(name: String) async throws -> ProfileDetail {
        avatarDeletes.append(name)
        if let avatarUploadError { throw avatarUploadError }
        var d = try await profileDetail(name: name)
        d.summary.icon?.avatarEtag = nil
        profileDetails[name] = d
        return d
    }
}

let testCatalog = ModelCatalog(
    defaultModel: .init(provider: "codex", model: "gpt-6.1-sol", reasoning: "medium"),
    providers: [
        ModelProvider(slug: "codex", name: "OpenAI Codex", models: [
            CatalogModel(id: "gpt-6.1-sol", supportsReasoning: true, reasoningKnown: true,
                         efforts: ["low", "medium", "high", "xhigh"].map { ReasoningEffort(value: $0, label: $0 == "medium" ? "보통" : $0) },
                         defaultEffort: "medium"),
            CatalogModel(id: "gpt-6-luna", supportsReasoning: true, reasoningKnown: true,
                         efforts: ["low", "medium"].map { ReasoningEffort(value: $0, label: $0) }, defaultEffort: "medium"),
        ]),
        ModelProvider(slug: "local", name: "로컬", models: [
            CatalogModel(id: "qwen3.6", supportsReasoning: false, reasoningKnown: true, efforts: [], defaultEffort: nil),
        ]),
    ])

func conv(_ id: String) -> Conversation {
    Conversation(chatId: id, title: nil, summary: nil, createdAt: "2026-11-14T08:00:00.000000+09:00",
                 lastActiveAt: "2026-11-14T08:00:00.000000+09:00", archived: 0, lastMessage: nil)
}

func msg(_ id: String, chat: String = "c_1", role: Role = .assistant, content: String = "hi",
         status: Status = .final, at: String) -> ChatMessage {
    ChatMessage(id: id, chatId: chat, role: role, content: content, status: status,
                createdAt: at, updatedAt: at, clientMsgId: nil)
}

@MainActor
final class ChatStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!

    private func serverMessage(_ id: String, chat: String, clientMsgId: String) -> ChatMessage {
        ChatMessage(id: id, chatId: chat, role: .user, content: "NAS 질문", status: .final,
                    createdAt: "2026-11-14T09:00:00.000000+09:00", updatedAt: "2026-11-14T09:00:00.000000+09:00",
                    clientMsgId: clientMsgId)
    }
    private let nasCandidate = RouteCandidate(chatId: "c_1", title: "NAS", confidence: 0.9)

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        store = ChatStore(api: api)
    }

    private var nowStamp: String { Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)) }

    // MARK: - 모델 선택

    func testChipTextDefaultAndOverride() {
        // 기본 모델이면 그 모델 이름을 보여 준다.
        XCTAssertEqual(ModelChip.text(settings: ChatSettings(model: nil, reasoning: nil), catalog: testCatalog), "gpt-6.1-sol · medium")
        XCTAssertEqual(ModelChip.text(settings: ChatSettings(model: nil, reasoning: "high"), catalog: testCatalog), "gpt-6.1-sol · high")
        XCTAssertEqual(ModelChip.text(settings: ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: "low"),
                                      catalog: testCatalog), "gpt-6-luna · low")
        XCTAssertEqual(ModelChip.text(settings: ChatSettings(model: ModelRef(provider: "local", id: "qwen3.6"), reasoning: nil),
                                      catalog: testCatalog), "qwen3.6")
        XCTAssertEqual(ModelChip.text(settings: nil, catalog: nil), "기본")
        // 서버에 기본 모델이 설정돼 있지 않으면 `기본`.
        var noDefault = testCatalog
        noDefault.defaultModel = .init(provider: nil, model: nil, reasoning: nil)
        XCTAssertEqual(ModelChip.text(settings: nil, catalog: noDefault), "기본")
        XCTAssertNil(noDefault.resolved(ChatSettings(model: nil, reasoning: nil)))
        XCTAssertNil(noDefault.defaultRef)
    }

    func testProfileChatUsesProfileCatalog() async {
        var support = testCatalog
        support.defaultModel = .init(provider: "openrouter", model: "nemotron:free", reasoning: nil)
        support.providers = [ModelProvider(slug: "openrouter", name: "OpenRouter", models: [
            CatalogModel(id: "nemotron:free", supportsReasoning: false, reasoningKnown: true, efforts: [], defaultEffort: nil)])]
        api.profileModelsValue = support
        var pc = conv("c_p"); pc.profile = "support"
        api.conversationsList = [conv("c_1"), pc]
        await store.refresh()
        XCTAssertNil(store.catalog(for: "c_p"), "not loaded yet: no default fallback")
        let loaded = await store.loadCatalog(for: "c_p")
        XCTAssertEqual(loaded, support)
        XCTAssertEqual(ModelChip.text(settings: nil, catalog: store.catalog(for: "c_p")), "nemotron:free")
        XCTAssertEqual(store.catalog(for: "c_p")?.providers.map(\.slug), ["openrouter"])
        await store.loadCatalog(for: "c_p")
        XCTAssertEqual(api.profileModelsCalls, 1, "cached without refresh")
        // 기본 대화는 /models.
        await store.loadCatalog(for: "c_1")
        XCTAssertEqual(store.catalog(for: "c_1"), testCatalog)
        XCTAssertEqual(api.catalogCalls, 1)
    }

    func testProfileCatalogFailureDoesNotFallBackToDefault() async {
        var pc = conv("c_p"); pc.profile = "support"
        api.conversationsList = [pc]
        await store.refresh()
        await store.loadCatalog() // default catalog is loaded
        api.profileEditError = .notFound
        let result = await store.loadCatalog(for: "c_p")
        XCTAssertNil(result)
        XCTAssertNil(store.catalog(for: "c_p"))
        XCTAssertEqual(ModelChip.text(settings: ChatSettings(model: ModelRef(provider: "x", id: "m1"), reasoning: nil),
                                      catalog: store.catalog(for: "c_p")), "m1")
    }

    func testCatalogWithNullDefaultDecodes() throws {
        let json = #"{"default":{"provider":null,"model":null,"reasoning":null},"providers":[]}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let catalog = try decoder.decode(ModelCatalog.self, from: Data(json.utf8))
        XCTAssertNil(catalog.defaultModel.model)
        XCTAssertNil(catalog.defaultModel.provider)
    }

    func testCatalogRefreshedWhenAskedAndKeptOnFailure() async {
        await store.loadCatalog()
        await store.loadCatalog()
        XCTAssertEqual(api.catalogCalls, 1, "cached without refresh")
        var newer = testCatalog
        newer.providers.removeLast()
        api.catalogValue = newer
        let refreshed = await store.loadCatalog(refresh: true)
        XCTAssertEqual(refreshed, newer)
        XCTAssertEqual(store.catalog, newer)
        api.catalogError = .unreachable
        let kept = await store.loadCatalog(refresh: true)
        XCTAssertEqual(kept, newer, "a failed refresh keeps the list it had")
        XCTAssertEqual(store.catalog, newer)
    }

    func testPickerDraftOnlyResetWhileUntouched() {
        let server = ChatSettings(model: nil, reasoning: "low")
        let untouched = ChatSettings(model: nil, reasoning: nil)
        XCTAssertTrue(ModelPickerDraft.reconcile(draft: untouched, original: untouched, incoming: server) == (server, server))
        let picked = ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: nil)
        let (draft, original) = ModelPickerDraft.reconcile(draft: picked, original: untouched, incoming: server)
        XCTAssertEqual(draft, picked, "a choice in progress is kept")
        XCTAssertEqual(original, server)
    }

    func testSettingsSaveSuccessShowsSavedNotice() async {
        api.settingsError = .unreachable
        _ = await store.updateSettings(ChatSettings(model: nil, reasoning: "high"), for: "c_1")
        XCTAssertNil(store.lastSuccessNotice)
        api.settingsError = nil
        let ok = await store.updateSettings(ChatSettings(model: nil, reasoning: "high"), for: "c_1")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.lastSuccessNotice, ChatStore.settingsSavedMessage)
        XCTAssertEqual(store.lastSuccessNotice, "저장됨")
        XCTAssertNil(store.lastMutationError, "the earlier failure is cleared")
    }

    func testUpdateSettingsRejectedIsInputNotConnection() async {
        api.settingsError = .badRequest("unknown model")
        let ok = await store.updateSettings(ChatSettings(model: ModelRef(provider: "codex", id: "gone"), reasoning: nil), for: "c_1")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.lastMutationError, "저장 실패 · 입력 확인 필요")
        XCTAssertEqual(store.connection == .offline, false)
    }

    func testSwitchingModelResetsUnsupportedEffort() {
        let start = ChatSettings(model: nil, reasoning: "xhigh")
        let luna = testCatalog.selecting(ModelRef(provider: "codex", id: "gpt-6-luna"), in: start)
        XCTAssertEqual(luna, ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: nil))
        let kept = testCatalog.selecting(ModelRef(provider: "codex", id: "gpt-6-luna"), in: ChatSettings(model: nil, reasoning: "low"))
        XCTAssertEqual(kept.reasoning, "low")
        // 기본 모델로 돌아오면 model은 nil.
        XCTAssertNil(testCatalog.selecting(ModelRef(provider: "codex", id: "gpt-6.1-sol"), in: luna).model)
    }

    func testNoReasoningModelHidesEfforts() {
        let local = testCatalog.selecting(ModelRef(provider: "local", id: "qwen3.6"), in: ChatSettings(model: nil, reasoning: "medium"))
        XCTAssertNil(local.reasoning)
        XCTAssertEqual(testCatalog.resolved(local)?.model.supportsReasoning, false)
    }

    func testSettingsRoundTrip() async {
        api.settingsValue = ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: "low")
        let loaded = await store.settings(for: "c_1")
        XCTAssertEqual(loaded, api.settingsValue)
        let next = ChatSettings(model: nil, reasoning: "high")
        let ok = await store.updateSettings(next, for: "c_1")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.chatSettings["c_1"], next)
        XCTAssertEqual(api.settingsUpdates.last?.settings, next)
        XCTAssertEqual(store.lastSuccessNotice, "저장됨")
        XCTAssertNil(store.lastMutationError)
    }

    func testUpdateSettingsFailureKeepsOld() async {
        let old = ChatSettings(model: nil, reasoning: "low")
        api.settingsValue = old
        await store.settings(for: "c_1")
        api.settingsError = .unreachable
        let ok = await store.updateSettings(ChatSettings(model: nil, reasoning: "high"), for: "c_1")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.chatSettings["c_1"], old)
        XCTAssertEqual(store.lastMutationError, "저장 실패 · 연결 확인 필요")
    }

    func testConversationUpdatedEventAppliesSettings() {
        store.apply(.conversationUpdated(chatId: "c_1", settings: ChatSettings(model: nil, reasoning: "low")))
        XCTAssertEqual(store.chatSettings["c_1"], ChatSettings(model: nil, reasoning: "low"))
        let decoded = EventStream.decode(#"{"type":"conversation.updated","data":{"chat_id":"c_1","model":{"provider":"codex","id":"gpt-6-luna"},"reasoning":null}}"#)
        XCTAssertEqual(decoded, .conversationUpdated(chatId: "c_1", settings: ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: nil)))
    }

    func testConversationTitleEventDecodes() {
        let decoded = EventStream.decode(#"{"type":"conversation.title","data":{"chat_id":"c_1","title":"요약 제목"}}"#)
        XCTAssertEqual(decoded, .conversationTitle(chatId: "c_1", title: "요약 제목"))
        XCTAssertEqual(EventStream.decode(#"{"type":"conversation.title","data":{"chat_id":"c_1"}}"#), .unknown)
    }

    func testConversationTitleEventRenamesListAndSearchTitle() async {
        await manyConversations()
        api.searchResults = SearchResults(conversations: [], messages: [
            MessageHit(id: "m1", chatId: "c_2", title: "첫 질문", snippet: "x", createdAt: "a", archived: false)])
        _ = await store.search("x")
        store.apply(.conversationTitle(chatId: "c_2", title: "요약 제목"))
        XCTAssertEqual(store.conversation("c_2")?.title, "요약 제목")
        XCTAssertEqual(store.searchTitles["c_2"], "요약 제목")
        XCTAssertNil(store.searchTitles["c_1"])  // 검색에서 본 적 없는 대화는 캐시에 넣지 않는다
    }

    func testConversationTitleEventIgnoresDeletedChat() async {
        await manyConversations()
        api.searchResults = SearchResults(conversations: [], messages: [
            MessageHit(id: "m1", chatId: "c_2", title: "첫 질문", snippet: "x", createdAt: "a", archived: false)])
        _ = await store.search("x")
        _ = await store.delete("c_2")
        store.apply(.conversationTitle(chatId: "c_2", title: "요약 제목"))
        XCTAssertNil(store.conversation("c_2"))
        XCTAssertNotEqual(store.searchTitles["c_2"], "요약 제목")
    }

    // MARK: - 대화 관리

    private func manyConversations() async {
        // 최근 활동 순: c_1 > c_2 > c_3 (같은 시각이면 순서가 정해지지 않는다).
        api.conversationsList = ["c_1", "c_2", "c_3"].enumerated().map { i, id in
            var c = conv(id); c.lastActiveAt = "2026-11-14T08:0\(9 - i):00.000000+09:00"; return c
        }
        await store.refresh()
    }

    func testPinMovesConversationToTop() async {
        await manyConversations()
        let ok = await store.setPinned("c_3", true)
        XCTAssertTrue(ok)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_3", "c_1", "c_2"])
        XCTAssertTrue(store.conversations[0].pinned)
        XCTAssertEqual(api.updateCalls.last?.pinned, true)
        XCTAssertNil(api.updateCalls.last?.title)
        // 다른 대화를 더 고정하면 가장 최근에 고정한 것이 맨 위.
        _ = await store.setPinned("c_2", true)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_2", "c_3", "c_1"])
        // 고정을 풀면 최근 활동 순 자리로.
        _ = await store.setPinned("c_2", false)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_3", "c_1", "c_2"])
    }

    func testArchiveRemovesFromListAndCountsUp() async {
        await manyConversations()
        let ok = await store.setArchived("c_2", true)
        XCTAssertTrue(ok)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1", "c_3"])
        XCTAssertEqual(store.archivedCount, 1)
        XCTAssertEqual(api.updateCalls.last?.archived, true)
        XCTAssertNil(store.lastMutationError)
    }

    func testRenameTrimsAndUpdatesTitle() async {
        await manyConversations()
        let ok = await store.rename("c_1", to: "  새 이름 ")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.conversations.first { $0.chatId == "c_1" }?.title, "새 이름")
        XCTAssertEqual(api.updateCalls.last?.title, "새 이름")
        let blank = await store.rename("c_1", to: "   ")
        XCTAssertFalse(blank)
        XCTAssertEqual(api.updateCalls.count, 1)
    }

    func testDeleteRemovesConversationAndMessages() async {
        await manyConversations()
        api.serverMessages = [msg("m_1", chat: "c_2", at: "2026-11-14T09:00:00.000000+09:00")]
        await store.open("c_2")
        XCTAssertNotNil(store.messages["c_2"])
        let ok = await store.delete("c_2")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1", "c_3"])
        XCTAssertNil(store.messages["c_2"])
        XCTAssertEqual(api.deleteCalls, ["c_2"])
    }

    func testDeletedChatIgnoresLateEvents() async {
        await manyConversations()
        let ok = await store.delete("c_2")
        XCTAssertTrue(ok)
        store.apply(.messageCreated(msg("m_late", chat: "c_2", at: "2026-11-14T09:00:00.000000+09:00")))
        store.apply(.messageUpdated(msg("m_late", chat: "c_2", at: "2026-11-14T09:00:01.000000+09:00")))
        store.apply(.typing(chatId: "c_2"))
        XCTAssertNil(store.messages["c_2"])
        XCTAssertFalse(store.typingChatIds.contains("c_2"))
        await store.resync()
        XCTAssertFalse(api.messageCalls.contains { $0.chatId == "c_2" })
        // 다른 대화의 이벤트는 그대로 받는다.
        store.apply(.messageCreated(msg("m_ok", chat: "c_1", at: "2026-11-14T09:00:00.000000+09:00")))
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_ok"])
    }

    func testFailedDeleteKeepsReceivingEvents() async {
        await manyConversations()
        api.mutationError = .unreachable
        let ok = await store.delete("c_2")
        XCTAssertFalse(ok)
        store.apply(.messageCreated(msg("m_1", chat: "c_2", at: "2026-11-14T09:00:00.000000+09:00")))
        XCTAssertEqual(store.messages["c_2"]?.map(\.id), ["m_1"])
    }

    func testDeleteTreatsNotFoundAsDone() async {
        await manyConversations()
        api.mutationError = .notFound
        let ok = await store.delete("c_2")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1", "c_3"])
    }

    func testMutationRollsBackOnFailure() async {
        api.archivedCountValue = 2
        await manyConversations()
        api.serverMessages = [msg("m_1", chat: "c_2", at: "2026-11-14T09:00:00.000000+09:00")]
        await store.open("c_2")
        let before = store.conversations
        api.mutationError = .unreachable
        for attempt in 0..<4 {
            let ok: Bool
            switch attempt {
            case 0: ok = await store.rename("c_2", to: "x")
            case 1: ok = await store.setPinned("c_2", true)
            case 2: ok = await store.setArchived("c_2", true)
            default: ok = await store.delete("c_2")
            }
            XCTAssertFalse(ok)
            XCTAssertEqual(store.conversations, before)
            XCTAssertEqual(store.archivedCount, 2)
            XCTAssertEqual(store.messages["c_2"]?.count, 1)
            XCTAssertEqual(store.lastMutationError, "변경 실패 · 연결 확인 필요")
        }
    }

    func testBulkArchiveRemovesAll() async {
        await manyConversations()
        let failed = await store.bulk(.archive, ids: ["c_1", "c_2", "c_3"])
        XCTAssertEqual(failed, 0)
        XCTAssertTrue(store.conversations.isEmpty)
        XCTAssertEqual(store.archivedCount, 3)
        XCTAssertNil(store.lastMutationError)
    }

    func testBulkPartialFailureRollsBackOnlyFailed() async {
        await manyConversations()
        api.failingMutationIds = ["c_2"]
        let failed = await store.bulk(.archive, ids: ["c_1", "c_2", "c_3"])
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_2"])
        XCTAssertEqual(store.archivedCount, 2)
        XCTAssertEqual(store.lastMutationError, "1개 변경 실패 · 연결 확인 필요")
    }

    func testBulkPinOnlyUnpinned() async {
        await manyConversations()
        _ = await store.setPinned("c_2", true)
        let before = api.updateCalls.count
        let failed = await store.bulk(.pin, ids: ["c_1", "c_2", "c_3"])
        XCTAssertEqual(failed, 0)
        XCTAssertEqual(api.updateCalls.count - before, 2)
        XCTAssertFalse(api.updateCalls.dropFirst(before).contains { $0.chatId == "c_2" })
        XCTAssertTrue(store.conversations.allSatisfy(\.pinned))
    }

    func testBulkUnpinOnlyPinned() async {
        await manyConversations()
        _ = await store.setPinned("c_1", true)
        _ = await store.setPinned("c_3", true)
        let before = api.updateCalls.count
        let failed = await store.bulk(.unpin, ids: ["c_1", "c_2", "c_3"])
        XCTAssertEqual(failed, 0)
        let calls = api.updateCalls.dropFirst(before)
        XCTAssertEqual(Set(calls.map(\.chatId)), ["c_1", "c_3"])
        XCTAssertTrue(calls.allSatisfy { $0.pinned == false })
        XCTAssertTrue(store.conversations.allSatisfy { !$0.pinned })
    }

    func testBulkDeleteRemovesAndReportsFailures() async {
        await manyConversations()
        api.deleteFailingIds = ["c_2"]
        let failed = await store.bulk(.delete, ids: ["c_1", "c_2", "c_3"])
        XCTAssertEqual(failed, 1)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_2"])
        XCTAssertEqual(api.deleteCalls, ["c_1", "c_2", "c_3"])
        XCTAssertEqual(store.lastMutationError, "1개 변경 실패 · 연결 확인 필요")
    }

    func testConversationLookupConsultsArchivedList() async {
        var archived = conv("c_arch")
        archived.archived = 1
        archived.title = "옛 대화"
        api.archivedList = [archived]
        XCTAssertNil(store.conversation("c_arch"))
        _ = await store.archived()
        XCTAssertEqual(store.conversation("c_arch")?.title, "옛 대화")
        XCTAssertEqual(store.conversation("c_arch")?.isArchived, true)
        // 보관 대화 이름 바꾸기는 보관 목록 사본을 고친다.
        let renamed = await store.rename("c_arch", to: "새 이름")
        XCTAssertTrue(renamed)
        XCTAssertEqual(store.conversation("c_arch")?.title, "새 이름")
        // 보관 해제나 삭제에 성공하면 보관 목록에서 빠진다.
        let deleted = await store.delete("c_arch", fromArchive: true)
        XCTAssertTrue(deleted)
        XCTAssertNil(store.conversation("c_arch"))
    }

    func testRollbackKeepsWebSocketUpdatesThatArrivedInFlight() async {
        await manyConversations()
        let s = store!
        // 같은 대화(이름 바꾸기)와 다른 대화(보관) 모두 요청 중에 온 갱신이 살아남는다.
        api.mutationError = .unreachable
        api.mutationGate = { await MainActor.run { s.apply(.messageCreated(msg("m_ws1", chat: "c_2", content: "새 답", at: "2026-11-14T10:00:00.000000+09:00"))) } }
        let renamed = await store.rename("c_2", to: "x")
        XCTAssertFalse(renamed)
        let c2 = store.conversations.first { $0.chatId == "c_2" }
        XCTAssertNil(c2?.title)
        XCTAssertEqual(c2?.lastMessage, "새 답")
        XCTAssertEqual(store.messages["c_2"]?.map(\.id), ["m_ws1"])

        api.mutationGate = { await MainActor.run { s.apply(.messageCreated(msg("m_ws2", chat: "c_3", content: "다른 대화", at: "2026-11-14T10:05:00.000000+09:00"))) } }
        let archived = await store.setArchived("c_1", true)
        XCTAssertFalse(archived)
        XCTAssertEqual(store.archivedCount, 0)
        let ids = store.conversations.map(\.chatId)
        XCTAssertEqual(Set(ids), ["c_1", "c_2", "c_3"])
        XCTAssertEqual(store.conversations.first { $0.chatId == "c_3" }?.lastMessage, "다른 대화")
        XCTAssertEqual(store.conversations.first { $0.chatId == "c_1" }?.title, nil)

        let pinned = await store.setPinned("c_3", true)
        XCTAssertFalse(pinned)
        XCTAssertFalse(store.conversations.first { $0.chatId == "c_3" }?.pinned ?? true)
        XCTAssertEqual(store.conversations.first { $0.chatId == "c_3" }?.lastMessage, "다른 대화")
    }

    /// 두 칸 화면이 열린 대화를 닫는 신호: 서버가 보관·삭제를 확인했을 때만 부른다(실패·보관 해제에는 부르지 않는다).
    func testConversationRemovedFiresOnlyAfterServerConfirms() async {
        await manyConversations()
        var removed: [String] = []
        store.onConversationRemoved = { removed.append($0) }
        api.mutationError = .unreachable
        _ = await store.setArchived("c_2", true)
        _ = await store.delete("c_3")
        XCTAssertEqual(removed, [], "실패하면 열린 대화는 그대로")
        api.mutationError = nil
        _ = await store.setArchived("c_2", true)
        _ = await store.delete("c_3")
        XCTAssertEqual(removed, ["c_2", "c_3"])
        _ = await store.setArchived("c_2", false)
        XCTAssertEqual(removed, ["c_2", "c_3"], "보관 해제는 닫지 않는다")
        _ = await store.bulk(.archive, ids: ["c_1"])
        XCTAssertEqual(removed, ["c_2", "c_3", "c_1"], "묶음 동작도 건마다 확인 뒤")
    }

    func testArchiveRollbackRestoresRowAtOriginalPosition() async {
        await manyConversations()
        api.mutationError = .unreachable
        _ = await store.setArchived("c_2", true)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1", "c_2", "c_3"])
        _ = await store.setPinned("c_3", true)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1", "c_2", "c_3"])
    }

    func testArchiveUnknownChatDoesNotCountAndDeleteUnknownDoesNotUncount() async {
        api.archivedCountValue = 2
        await manyConversations()
        _ = await store.setArchived("c_zzz", true)
        XCTAssertEqual(store.archivedCount, 2)
        _ = await store.delete("c_zzz")
        XCTAssertEqual(store.archivedCount, 2)
        _ = await store.delete("c_zzz", fromArchive: true)
        XCTAssertEqual(store.archivedCount, 1)
        api.mutationError = .unreachable
        _ = await store.delete("c_yyy", fromArchive: true)
        XCTAssertEqual(store.archivedCount, 1)
    }

    func testUnarchiveDecrementsCountAndRefreshes() async {
        api.archivedCountValue = 2
        await manyConversations()
        XCTAssertEqual(store.archivedCount, 2)
        // 서버는 보관 해제 뒤 개수 1과 복귀한 대화를 돌려준다.
        api.archivedCountValue = 1
        api.conversationsList.append(conv("c_back"))
        let ok = await store.setArchived("c_back", false)
        XCTAssertTrue(ok)
        XCTAssertEqual(api.updateCalls.last?.archived, false)
        XCTAssertEqual(store.archivedCount, 1)
        XCTAssertTrue(store.conversations.contains { $0.chatId == "c_back" })
        // 실패하면 개수는 원래대로.
        api.mutationError = .unreachable
        let failed = await store.setArchived("c_back", false)
        XCTAssertFalse(failed)
        XCTAssertEqual(store.archivedCount, 1)
    }

    func testRenameAndPinUnknownChatReturnFalse() async {
        await manyConversations()
        let renamed = await store.rename("c_zzz", to: "x")
        let pinned = await store.setPinned("c_zzz", true)
        XCTAssertFalse(renamed)
        XCTAssertFalse(pinned)
        XCTAssertTrue(api.updateCalls.isEmpty)
    }

    func testRefreshReadsArchivedCountAndArchivedListUsesArchivedPage() async {
        api.archivedCountValue = 3
        api.archivedList = [{ var c = conv("c_old"); c.archived = 1; return c }()]
        await store.refresh()
        XCTAssertEqual(store.archivedCount, 3)
        XCTAssertEqual(store.conversations.map(\.chatId), ["c_1"])
        let list = await store.archived()
        XCTAssertEqual(list?.map(\.chatId), ["c_old"])
        api.conversationsError = .unreachable
        let failed = await store.archived()
        XCTAssertNil(failed)
    }

    func testSearchReturnsResultsAndIgnoresBlank() async {
        api.searchResults = SearchResults(conversations: [conv("c_1")], messages: [])
        let blank = await store.search("  ")
        XCTAssertNil(blank)
        XCTAssertTrue(api.searchCalls.isEmpty)
        let found = await store.search(" NAS ")
        XCTAssertEqual(found?.conversations.map(\.chatId), ["c_1"])
        XCTAssertEqual(api.searchCalls, ["NAS"])
    }

    private func bulkMessages(count: Int, chat: String = "c_1") -> [ChatMessage] {
        (0..<count).map { i in
            msg("m_\(i)", chat: chat, at: "2026-11-14T09:00:00.\(String(format: "%06d", i))+09:00")
        }
    }

    func testLoadUntilFindsOlderMessage() async {
        api.serverMessages = bulkMessages(count: 130)
        await store.open("c_1")
        XCTAssertNil(store.messages["c_1"]?.first { $0.id == "m_5" })
        let found = await store.loadUntil(messageId: "m_5", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertNotNil(store.messages["c_1"]?.first { $0.id == "m_5" })
        // 첫 페이지(open) 뒤 두 페이지를 더 거슬렀다.
        XCTAssertEqual(api.messageCalls.filter { $0.before != nil }.count, 2)
    }

    func testLoadUntilOpensChatFirstWhenNeverOpened() async {
        api.serverMessages = bulkMessages(count: 60)
        let found = await store.loadUntil(messageId: "m_2", in: "c_1")
        XCTAssertTrue(found)
    }

    func testLoadUntilGivesUpAfterPageCap() async {
        api.serverMessages = bulkMessages(count: 1200)
        await store.open("c_1")
        // m_0은 서버에 있지만 1000개(20페이지)보다 앞이라 찾지 못한다.
        let found = await store.loadUntil(messageId: "m_0", in: "c_1")
        XCTAssertFalse(found)
        XCTAssertEqual(api.messageCalls.filter { $0.before != nil }.count, 20)
        XCTAssertNil(store.messages["c_1"]?.first { $0.id == "m_0" })
    }

    func testLoadUntilStopsAtStartOfHistory() async {
        api.serverMessages = bulkMessages(count: 70)
        await store.open("c_1")
        let found = await store.loadUntil(messageId: "m_nope", in: "c_1")
        XCTAssertFalse(found)
        XCTAssertEqual(api.messageCalls.filter { $0.before != nil }.count, 1)
    }

    func testIsAnsweringFollowsStreamingReply() {
        XCTAssertFalse(store.isAnswering("c_1"))
        store.apply(.messageCreated(msg("m_1", status: .streaming, at: nowStamp)))
        XCTAssertTrue(store.isAnswering("c_1"))
        var done = msg("m_1", status: .final, at: nowStamp)
        done.updatedAt = "2999-01-01T00:00:00.000000+09:00"
        store.apply(.messageUpdated(done))
        XCTAssertFalse(store.isAnswering("c_1"))
    }

    func testIsAnsweringUsesServerFlagAndClearsWhenReplyFinishes() async {
        api.conversationsList = [{ var c = conv("c_1"); c.answering = true; return c }()]
        await store.refresh()
        XCTAssertTrue(store.isAnswering("c_1"))
        store.apply(.messageCreated(msg("m_1", status: .final, at: nowStamp)))
        XCTAssertFalse(store.isAnswering("c_1"))
    }

    func testIsAnsweringRightAfterSendButNotWhenFailed() async {
        await store.refresh()
        var sent = msg("m_0", role: .user, at: nowStamp)
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        XCTAssertTrue(store.isAnswering("c_1"))
        var legacy = msg("m_x", chat: "c_2", role: .user, at: nowStamp)  // dispatch_state 없는 옛 행
        legacy.dispatchState = nil
        store.apply(.messageCreated(legacy))
        XCTAssertFalse(store.isAnswering("c_2"))
        var stale = msg("m_s", chat: "c_3", status: .streaming, at: "2026-11-14T08:00:00.000000+09:00")
        stale.updatedAt = "2026-11-14T08:00:00.000000+09:00"
        store.apply(.messageCreated(stale))
        XCTAssertFalse(store.isAnswering("c_3"))
        api.sendError = .unreachable
        await store.send(text: "다시", in: "c_1")
        XCTAssertFalse(store.isAnswering("c_1"))
    }

    /// 서버와 같은 형식(마이크로초·시간대 오프셋)의 시각: 지금부터 seconds초 뒤.
    private func serverStamp(_ seconds: TimeInterval) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSxxx"
        return f.string(from: Date.now.addingTimeInterval(seconds))
    }

    private func stopLine(_ id: String, at: String) -> ChatMessage {
        msg(id, role: .system, content: "답변 중단됨", at: at)
    }

    func testStopBeforeAnyReplyEndsAnswering() async {
        // 서버 표시가 아직 답변 중이고 입력 중 이벤트도 왔지만, 답이 나오기 전에 멈췄다.
        api.conversationsList = [{ var c = conv("c_1"); c.answering = true; return c }()]
        await store.refresh()
        var sent = msg("m_0", role: .user, at: serverStamp(-3))
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        store.apply(.typing(chatId: "c_1"))
        XCTAssertTrue(store.isAnswering("c_1"))
        XCTAssertTrue(store.canStop("c_1"))
        store.apply(.messageCreated(stopLine("m_s", at: serverStamp(-1))))
        XCTAssertFalse(store.isAnswering("c_1"))
        XCTAssertFalse(store.canStop("c_1"))
        XCTAssertFalse(store.conversations[0].answering)
        XCTAssertFalse(store.typingChatIds.contains("c_1"))
        XCTAssertFalse(store.hasAnswering)
    }

    func testTypingStoppedClearsTypingAtOnce() async {
        api.conversationsList = [conv("c_1")]
        await store.refresh()
        store.apply(.messageCreated(msg("m_a", role: .assistant, at: serverStamp(-1))))
        // 답이 끝난 뒤 늦게 온 입력 중 틱이 다시 켰다. 코어가 입력 중 루프를 끝내면 typing.stopped가 온다.
        store.apply(.typing(chatId: "c_1"))
        XCTAssertTrue(store.isAnswering("c_1"))
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertFalse(store.typingChatIds.contains("c_1"))
        XCTAssertFalse(store.isAnswering("c_1"))
        // 다른 대화의 입력 중은 그대로다.
        store.apply(.typing(chatId: "c_2"))
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertTrue(store.typingChatIds.contains("c_2"))
    }

    /// 도구 사이의 중간 답이 끝나도 턴은 열려 있다: 답변 중이 다음 입력 중 틱까지 꺼지지 않는다(활동 줄이 접혔다 펼쳐지는
    /// 깜빡임). 입력 중 표시만 내리고, 턴은 typing.stopped에서 닫는다.
    func testInterimAnswerKeepsTheTurnOpenUntilTypingStops() async {
        api.conversationsList = [conv("c_1")]
        await store.refresh()
        store.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }  // 이 테스트 동안 시간 초과는 없다
        var sent = msg("m_0", role: .user, at: serverStamp(-5))
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(msg("m_t", role: .tool, at: serverStamp(-4))))
        store.apply(.messageCreated(msg("m_a1", role: .assistant, status: .streaming, at: serverStamp(-3))))
        var interim = msg("m_a1", role: .assistant, status: .final, at: serverStamp(-3))
        interim.updatedAt = serverStamp(-2)
        store.apply(.messageUpdated(interim))
        XCTAssertFalse(store.typingChatIds.contains("c_1"), "입력 중 칸은 내린다")
        XCTAssertTrue(store.isAnswering("c_1"), "턴은 아직 열려 있다")
        XCTAssertTrue(store.isAnswering("c_1", ignoringLocal: true))
        store.apply(.typing(chatId: "c_1"))  // 다음 틱
        store.apply(.messageCreated(msg("m_final", role: .assistant, status: .final, at: serverStamp(-1))))
        XCTAssertTrue(store.isAnswering("c_1"), "끝 이벤트 전에는 최종 답인지 모른다")
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertFalse(store.isAnswering("c_1"))
        XCTAssertFalse(store.hasAnswering)
    }

    /// 끝 이벤트가 없는 예전 플러그인: 마지막 틱 뒤 typingTimeout이 지나면 턴을 닫는다(최종 답이 와도 줄이지 않는다:
    /// 늦거나 몰려 오는 이벤트에 다시 깜빡이지 않게). 시계 대신 store.sleep을 바꿔 넣는다. 멈춤 줄은 바로 닫는다.
    func testOpenTurnClosesOnlyAfterTypingTimeoutWithoutTicks() async {
        api.conversationsList = [conv("c_1"), conv("c_2")]
        await store.refresh()
        let waited = DurationLog()
        store.sleep = { duration in
            await waited.add(duration)
            try await Task.sleep(for: .seconds(3600))  // 시간이 흐르지 않는다(다음 타이머가 취소한다)
        }
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(msg("m_a", role: .assistant, status: .final, at: serverStamp(-1))))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertTrue(store.isAnswering("c_1"), "최종 답만으로는 닫지 않는다")
        XCTAssertTrue(store.isTurnOpen("c_1"))
        let durations = await waited.all
        XCTAssertFalse(durations.isEmpty)
        XCTAssertTrue(durations.allSatisfy { $0 == ChatStore.typingTimeout }, "타이머는 늘 typingTimeout: \(durations)")
        // 마지막 틱 뒤 시간이 다 됐다: 새 타이머가 바로 끝난다.
        store.sleep = { _ in }
        store.apply(.typing(chatId: "c_1"))
        for _ in 0..<20 { await Task.yield() }
        XCTAssertFalse(store.isTurnOpen("c_1"))
        XCTAssertFalse(store.isAnswering("c_1"))
        store.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        store.apply(.typing(chatId: "c_2"))
        store.apply(.messageCreated(msg("m_s", chat: "c_2", role: .system, content: "답변 중단됨", at: serverStamp(0))))
        XCTAssertFalse(store.isAnswering("c_2"))
    }

    /// 코어는 턴 중간에도 typing.stopped를 한 번 보낸다(실서버: 질문 직후). 답이 아직 없으면 턴은 열어 둔다.
    func testTypingStoppedBeforeAnyAnswerKeepsTheTurnOpen() async {
        api.conversationsList = [conv("c_1")]
        await store.refresh()
        store.sleep = { _ in try await Task.sleep(for: .seconds(3600)) }
        var sent = msg("m_0", role: .user, at: serverStamp(-2))
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        store.apply(.typing(chatId: "c_1"))
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertFalse(store.typingChatIds.contains("c_1"), "입력 중 표시는 내린다")
        XCTAssertTrue(store.isTurnOpen("c_1"), "답이 없으니 턴은 열린 채")
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(msg("m_a", role: .assistant, status: .final, at: serverStamp(-1))))
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertFalse(store.isTurnOpen("c_1"), "답 뒤의 끝 이벤트는 턴을 닫는다")
        XCTAssertFalse(store.isAnswering("c_1"))
    }

    func testTypingStoppedDecodesAndUnknownEventsIgnored() {
        XCTAssertEqual(EventStream.decode(#"{"type":"typing.stopped","data":{"chat_id":"c_1"}}"#), .typingStopped(chatId: "c_1"))
        XCTAssertEqual(EventStream.decode(#"{"type":"typing.stopped","data":{}}"#), .unknown)
        XCTAssertEqual(EventStream.decode(#"{"type":"typing.paused","data":{"chat_id":"c_1"}}"#), .unknown)
    }

    func testStaleListRefreshDoesNotTurnAnsweringBackOn() async {
        api.conversationsList = [conv("c_1")]
        await store.refresh()
        var sent = msg("m_0", role: .user, at: serverStamp(-5))
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        store.apply(.messageCreated(msg("m_a", role: .assistant, status: .streaming, at: serverStamp(-2))))
        // 목록 응답은 답이 끝나기 전에 만들어졌고(answering=true), 그 사이 WS로 최종 답이 왔다.
        api.conversationsList = [{ var c = conv("c_1"); c.answering = true; return c }()]
        let s = store!
        let final = msg("m_a", role: .assistant, status: .final, at: serverStamp(-1))
        api.conversationsGate = { await MainActor.run { s.apply(.messageUpdated(final)) } }
        await store.refresh()
        XCTAssertFalse(store.conversations.first { $0.chatId == "c_1" }!.answering)
        XCTAssertFalse(store.isAnswering("c_1"))
        // 끝난 뒤에 시작한 요청의 answering=true는 그대로 믿는다(다음 턴).
        api.conversationsGate = nil
        await store.refresh()
        XCTAssertTrue(store.conversations.first { $0.chatId == "c_1" }!.answering)
        // 요청 중에 답이 끝났어도, 그 뒤 다음 턴(내 메시지)이 시작됐으면 서버 표시를 믿는다.
        var next = msg("m_1", role: .user, at: serverStamp(0))
        next.dispatchState = "delivered"
        let final2 = msg("m_a", role: .assistant, status: .final, at: serverStamp(-1))
        api.conversationsGate = { await MainActor.run { s.apply(.messageUpdated(final2)); s.apply(.messageCreated(next)) } }
        await store.refresh()
        XCTAssertTrue(store.conversations.first { $0.chatId == "c_1" }!.answering)
    }

    func testQueuedMessageSentAfterStopIsAnsweringAgain() async {
        await store.refresh()
        var sent = msg("m_0", role: .user, at: serverStamp(-5))
        sent.dispatchState = "delivered"
        store.apply(.messageCreated(sent))
        // 멈추기 전에 대기했던 메시지(created_at은 멈춘 줄보다 앞)가 멈춘 뒤 넘어갔다.
        var queued = queuedMessage("m_q", at: serverStamp(-4))
        store.apply(.messageCreated(queued))
        store.apply(.messageCreated(stopLine("m_s", at: serverStamp(-3))))
        XCTAssertFalse(store.isAnswering("c_1"))
        queued.dispatchState = "delivered"
        queued.updatedAt = serverStamp(-1)
        store.apply(.messageUpdated(queued))
        XCTAssertTrue(store.isAnswering("c_1"))
    }

    func testImageLoaderRemembersFailureBriefly() async {
        let loader = store.images
        var clock = Date.now
        loader.now = { clock }
        api.attachmentDataError = .notFound
        let first = await loader.image(for: "a_gone")
        XCTAssertNil(first)
        let again = await loader.image(for: "a_gone")
        XCTAssertNil(again)
        XCTAssertEqual(api.attachmentDataCalls, ["a_gone"], "실패를 기억하는 동안 다시 요청하지 않는다")
        clock = clock.addingTimeInterval(ImageLoader.failureTTL + 1)
        _ = await loader.image(for: "a_gone")
        XCTAssertEqual(api.attachmentDataCalls, ["a_gone", "a_gone"], "시간이 지나면 다시 받는다")
    }

    func testInboxEventsForwarded() {
        var forwarded: [ServerEvent] = []
        store.onInboxEvent = { forwarded.append($0) }
        let p = Prompt(id: "p_1", kind: "clarify", chatId: "c_1", state: "open", answer: nil,
                       createdAt: "2026-11-14T09:00:00.000000+09:00", resolvedAt: nil,
                       payload: PromptPayload(question: "?", choices: ["a"]))
        store.apply(.promptCreated(p))
        XCTAssertEqual(forwarded, [.promptCreated(p)])
    }

    func testApplyCreatedAppendsOnce() {
        let m = msg("m_1", at: "2026-11-14T08:01:00.000000+09:00")
        store.apply(.messageCreated(m))
        store.apply(.messageCreated(m))
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_1"])
    }

    func testApplyUpdatedReplacesContentAndStatus() {
        store.apply(.messageCreated(msg("m_1", content: "안", status: .streaming, at: "2026-11-14T08:01:00.000000+09:00")))
        var updated = msg("m_1", content: "안녕하세요", status: .final, at: "2026-11-14T08:01:00.000000+09:00")
        updated.updatedAt = "2026-11-14T08:01:05.000000+09:00"
        store.apply(.messageUpdated(updated))
        let list = store.messages["c_1"] ?? []
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.content, "안녕하세요")
        XCTAssertEqual(list.first?.status, .final)
    }

    func testSendOptimisticThenReplacedByServerEcho() async {
        let outcome = await store.send(text: "hi", in: "c_1")
        XCTAssertEqual(outcome, .sent(chatId: "c_1", messageId: "m_1", autoRouted: nil))
        let clientMsgId = api.sendCalls.first?.clientMsgId
        // 서버가 같은 메시지를 WS로도 내보낸다.
        let echo = api.serverMessages[0]
        store.apply(.messageCreated(echo))
        let list = store.messages["c_1"] ?? []
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.id, echo.id)
        XCTAssertEqual(list.first?.clientMsgId, clientMsgId)
        XCTAssertFalse(list.first?.isLocal ?? true)
    }

    // MARK: - 첨부

    private func draft(_ name: String, kind: String = "file") -> DraftAttachment {
        DraftAttachment(kind: kind, name: name, data: Data(name.utf8), mime: kind == "image" ? "image/jpeg" : "text/plain")
    }

    func testSendUploadsThenSendsIds() async {
        let outcome = await store.send(text: "봐줘", attachments: [draft("a.jpg", kind: "image"), draft("b.txt")], in: "c_1")
        guard case .sent = outcome else { return XCTFail("보내기 성공이어야 함: \(outcome)") }
        XCTAssertEqual(api.uploadCalls, ["a.jpg", "b.txt"])
        XCTAssertEqual(api.sendAttachmentIds, [["a_a.jpg", "a_b.txt"]])
        XCTAssertTrue(store.drafts.isEmpty)
    }

    func testAttachmentOnlyMessageSendsWithEmptyText() async {
        let outcome = await store.send(text: "  ", attachments: [draft("a.txt")], in: "c_1")
        guard case .sent = outcome else { return XCTFail("글 없이도 보내져야 함: \(outcome)") }
        XCTAssertEqual(api.sendCalls.first?.text, "")
        let blank = await store.send(text: "  ", in: "c_1")
        XCTAssertEqual(blank, .failed)
    }

    func testLocalFileOfflineReportsNoticeThenReusesDownload() async throws {
        let att = Attachment(id: "a_\(UUID().uuidString)", kind: "file", name: "로그.txt", mime: "text/plain", size: 5)
        api.attachmentDataError = .unreachable
        let none = await store.localFile(for: att)
        XCTAssertNil(none)
        XCTAssertEqual(store.lastMutationError, "불러오기 실패")

        api.attachmentDataError = nil
        let fetched = await store.localFile(for: att)
        let url = try XCTUnwrap(fetched)
        XCTAssertEqual(url.lastPathComponent, "로그.txt")
        XCTAssertEqual(try Data(contentsOf: url), Data("bytes".utf8))
        let again = await store.localFile(for: att)
        XCTAssertEqual(again, url)
        XCTAssertEqual(api.attachmentDataCalls.count, 2, "성공한 뒤에는 저장된 파일을 다시 쓴다")
    }

    func testProgressThrottleDropsSmallAndFastTicks() {
        let throttle = ProgressThrottle()
        let t0 = Date(timeIntervalSince1970: 1000)
        XCTAssertTrue(throttle.shouldReport(0.10, now: t0))
        XCTAssertFalse(throttle.shouldReport(0.12, now: t0.addingTimeInterval(1)), "5% 미만")
        XCTAssertFalse(throttle.shouldReport(0.50, now: t0.addingTimeInterval(0.05)), "100ms 미만")
        XCTAssertTrue(throttle.shouldReport(0.50, now: t0.addingTimeInterval(0.2)))
        XCTAssertTrue(throttle.shouldReport(1, now: t0.addingTimeInterval(0.21)), "끝은 항상 통과")
    }

    func testFailedUploadKeepsDraftForRetry() async throws {
        api.failUploadNames = ["b.txt"]
        let outcome = await store.send(text: "봐줘", attachments: [draft("a.jpg", kind: "image"), draft("b.txt")], in: "c_1")
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(api.sendCalls.isEmpty, "업로드가 실패하면 메시지를 보내지 않는다")
        let failed = try XCTUnwrap(store.messages["c_1"]?.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertTrue(failed.needsRetry)
        XCTAssertEqual(failed.content, "봐줘")
        XCTAssertEqual(failed.attachments.map(\.name), ["a.jpg", "b.txt"])
        let states = try XCTUnwrap(store.drafts[failed.id]).map(\.state)
        XCTAssertEqual(states, [.uploaded("a_a.jpg"), .failed])

        // 다시 보내기는 실패한 것만 올린다.
        await store.retry(failed.id)
        XCTAssertEqual(api.uploadCalls, ["a.jpg", "b.txt", "b.txt"])
        XCTAssertEqual(api.sendAttachmentIds, [["a_a.jpg", "a_b.txt"]])
        XCTAssertEqual(store.messages["c_1"]?.count, 1)
        XCTAssertEqual(store.messages["c_1"]?.first?.isLocal, false)
        XCTAssertTrue(store.drafts.isEmpty)
    }

    func testSendFailureMarksFailedAndRetryResends() async throws {
        api.sendError = .unreachable
        let outcome = await store.send(text: "hi", in: "c_1")
        XCTAssertEqual(outcome, .failed)
        let failed = try XCTUnwrap(store.messages["c_1"]?.first)
        XCTAssertEqual(failed.status, .failed)
        XCTAssertEqual(store.connection, .offline)

        api.sendError = nil
        await store.retry(failed.id)
        XCTAssertEqual(api.sendCalls.count, 2)
        XCTAssertEqual(api.sendCalls[1].clientMsgId, api.sendCalls[0].clientMsgId)
        let list = store.messages["c_1"] ?? []
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list.first?.status, .final)
        XCTAssertFalse(list.first?.isLocal ?? true)
    }

    func testResyncMergesMissedMessages() async {
        let first = msg("m_1", at: "2026-11-14T08:01:00.000000+09:00")
        api.serverMessages = [first]
        await store.open("c_1")
        XCTAssertEqual(store.messages["c_1"]?.count, 1)

        // 연결이 끊긴 동안 서버에 두 개가 더 생긴다.
        api.serverMessages += [msg("m_2", role: .user, at: "2026-11-14T08:02:00.000000+09:00"),
                               msg("m_3", at: "2026-11-14T08:03:00.000000+09:00")]
        await store.resync()
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_1", "m_2", "m_3"])

        await store.resync()
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_1", "m_2", "m_3"])
    }

    func testNewConversationSendSwitchesToReturnedChatId() async {
        let outcome = await store.send(text: "새 이야기", in: nil)
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil))
        XCTAssertEqual(api.sendCalls.first?.chatId, nil)
        XCTAssertEqual(api.sendCalls.first?.route, true)
        XCTAssertEqual(store.messages["c_new"]?.map(\.content), ["새 이야기"])
        XCTAssertEqual(store.messages[ChatStore.draftChatId] ?? [], [])
        XCTAssertTrue(store.conversations.contains { $0.chatId == "c_new" })
    }

    func testResyncDeliversMissedFinalAfterNewerPostResponse() async {
        // 스트리밍 중인 답(T1)을 받아 둔다.
        api.serverMessages = [msg("m_a", content: "부분", status: .streaming, at: "2026-11-14T08:01:00.000000+09:00")]
        await store.open("c_1")
        // WS가 끊긴 동안 서버가 T2에 완료한다(놓침).
        api.serverMessages[0].content = "부분 완성"
        api.serverMessages[0].status = .final
        api.serverMessages[0].updatedAt = "2026-11-14T08:02:00.000000+09:00"
        // 그 뒤 REST로 보낸 메시지 응답은 더 새 시각(T3)을 가진다.
        _ = await store.send(text: "다음", in: "c_1")
        await store.resync()
        let answer = store.messages["c_1"]?.first { $0.id == "m_a" }
        XCTAssertEqual(answer?.status, .final)
        XCTAssertEqual(answer?.content, "부분 완성")
    }

    func testSuccessfulRestCallClearsOfflineBackToStreamState() async {
        api.sendError = .unreachable
        _ = await store.send(text: "hi", in: "c_1")
        XCTAssertEqual(store.connection, .offline)
        await store.refresh()
        XCTAssertEqual(store.connection, .connecting) // WS를 아직 시작하지 않았으므로 마지막 WS 상태는 .connecting
    }

    // MARK: - 이전 기록

    /// 08:00:00 + i초 시각의 메시지 n개.
    private func history(_ n: Int, chat: String = "c_1") -> [ChatMessage] {
        (0..<n).map { i in
            msg(String(format: "m_%03d", i), chat: chat,
                at: String(format: "2026-11-14T08:%02d:%02d.000000+09:00", i / 60, i % 60))
        }
    }

    func testLoadOlderFetchesBeforeOldestWithoutDuplicates() async {
        api.serverMessages = history(120)
        await store.open("c_1")
        XCTAssertEqual(store.messages["c_1"]?.count, 50)
        XCTAssertTrue(store.hasOlder("c_1"))

        await store.loadOlder("c_1")
        XCTAssertEqual(api.messageCalls.last?.before, api.serverMessages[70].createdAt)
        XCTAssertEqual(store.messages["c_1"]?.count, 100)
        XCTAssertTrue(store.hasOlder("c_1"))

        await store.loadOlder("c_1")
        let ids = store.messages["c_1"]?.map(\.id) ?? []
        XCTAssertEqual(ids, api.serverMessages.map(\.id))
        XCTAssertEqual(Set(ids).count, 120)
        XCTAssertFalse(store.hasOlder("c_1"))
    }

    func testLoadOlderSkipsNoHistoryWhenOldRowArrivesViaResync() async {
        api.serverMessages = history(120)
        await store.open("c_1") // m_070…m_119
        // 받아 둔 구간보다 오래된 m_010이 나중에 수정되어(상태 갱신, 완료 정리 등) since로 들어온다.
        api.serverMessages[10].content = "수정됨"
        api.serverMessages[10].updatedAt = "2026-11-14T09:30:00.000000+09:00"
        await store.resync()
        XCTAssertEqual(store.messages["c_1"]?.first?.id, "m_010")

        // 이전 기록을 끝까지 불러오면 그 사이 구간(m_011…m_069)도 빠짐없이 들어와야 한다.
        var guardCount = 0
        while store.hasOlder("c_1"), guardCount < 10 {
            await store.loadOlder("c_1")
            guardCount += 1
        }
        let ids = store.messages["c_1"]?.map(\.id) ?? []
        XCTAssertEqual(ids, api.serverMessages.map(\.id))
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "m_010" }?.content, "수정됨")
        // 첫 요청은 받아 둔 연속 구간의 시작(m_070) 이전이어야 한다.
        XCTAssertEqual(api.messageCalls.first { $0.before != nil }?.before, api.serverMessages[70].createdAt)
    }

    func testShortHistoryHasNoOlder() async {
        api.serverMessages = history(3)
        await store.open("c_1")
        XCTAssertFalse(store.hasOlder("c_1"))
    }

    // MARK: - 오프라인에서 연 대화

    func testChatOpenedOfflineIsFetchedOnNextResync() async {
        api.serverMessages = history(2)
        api.failingChats = ["c_1"]
        let ok = await store.open("c_1")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.messages["c_1"] ?? [], [])

        api.failingChats = []
        await store.resync()
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_000", "m_001"])
    }

    func testResyncContinuesPastFailingChat() async {
        api.serverMessages = history(1, chat: "c_1") + history(1, chat: "c_2")
        await store.open("c_1")
        await store.open("c_2")
        api.serverMessages += [msg("n_1", chat: "c_1", at: "2026-11-14T09:00:00.000000+09:00"),
                               msg("n_2", chat: "c_2", at: "2026-11-14T09:00:00.000000+09:00")]
        // 어느 대화가 먼저 돌든 다른 하나는 받아야 한다(오프라인이 아닌 실패라면 계속한다).
        api.failingError = .server(500)
        for failing in ["c_1", "c_2"] {
            api.failingChats = [failing]
            await store.resync()
        }
        XCTAssertEqual(store.messages["c_1"]?.last?.id, "n_1")
        XCTAssertEqual(store.messages["c_2"]?.last?.id, "n_2")
    }

    // MARK: - 목록 미리보기

    func testPreviewSkipsToolSystemAndStreaming() async {
        await store.refresh()
        store.apply(.messageCreated(msg("m_1", role: .user, content: "질문", at: "2026-11-14T08:01:00.000000+09:00")))
        XCTAssertEqual(store.conversations.first?.lastMessage, "질문")
        store.apply(.messageCreated(msg("m_2", role: .assistant, content: "부", status: .streaming,
                                        at: "2026-11-14T08:02:00.000000+09:00")))
        store.apply(.messageCreated(msg("m_3", role: .tool, content: "🔧 ls", at: "2026-11-14T08:03:00.000000+09:00")))
        store.apply(.messageCreated(msg("m_4", role: .system, content: "⚠️", at: "2026-11-14T08:04:00.000000+09:00")))
        XCTAssertEqual(store.conversations.first?.lastMessage, "질문")
        XCTAssertEqual(store.conversations.first?.lastActiveAt, "2026-11-14T08:04:00.000000+09:00")
        // 스트리밍 답이 (도구 행보다 먼저 만들어졌더라도) 끝나면 미리보기가 된다.
        var done = msg("m_2", role: .assistant, content: "부분 완성", at: "2026-11-14T08:02:00.000000+09:00")
        done.updatedAt = "2026-11-14T08:05:00.000000+09:00"
        store.apply(.messageUpdated(done))
        XCTAssertEqual(store.conversations.first?.lastMessage, "부분 완성")
    }

    // MARK: - 토큰 오류

    func testUnauthorizedShowsDistinctStateAndClearsOnSuccess() async {
        api.conversationsError = .unauthorized
        await store.refresh()
        XCTAssertEqual(store.connection, .unauthorized)
        api.conversationsError = nil
        await store.refresh()
        XCTAssertEqual(store.connection, .connecting)
    }

    // MARK: - Hermes 전달 실패

    func testRetryResendsConfirmedMessageWhoseHandoffFailed() async throws {
        var sent = ChatMessage(id: "m_1", chatId: "c_1", role: .user, content: "hi", status: .final,
                               createdAt: "2026-11-14T08:01:00.000000+09:00",
                               updatedAt: "2026-11-14T08:01:01.000000+09:00", clientMsgId: "k1")
        sent.dispatchState = "failed"
        api.serverMessages = [sent]
        await store.open("c_1")
        let row = try XCTUnwrap(store.messages["c_1"]?.first)
        XCTAssertTrue(row.needsRetry)

        await store.retry("m_1")
        XCTAssertEqual(api.sendCalls.map(\.clientMsgId), ["k1"])
        XCTAssertEqual(api.sendCalls.first?.chatId, "c_1")
    }

    // MARK: - 라우팅 결과, 확인, 되돌리기

    func testAutoRoutedSendMovesDraftToRoutedChat() async {
        api.routeNext = PostMessageResponse(chatId: "c_1", message: serverMessage("m_9", chat: "c_1", clientMsgId: "k"),
                                            routed: "existing", candidate: nasCandidate)
        let outcome = await store.send(text: "NAS 질문", in: nil)
        XCTAssertEqual(outcome, .sent(chatId: "c_1", messageId: "m_9", autoRouted: nasCandidate))
        XCTAssertNil(store.messages[ChatStore.draftChatId])
        XCTAssertEqual(store.messages["c_1"]?.map(\.id), ["m_9"])
    }

    func testAskKeepsLocalMessageInDraft() async throws {
        api.routeNext = PostMessageResponse(chatId: nil, message: nil, routed: "ask", candidate: nasCandidate)
        let outcome = await store.send(text: "NAS 질문", in: nil)
        let draft = try XCTUnwrap(store.messages[ChatStore.draftChatId])
        XCTAssertEqual(draft.count, 1)
        XCTAssertTrue(draft[0].isLocal)
        XCTAssertEqual(draft[0].status, .final)
        XCTAssertEqual(outcome, .ask(nasCandidate, localId: draft[0].id))
    }

    private func askForNAS() async throws -> String {
        api.routeNext = PostMessageResponse(chatId: nil, message: nil, routed: "ask", candidate: nasCandidate)
        _ = await store.send(text: "NAS 질문", in: nil)
        return try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
    }

    func testConfirmContinueSendsToCandidate() async throws {
        let localId = try await askForNAS()
        let outcome = await store.confirmRoute(localId, continueIn: "c_1")
        XCTAssertEqual(api.sendCalls.last?.chatId, "c_1")
        XCTAssertEqual(api.sendCalls.last?.clientMsgId, localId)
        XCTAssertEqual(outcome, .sent(chatId: "c_1", messageId: "m_1", autoRouted: nil))
        XCTAssertNil(store.messages[ChatStore.draftChatId])
    }

    func testConfirmNewSendsRouteFalse() async throws {
        let localId = try await askForNAS()
        let outcome = await store.confirmRoute(localId, continueIn: nil)
        XCTAssertNil(api.sendCalls.last?.chatId)
        XCTAssertEqual(api.sendCalls.last?.route, false)
        XCTAssertEqual(api.sendCalls.last?.clientMsgId, localId)
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil))
    }

    func testConfirmContinueIntoMissingChatMarksFailed() async throws {
        let localId = try await askForNAS()
        api.sendError = .notFound
        let outcome = await store.confirmRoute(localId, continueIn: "c_1")
        XCTAssertEqual(outcome, .failed)
        XCTAssertEqual(store.messages[ChatStore.draftChatId]?.first?.status, .failed)
    }

    func testConfirmUnknownLocalIdFails() async {
        let outcome = await store.confirmRoute("nope", continueIn: "c_1")
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(api.sendCalls.isEmpty)
    }

    // MARK: - 화면을 떠난 뒤 도착한 ask, 되돌리기 재시도

    func testAskIsRecordedInStoreAndKeepsDraftLocked() async throws {
        let localId = try await askForNAS()
        XCTAssertEqual(store.pendingAsks, [localId: nasCandidate])
        // 새 대화 화면의 canSend를 막는 상태: draft에 실패하지 않은 낙관적 메시지가 정확히 하나.
        let draft = try XCTUnwrap(store.messages[ChatStore.draftChatId])
        XCTAssertEqual(draft.filter { $0.isLocal && $0.status != .failed }.map(\.id), [localId])
    }

    func testConfirmNewClearsPendingAskAndDraft() async throws {
        let localId = try await askForNAS()
        _ = await store.confirmRoute(localId, continueIn: nil)
        XCTAssertTrue(store.pendingAsks.isEmpty)
        XCTAssertNil(store.messages[ChatStore.draftChatId])
    }

    func testConfirmContinueClearsPendingAsk() async throws {
        let localId = try await askForNAS()
        _ = await store.confirmRoute(localId, continueIn: "c_1")
        XCTAssertTrue(store.pendingAsks.isEmpty)
    }

    func testFailedConfirmClearsPendingAskAndLeavesRetryableMessage() async throws {
        let localId = try await askForNAS()
        api.sendError = .unreachable
        let outcome = await store.confirmRoute(localId, continueIn: nil)
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(store.pendingAsks.isEmpty)
        XCTAssertEqual(store.messages[ChatStore.draftChatId]?.first?.status, .failed)
    }

    // MARK: - 멈추기와 대기열

    private func queuedMessage(_ id: String, at: String, chat: String = "c_1") -> ChatMessage {
        var m = msg(id, chat: chat, role: .user, content: "다음 질문", at: at)
        m.dispatchState = "queued"
        return m
    }

    func testInterruptedStatusDecodes() throws {
        let json = """
        {"id":"m1","chat_id":"c_1","role":"assistant","content":"절반","status":"interrupted",\
        "created_at":"a","updated_at":"a","client_msg_id":null}
        """
        let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
        let m = try dec.decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(m.status, .interrupted)
        XCTAssertFalse(m.isQueued)
    }

    func testUnknownStatusDecodesAsFinal() throws {
        let json = """
        {"id":"m1","chat_id":"c_1","role":"assistant","content":"x","status":"weird",\
        "created_at":"a","updated_at":"a","dispatch_state":"queued"}
        """
        let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
        let m = try dec.decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertEqual(m.status, .final)
        XCTAssertTrue(m.isQueued)
    }

    func testStopCallsAPIAndReturnsResult() async {
        let first = await store.stop("c_1")
        XCTAssertTrue(first)
        XCTAssertEqual(api.stopCalls, ["c_1"])
        api.stopResult = .success(false)
        let second = await store.stop("c_1")
        XCTAssertFalse(second)
        api.stopResult = .failure(.unreachable)
        let third = await store.stop("c_1")
        XCTAssertFalse(third)
    }

    func testCancelQueuedRemovesMessage() async {
        store.apply(.messageCreated(queuedMessage("m_q", at: "2026-11-14T09:00:00.000000+09:00")))
        XCTAssertEqual(store.messages["c_1"]?.count, 1)
        let ok = await store.cancelQueued("m_q")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.cancelQueuedCalls, ["m_q"])
        XCTAssertEqual(store.messages["c_1"]?.count, 0)
        XCTAssertNil(store.lastMutationError)
    }

    func testCancelQueuedConflictKeepsMessage() async {
        store.apply(.messageCreated(queuedMessage("m_q", at: "2026-11-14T09:00:00.000000+09:00")))
        api.cancelQueuedError = .conflict(nil)
        let ok = await store.cancelQueued("m_q")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.messages["c_1"]?.count, 1)
        XCTAssertEqual(store.lastMutationError, "이미 전송됨")
    }

    func testMessageDeletedEventRemovesMessage() async {
        store.apply(.messageCreated(queuedMessage("m_q", at: "2026-11-14T09:00:00.000000+09:00")))
        store.apply(.messageDeleted(id: "m_q", chatId: "c_1"))
        XCTAssertEqual(store.messages["c_1"]?.count, 0)
        let event = EventStream.decode(#"{"type":"message.deleted","data":{"id":"m_q","chat_id":"c_1"}}"#)
        XCTAssertEqual(event, .messageDeleted(id: "m_q", chatId: "c_1"))
    }

    func testOrderedPutsQueuedAfterConfirmedBeforeLocal() {
        var local = msg("l_1", role: .user, at: "")
        local.clientMsgId = "l_1"
        let list = [queuedMessage("m_q", at: "2026-11-14T09:00:01.000000+09:00"), local,
                    msg("m_b", at: "2026-11-14T09:00:02.000000+09:00"),
                    msg("m_a", role: .user, at: "2026-11-14T09:00:00.000000+09:00")]
        XCTAssertEqual(ChatStore.ordered(list).map(\.id), ["m_a", "m_b", "m_q", "l_1"])
        // 넘겨진(대기 아님) 메시지는 created_at 자리로 돌아간다.
        var handed = queuedMessage("m_q", at: "2026-11-14T09:00:03.000000+09:00")
        handed.dispatchState = "pending"
        XCTAssertEqual(ChatStore.ordered([handed, msg("m_b", at: "2026-11-14T09:00:02.000000+09:00")]).map(\.id),
                       ["m_b", "m_q"])
    }

    func testIsAnsweringIgnoringLocal() async {
        // 끝난 턴 뒤에 방금 보낸 내 메시지: 답변 중이지만, 로컬 메시지를 빼고 보면 답변 중이 아니다.
        store.apply(.messageCreated(msg("m_a", status: .final, at: nowStamp)))
        var local = msg("l_1", role: .user, at: "")
        local.clientMsgId = "l_1"
        store.apply(.messageCreated(local))
        XCTAssertTrue(store.isAnswering("c_1"))
        XCTAssertFalse(store.isAnswering("c_1", ignoringLocal: true))
    }

    func testIsAnsweringIgnoresQueued() async {
        // 대기 메시지만 있으면 답변 중이 아니다.
        store.apply(.messageCreated(queuedMessage("m_q", at: nowStamp)))
        XCTAssertFalse(store.isAnswering("c_1"))
        // 스트리밍 답변이 있는 동안 뒤에 대기 메시지가 붙어도 답변 중이다.
        store.apply(.messageCreated(msg("m_a", content: "…", status: .streaming, at: "2026-11-14T09:00:00.000000+09:00")))
        var live = msg("m_a", content: "…", status: .streaming, at: nowStamp)
        live.createdAt = "2026-11-14T09:00:00.000000+09:00"
        store.apply(.messageUpdated(live))
        XCTAssertTrue(store.isAnswering("c_1"))
    }

    func testSendWhileAnsweringQueuesWithoutDuplicate() async {
        api.sendQueued = true
        var streaming = msg("m_a", content: "…", status: .streaming, at: "2026-11-14T08:59:00.000000+09:00")
        streaming.updatedAt = nowStamp
        store.apply(.messageUpdated(streaming))
        XCTAssertTrue(store.isAnswering("c_1"))
        let outcome = await store.send(text: "다음 질문", in: "c_1")
        guard case .sent = outcome else { return XCTFail("보내기 성공이어야 함: \(outcome)") }
        let users = store.messages["c_1"]?.filter { $0.role == .user } ?? []
        XCTAssertEqual(users.count, 1)
        XCTAssertTrue(users[0].isQueued)
        XCTAssertFalse(users[0].isLocal)
        XCTAssertTrue(store.isAnswering("c_1"))  // 스트리밍 답변은 계속
    }

    func testQueuedMessageUpdatedToPendingClearsQueued() async {
        var q = queuedMessage("m_q", at: "2026-11-14T09:00:00.000000+09:00")
        q.updatedAt = "2026-11-14T09:00:00.000000+09:00"
        store.apply(.messageCreated(q))
        XCTAssertTrue(store.messages["c_1"]![0].isQueued)
        var sent = q
        sent.dispatchState = "pending"
        sent.updatedAt = "2026-11-14T09:00:05.000000+09:00"
        store.apply(.messageUpdated(sent))
        XCTAssertEqual(store.messages["c_1"]?.count, 1)
        XCTAssertFalse(store.messages["c_1"]![0].isQueued)
    }

    func testCanStopIsFalseWhileOwnMessageInFlight() async {
        api.sendGate = { try await Task.sleep(for: .milliseconds(300)) }
        let task = Task { await store.send(text: "질문", in: "c_1") }
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(store.isAnswering("c_1"))
        XCTAssertFalse(store.canStop("c_1"))
        _ = await task.value
        // 서버가 받은 뒤(방금 전달된 내 메시지)에는 멈출 수 있다.
        var echoed = store.messages["c_1"]![0]
        echoed.dispatchState = "delivered"
        echoed.createdAt = nowStamp
        echoed.updatedAt = nowStamp
        store.apply(.messageUpdated(echoed))
        XCTAssertTrue(store.canStop("c_1"))
    }

    func testCanStopFalseWhenNotAnswering() {
        XCTAssertFalse(store.canStop("c_1"))
    }

    func testStopFalseSetsNothingToStopNotice() async {
        api.stopResult = .success(false)
        _ = await store.stop("c_1")
        XCTAssertEqual(store.lastMutationError, "중단할 답변 없음")
        api.stopResult = .success(true)
        _ = await store.stop("c_1")
        XCTAssertNil(store.lastMutationError)
    }

    func testStopFailureSetsFailureNotice() async {
        api.stopResult = .failure(.unreachable)
        _ = await store.stop("c_1")
        XCTAssertEqual(store.lastMutationError, "중단 실패 · 연결 확인 필요")
    }

    func testUndoRouteRetriesWithSameClientMsgId() async {
        _ = await store.undoRoute("m_9")
        _ = await store.undoRoute("m_9")
        XCTAssertEqual(api.undoCalls.map(\.clientMsgId), ["undo-m_9", "undo-m_9"])
    }

    func testUndoRouteReturnsNewChatAndUpsertsMessage() async {
        let chatId = await store.undoRoute("m_9")
        XCTAssertEqual(chatId, "c_undo")
        XCTAssertEqual(store.messages["c_undo"]?.map(\.id), ["m_undo"])
        XCTAssertEqual(api.undoCalls.count, 1)
        XCTAssertEqual(api.undoCalls.first?.messageId, "m_9")
    }

    func testResyncStopsWhenOffline() async {
        for id in ["c_1", "c_2", "c_3"] { api.serverMessages.append(msg("m_\(id)", chat: id, at: "2026-11-14T09:00:00.000000+09:00")) }
        for id in ["c_1", "c_2", "c_3"] { await store.open(id) }
        let before = api.messageCalls.count
        // 목록 요청부터 닿지 않으면 대화별 open은 하지 않는다.
        api.conversationsError = .unreachable
        await store.resync()
        XCTAssertEqual(api.messageCalls.count - before, 0)
        // 목록은 되는데 대화 요청이 닿지 않으면 첫 실패에서 멈춘다.
        api.conversationsError = nil
        api.failingChats = ["c_1", "c_2", "c_3"]
        await store.resync()
        XCTAssertLessThanOrEqual(api.messageCalls.count - before, 1)
    }

    // MARK: - 도구 카드

    func testToolUpdateReplacesRow() {
        var running = msg("m_t", role: .tool, content: "ls", at: "2026-11-14T09:00:00.000000+09:00")
        running.tool = ToolCall(callId: "call_1", name: "terminal", args: "{\"command\": \"ls\"}", status: "running")
        store.apply(.messageCreated(running))
        var done = msg("m_t", role: .tool, content: "ls", at: "2026-11-14T09:00:01.000000+09:00")
        done.tool = ToolCall(callId: "call_1", name: "terminal", status: "ok", durationMs: 400, result: "{\"output\": \"18\"}")
        store.apply(.messageUpdated(done))
        let rows = store.messages["c_1"]?.filter { $0.role == .tool } ?? []
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.first?.tool?.status, "ok")
        XCTAssertEqual(rows.first?.tool?.durationMs, 400)
    }
}

/// 대화별 메시지 창(§4.2–4.3): 창 = [floor, ceiling] created_at 구간의 빈틈 없는 현재 상태.
@MainActor
final class ChatStoreWindowTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!
    /// 작은 창: 60개 넘으면 40개쯤으로 자르고, 떠날 때 20개만 남긴다.
    private let policy = ChatWindowPolicy(max: 60, keep: 40, page: 20, protect: 10)

    override func setUp() async throws {
        api = FakeAPI()
        api.windowedServer = true
        api.conversationsList = [conv("c_1")]
        store = ChatStore(api: api, policy: policy)
    }

    /// 08:00:00 + i초 시각의 메시지 n개, 5개마다 질문(user).
    private func history(_ n: Int) -> [ChatMessage] {
        (0..<n).map { i in
            msg(String(format: "m_%03d", i), role: i % 5 == 0 ? .user : .assistant,
                at: String(format: "2026-11-14T08:%02d:%02d.000000+09:00", i / 60, i % 60))
        }
    }
    private var ids: [String] { store.messages["c_1"]?.map(\.id) ?? [] }
    private func serverIds(_ range: Range<Int>) -> [String] { api.serverMessages[range].map(\.id) }
    private func serverIds(_ range: ClosedRange<Int>) -> [String] { api.serverMessages[range].map(\.id) }
    private var window: ChatWindow? { store.window(for: "c_1") }

    private func newRow(_ id: String, at: String = "2026-11-14T09:00:00.000000+09:00") -> ChatMessage {
        msg(id, content: "새 답", at: at)
    }

    func testOpenReadsServerFlags() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        XCTAssertEqual(ids, serverIds(150..<200))
        XCTAssertEqual(window?.windowed, true)
        XCTAssertEqual(window?.floor, api.serverMessages[150].createdAt)
        XCTAssertNil(window?.ceiling)
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertFalse(store.hasNewer("c_1"))
    }

    func testLoadOlderUsesServerHasOlderFlag() async {
        api.serverMessages = history(70)
        await store.open("c_1") // m_020…m_069
        XCTAssertTrue(store.hasOlder("c_1"))
        await store.loadOlder("c_1")
        // 꽉 찬 페이지(limit 20개)라도 서버가 has_older false라 하면 끝이다(구 서버 규칙이면 더 있다고 봤다).
        XCTAssertEqual(ids, serverIds(0..<70))
        XCTAssertFalse(store.hasOlder("c_1"))
    }

    func testWindowedPagesAskForPolicyPageSize() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        XCTAssertNil(api.messageCalls.last?.limit, "최신 첫 페이지는 서버 기본 크기")
        XCTAssertEqual(ids.count, 50)
        await store.loadOlder("c_1")
        XCTAssertEqual(api.messageCalls.last { $0.before != nil }?.limit, 20)
        XCTAssertEqual(ids, serverIds(130..<200), "창은 policy.page(20)만큼 자란다")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertEqual(api.messageCalls.last { $0.around != nil }?.limit, 20)
        XCTAssertEqual(ids, serverIds(40...60))
        await store.loadNewer("c_1")
        XCTAssertEqual(api.messageCalls.last { $0.after != nil }?.limit, 20)
        XCTAssertEqual(ids, serverIds(40...80))
        XCTAssertTrue(api.messageCalls.filter { $0.since != nil }.allSatisfy { $0.limit == nil })
    }

    // MARK: - loadAround

    func testLoadAroundInsideWindowReturnsTrueWithoutRequest() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        let calls = api.messageCalls.count
        let found = await store.loadAround(messageId: "m_180", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertEqual(api.messageCalls.count, calls)
        XCTAssertEqual(ids, serverIds(150..<200))
    }

    func testLoadAroundReplacesWindow() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        let found = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertTrue(api.messageCalls.contains { $0.around == "m_050" })
        XCTAssertEqual(ids, serverIds(40...60))
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertTrue(store.hasNewer("c_1"))
        XCTAssertEqual(window?.floor, api.serverMessages[40].createdAt)
        XCTAssertEqual(window?.ceiling, api.serverMessages[60].createdAt)
    }

    func testLoadAroundOpensChatFirstWhenNeverOpened() async {
        api.serverMessages = history(200)
        let found = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertEqual(ids, serverIds(40...60))
    }

    func testLoadAroundMissingMessageReturnsFalseAndKeepsWindow() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        let found = await store.loadAround(messageId: "m_nope", in: "c_1")
        XCTAssertFalse(found)
        XCTAssertEqual(ids, serverIds(150..<200))
        XCTAssertFalse(store.hasNewer("c_1"))
    }

    // MARK: - 창 밖에서 온 행

    func testWhileHasNewerCreatedRowsAndTypingStayOutButUpdatesApply() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")

        let created = newRow("m_new")
        api.serverMessages.append(created)
        store.apply(.messageCreated(created))
        XCTAssertFalse(ids.contains("m_new"), "창 밖(ceiling 뒤) 새 행이 끼었다")

        var updated = api.serverMessages[55]
        updated.content = "수정됨"
        updated.updatedAt = "2026-11-14T09:10:00.000000+09:00"
        store.apply(.messageUpdated(updated))
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "m_055" }?.content, "수정됨")

        store.apply(.typing(chatId: "c_1"))
        XCTAssertTrue(store.typingChatIds.contains("c_1"), "입력 중 상태는 그대로 둔다(음성 통화가 쓴다)")
        XCTAssertFalse(store.showsTyping("c_1"), "최신에 붙지 않은 창에는 입력 중 표시가 없다")
    }

    func testRowOlderThanFloorIsIgnoredAndComesBackWithLoadOlder() async {
        api.serverMessages = history(200)
        await store.open("c_1") // m_150…m_199
        api.serverMessages[10].content = "수정됨"
        api.serverMessages[10].updatedAt = "2026-11-14T09:30:00.000000+09:00"
        await store.resync()
        XCTAssertFalse(ids.contains("m_010"), "floor 앞의 행을 맨 앞에 끼웠다")

        var guardCount = 0
        while store.hasOlder("c_1"), guardCount < 20 {
            await store.loadOlder("c_1")
            guardCount += 1
        }
        XCTAssertEqual(ids, serverIds(0..<200))
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "m_010" }?.content, "수정됨")
    }

    // MARK: - loadNewer

    func testLoadNewerAttachesThenSinceFillsRowsMissedWhileFetching() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1") // m_040…m_060
        // 마지막 after 페이지를 만든 뒤 새 답이 생기고 WS로 온다(창이 아직 hasNewer라 버려진다).
        api.messagesHook = { [weak self] _, _, after, _ in
            guard let self, after != nil, !self.api.serverMessages.contains(where: { $0.id == "m_new" }),
                  self.api.serverMessages.filter({ $0.createdAt > after! }).count <= 20 else { return }
            let created = self.newRow("m_new")
            self.api.serverMessages.append(created)
            self.store.apply(.messageCreated(created))
        }
        var guardCount = 0
        while store.hasNewer("c_1"), guardCount < 10 {
            await store.loadNewer("c_1")
            guardCount += 1
        }
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertNil(window?.ceiling)
        XCTAssertEqual(api.messageCalls.filter { $0.after != nil }.count, 7) // 139행 / 20
        XCTAssertNotNil(api.messageCalls.last?.since, "붙은 뒤 since로 놓친 행을 메워야 한다")
        XCTAssertEqual(ids, serverIds(40..<200) + ["m_new"])
    }

    func testLoadNewerIsNoOpWhenAttached() async {
        api.serverMessages = history(80)
        await store.open("c_1")
        let calls = api.messageCalls.count
        await store.loadNewer("c_1")
        XCTAssertEqual(api.messageCalls.count, calls)
    }

    // MARK: - trim

    func testTrimFollowingCutsTopBeforeQuestionAndLoadOlderRefetches() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1") // m_130…m_199
        store.trim("c_1", keepingAround: nil, following: true)
        XCTAssertEqual(ids, serverIds(160..<200))
        XCTAssertEqual(store.messages["c_1"]?.first?.role, .user)
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertEqual(window?.floor, api.serverMessages[160].createdAt)

        await store.loadOlder("c_1")
        XCTAssertEqual(api.messageCalls.last { $0.before != nil }?.before, api.serverMessages[160].createdAt)
        XCTAssertEqual(ids, serverIds(140..<200))
    }

    func testTrimBottomSetsHasNewerAndLoadNewerReattaches() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1") // m_130…m_199
        store.trim("c_1", keepingAround: "m_135", following: false)
        XCTAssertEqual(ids, serverIds(130..<170))
        XCTAssertTrue(store.hasNewer("c_1"))
        XCTAssertEqual(window?.ceiling, api.serverMessages[169].createdAt)

        var guardCount = 0
        while store.hasNewer("c_1"), guardCount < 10 {
            await store.loadNewer("c_1")
            guardCount += 1
        }
        XCTAssertEqual(ids, serverIds(130..<200))
    }

    func testTrimUnderMaxDoesNothing() async {
        api.serverMessages = history(200)
        await store.open("c_1") // 50 ≤ 60
        store.trim("c_1", keepingAround: nil, following: true)
        XCTAssertEqual(ids, serverIds(150..<200))
        XCTAssertNil(window?.ceiling)
    }

    /// 앞 페이지가 붙은 같은 차례에 목록이 보는 메시지를 기준으로 자른다: since를 기다리는 동안에도 창은 max 이하다.
    func testLoadOlderTrimsAroundListAnchorBeforeCatchUp() async {
        api.serverMessages = history(200)
        await store.open("c_1") // m_150…m_199
        var duringCatchUp: Int?
        api.messagesHook = { [weak self] since, _, _, _ in
            guard let self, since != nil, duringCatchUp == nil else { return }
            duringCatchUp = self.ids.count
        }
        // 맨 위 근처: 보던 행은 붙기 전 첫 행(m_150). 먼 쪽(아래)을 질문 앞에서 keep(40) 근처로 자른다.
        await store.loadOlder("c_1", trimmingAround: { (anchorId: "m_150", following: false) })
        XCTAssertEqual(duringCatchUp, 40, "since를 기다리는 동안에도 이미 잘려 있다")
        XCTAssertEqual(ids, serverIds(130..<170))
        XCTAssertTrue(store.hasNewer("c_1"))
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertEqual(window?.ceiling, api.serverMessages[169].createdAt)
    }

    /// 뒤 페이지도 같다: 맨 아래 근처에서 붙으면 먼 쪽(위)을 자른다.
    func testLoadNewerTrimsAroundListAnchorBeforeCatchUp() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1") // m_040…m_060
        await store.loadNewer("c_1") // …m_080 (41개)
        var duringCatchUp: Int?
        api.messagesHook = { [weak self] since, _, _, _ in
            guard let self, since != nil, duringCatchUp == nil else { return }
            duringCatchUp = self.ids.count
        }
        await store.loadNewer("c_1", trimmingAround: { (anchorId: "m_090", following: false) }) // 61개 → 위를 자른다
        XCTAssertEqual(duringCatchUp, 41, "since를 기다리는 동안에도 이미 잘려 있다")
        XCTAssertEqual(ids, serverIds(60...100))
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertEqual(window?.floor, api.serverMessages[60].createdAt)
    }

    /// 보던 자리가 창의 위쪽 절반이어도 방금 받은 뒤 페이지는 버리지 않는다(반대쪽인 위를 자른다): 버리면 창 끝이 그대로라
    /// 목록이 그쪽을 다시 묻지 않아 아래로 더 내려갈 수 없다.
    func testLoadNewerKeepsTheFetchedPageWhenAnchorIsInTheUpperHalf() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1") // m_040…m_060
        await store.loadNewer("c_1") // …m_080 (41개)
        await store.loadNewer("c_1", trimmingAround: { (anchorId: "m_048", following: false) }) // 61개, 보던 행은 9번째
        XCTAssertEqual(ids.last, "m_100", "받은 페이지가 남는다")
        // 보던 행 앞 보호(10) 안이라 위도 자르지 않는다: max(60)를 한 페이지까지 넘길 수 있다.
        XCTAssertEqual(ids, serverIds(40...100))
    }

    /// 앞 페이지도 같다: 보던 자리가 창의 아래쪽 절반이어도 방금 받은 앞 페이지는 남기고 아래를 자른다.
    func testLoadOlderKeepsTheFetchedPageWhenAnchorIsInTheLowerHalf() async {
        api.serverMessages = history(200)
        await store.open("c_1") // m_150…m_199
        await store.loadOlder("c_1", trimmingAround: { (anchorId: "m_172", following: false) }) // 70개, 보던 행은 42번째
        XCTAssertEqual(ids.first, "m_130", "받은 페이지가 남는다")
        XCTAssertLessThanOrEqual(ids.count, 80)
        XCTAssertTrue(ids.contains("m_182"), "보던 행 뒤 보호 10행은 남는다")
        XCTAssertTrue(store.hasNewer("c_1"), "보호 밖 아래는 잘랐다")
    }

    /// 목록이 없거나(자를 기준을 모른다) 사용자가 둔 자리인데 보던 행을 모르면 자르지 않는다(따라가는 것으로 보고 위를 자르지 않는다).
    func testPageLandingWithoutAListAnchorDoesNotTrim() async {
        api.serverMessages = history(200)
        await store.open("c_1") // m_150…m_199
        await store.loadOlder("c_1", trimmingAround: { nil })
        XCTAssertEqual(ids, serverIds(130..<200))
        await store.loadOlder("c_1", trimmingAround: { (anchorId: nil, following: false) })
        XCTAssertEqual(ids, serverIds(110..<200))
    }

    func testLoadOlderResultDroppedWhenWindowMovedMeanwhile() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1") // m_130…m_199
        // 이전 페이지를 받는 사이 위가 잘려 floor가 m_160으로 옮겨 갔다.
        api.messagesHook = { [weak self] _, before, _, _ in
            guard let self, before != nil else { return }
            self.store.trim("c_1", keepingAround: nil, following: true)
        }
        await store.loadOlder("c_1")
        XCTAssertEqual(ids, serverIds(160..<200), "옮겨 간 floor 앞에 빈틈 있는 페이지를 붙였다")
        XCTAssertEqual(window?.floor, api.serverMessages[160].createdAt)
    }

    // MARK: - jumpToLatest · send

    func testJumpToLatestKeepsLocalMessages() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        api.sendError = .unreachable
        _ = await store.send(text: "실패한 질문", in: "c_1")
        let localId = ids.last!
        XCTAssertTrue(store.messages["c_1"]!.last!.isLocal)

        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertEqual(ids, serverIds(40...60) + [localId], "창을 바꿔도 내 로컬 메시지는 남는다")

        await store.jumpToLatest("c_1")
        XCTAssertEqual(ids, serverIds(150..<200) + [localId])
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertNil(window?.ceiling)
    }

    func testSendWhileHasNewerJumpsToLatestFirst() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertTrue(store.hasNewer("c_1"))

        let outcome = await store.send(text: "새 질문", in: "c_1")
        guard case .sent(_, let messageId, _, _) = outcome else { return XCTFail("보내기 실패: \(outcome)") }
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertEqual(ids, serverIds(150..<200) + [messageId], "보낸 메시지는 최신 끝에 붙어야 한다")
        let latestCall = api.messageCalls.lastIndex { $0.since == nil && $0.before == nil && $0.after == nil && $0.around == nil }
        let aroundCall = api.messageCalls.lastIndex { $0.around != nil }
        XCTAssertNotNil(latestCall)
        XCTAssertGreaterThan(latestCall ?? -1, aroundCall ?? Int.max)
    }

    // MARK: - shrinkOnLeave

    func testShrinkOnLeaveKeepsLatestPage() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1") // m_130…m_199
        store.shrinkOnLeave("c_1")
        XCTAssertEqual(ids, serverIds(180..<200))
        XCTAssertTrue(store.hasOlder("c_1"))
        XCTAssertEqual(window?.floor, api.serverMessages[180].createdAt)
    }

    func testShrinkOnLeaveClearsWindowWhenHasNewerAndReopensAtLatest() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        store.shrinkOnLeave("c_1")
        XCTAssertTrue(ids.isEmpty)
        XCTAssertFalse(store.hasNewer("c_1"))

        await store.open("c_1")
        XCTAssertEqual(ids, serverIds(150..<200))
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertTrue(store.hasOlder("c_1"))
    }

    /// 떠나며 줄인 뒤 목록을 맨 아래에 세워 둘지(ChatView가 떠나는 자리에서 바로 opened()를 부른다): 창을 지웠거나
    /// 보던 메시지가 잘려 나갔다. 보던 메시지가 남았으면 그 자리로 돌아온다.
    func testShrinkOnLeaveTellsWhetherTheListReturnsAtTheBottom() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1")  // m_130…m_199
        XCTAssertTrue(store.shrinkOnLeave("c_1", seen: "m_135"), "보던 메시지가 잘렸다")
        XCTAssertFalse(ids.contains("m_135"))
        XCTAssertFalse(store.shrinkOnLeave("c_1", seen: "m_195"), "보던 메시지가 남았다")
        XCTAssertFalse(store.shrinkOnLeave("c_1", seen: nil))

        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertTrue(store.shrinkOnLeave("c_1", seen: "m_050"), "최신에 붙지 않은 창은 지운다")
        XCTAssertNil(window)
    }

    // MARK: - 창 밖의 답변 중(최종 검토 M1)

    /// 아래를 잘라 스트리밍 답이 창 밖으로 나가도(hasNewer) 답변 중이다: 창의 마지막 행(끝난 옛 답)으로 판단하지 않는다.
    /// 창 밖의 그 답이 끝나면(WS) 답변 중이 아니다.
    func testAnsweringSurvivesABottomTrimOfTheStreamingAnswer() async {
        let stamp = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        api.serverMessages = history(199) + [msg("m_live", status: .streaming, at: stamp)]
        await store.open("c_1")
        XCTAssertTrue(store.isAnswering("c_1"))
        await store.loadOlder("c_1")  // m_130…m_198 + m_live
        store.trim("c_1", keepingAround: "m_135", following: false)
        XCTAssertTrue(store.hasNewer("c_1"))
        XCTAssertFalse(ids.contains("m_live"))
        XCTAssertTrue(store.isAnswering("c_1"), "창 밖으로 잘린 스트리밍 답")
        XCTAssertTrue(store.canStop("c_1"), "입력창은 멈추기")
        var growing = msg("m_live", content: "hi 더", status: .streaming, at: stamp)
        growing.updatedAt = Date.now.addingTimeInterval(1).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        store.apply(.messageUpdated(growing))
        XCTAssertTrue(store.isAnswering("c_1"))
        var done = msg("m_live", status: .final, at: stamp)
        done.updatedAt = "2999-01-01T00:00:00.000000+09:00"
        store.apply(.messageUpdated(done))
        XCTAssertFalse(ids.contains("m_live"), "창 밖의 행은 여전히 창에 넣지 않는다")
        XCTAssertFalse(store.isAnswering("c_1"), "창 밖의 답이 끝났다")
    }

    /// 창 밖에서 새 답이 시작돼도(WS로 처음 오는 스트리밍 행) 답변 중이다.
    func testAnsweringSeesANewStreamingRowBeyondTheWindow() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        await store.loadOlder("c_1")
        store.trim("c_1", keepingAround: "m_135", following: false)
        XCTAssertFalse(store.isAnswering("c_1"))
        let stamp = Date.now.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        store.apply(.messageCreated(msg("m_new", status: .streaming, at: stamp)))
        XCTAssertFalse(ids.contains("m_new"))
        XCTAssertTrue(store.isAnswering("c_1"))
        // 창을 최신으로 바꾸면 창의 행으로 다시 판단한다.
        api.serverMessages.append(msg("m_new", status: .final, at: stamp))
        _ = await store.jumpToLatest("c_1")
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertFalse(store.isAnswering("c_1"))
    }

    // MARK: - 구 서버

    func testOldServerTurnsWindowingOff() async {
        api.windowedServer = false
        api.serverMessages = history(200)
        await store.open("c_1")
        XCTAssertEqual(window?.windowed, false)
        await store.loadOlder("c_1") // m_100…m_199
        XCTAssertEqual(ids.count, 100)

        store.trim("c_1", keepingAround: nil, following: true)
        XCTAssertEqual(ids, serverIds(100..<200), "구 서버에서는 자르지 않는다")
        store.shrinkOnLeave("c_1")
        XCTAssertEqual(ids, serverIds(100..<200))

        // 검색 이동은 loadUntil(before 페이지)로 후퇴한다: around·after를 쓰지 않는다.
        let found = await store.loadAround(messageId: "m_010", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertFalse(api.messageCalls.contains { $0.around != nil || $0.after != nil })
        XCTAssertTrue(api.messageCalls.allSatisfy { $0.limit == nil }, "구 서버에는 limit을 보내지 않는다(지금처럼)")
        XCTAssertFalse(api.messageCalls.contains { $0.since != nil }, "구 서버 페이지 뒤에 since를 더 돌지 않는다")
        XCTAssertEqual(ids, serverIds(0..<200))
        XCTAssertFalse(store.hasNewer("c_1"))
    }

    // MARK: - 페이지를 받는 사이의 resync(fix round 1)

    func testResyncDuringLastAfterPageStillBringsNewRow() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        var fired = false
        // 마지막 after 페이지를 만든 뒤(T) 새 행이 생기고, 그 사이 WS 재연결 resync가 돈다: 창이 아직 hasNewer라
        // since가 새 행을 버리고 커서를 그 너머로 민다.
        api.messagesHook = { [weak self] _, _, after, _ in
            guard let self, !fired, let after, self.api.serverMessages.filter({ $0.createdAt > after }).count <= 20 else { return }
            fired = true
            self.api.serverMessages.append(self.newRow("m_new"))
            await self.store.resync()
            XCTAssertFalse(self.ids.contains("m_new"))
        }
        var guardCount = 0
        while store.hasNewer("c_1"), guardCount < 10 {
            await store.loadNewer("c_1")
            guardCount += 1
        }
        XCTAssertTrue(fired)
        XCTAssertEqual(ids, serverIds(40..<200) + ["m_new"], "동시 since가 버린 새 행이 영영 빠졌다")
    }

    func testResyncDuringLoadOlderDoesNotLeaveStaleRow() async {
        api.serverMessages = history(200)
        await store.open("c_1") // m_150…m_199
        var fired = false
        // 이전 페이지(m_130…m_149)를 만든 뒤 m_140이 고쳐지고 resync가 돈다: since의 새 m_140은 floor 앞이라 버려지고
        // 커서가 그 너머로 간다. 페이지는 옛 m_140을 들고 온다.
        api.messagesHook = { [weak self] _, before, _, _ in
            guard let self, !fired, before != nil else { return }
            fired = true
            self.api.serverMessages[140].content = "새 판"
            self.api.serverMessages[140].updatedAt = "2026-11-14T09:30:00.000000+09:00"
            await self.store.resync()
        }
        await store.loadOlder("c_1")
        XCTAssertTrue(fired)
        XCTAssertEqual(ids, serverIds(130..<200))
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "m_140" }?.content, "새 판", "옛 판이 남았다")
    }

    /// jumpToLatest는 창을 최신 페이지로 바꾼 바로 그 차례에 알린다(받는 사이 놓친 행을 since로 메우기 전에):
    /// 목록이 새 창의 첫 적용부터 맨 아래에 있게.
    func testJumpToLatestReportsTheReplacementBeforeCatchUp() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        var replacedWith: [String]?
        var catchUpSawReplaced: Bool?
        api.messagesHook = { since, _, _, _ in
            if since != nil, catchUpSawReplaced == nil { catchUpSawReplaced = replacedWith != nil }
        }
        let ok = await store.jumpToLatest("c_1", onReplaced: { [weak self] in replacedWith = self?.ids })
        XCTAssertTrue(ok)
        XCTAssertEqual(replacedWith, serverIds(150..<200), "알릴 때 창은 이미 최신 페이지다")
        XCTAssertEqual(catchUpSawReplaced, true, "since보다 먼저 알린다")
    }

    func testJumpToLatestFailureDoesNotReportAReplacement() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        api.failingChats = ["c_1"]
        var replaced = false
        let ok = await store.jumpToLatest("c_1", onReplaced: { replaced = true })
        XCTAssertFalse(ok)
        XCTAssertFalse(replaced)
    }

    /// 창이 없는 대화로 검색 이동하는 사이 resync가 그 대화를 처음 열기로 받는다: 그 최신 페이지가 around 창이 선 뒤에
    /// 닿아도 창을 덮지 않는다(버리고 since로 메우기만 한다).
    func testLateFirstOpenDoesNotOverwriteTheAroundWindow() async {
        api.serverMessages = history(200)
        var latestCalls = 0
        var aroundDone = false
        var resync: Task<Void, Never>?
        api.messagesHook = { [weak self] since, before, after, around in
            guard let self, since == nil, before == nil, after == nil, around == nil else { return }
            latestCalls += 1
            if latestCalls == 1 {
                // loadAround 안의 첫 열기가 받는 중: resync가 같은 대화를 처음 열기로 받기 시작할 때까지 기다린다.
                resync = Task { await self.store.resync() }
                for _ in 0..<10_000 where latestCalls < 2 { await Task.yield() }
            } else if latestCalls == 2 {
                // resync의 최신 페이지는 around 창이 선 뒤에 닿는다.
                for _ in 0..<100_000 where !aroundDone { await Task.yield() }
            }
        }
        let found = await store.loadAround(messageId: "m_050", in: "c_1")
        XCTAssertTrue(found)
        XCTAssertEqual(latestCalls, 2, "resync가 창이 서기 전에 처음 열기를 시작했다")
        let around = ids
        aroundDone = true
        await resync?.value
        XCTAssertEqual(ids, around, "늦게 온 최신 페이지가 창을 덮지 않는다")
        XCTAssertTrue(ids.contains("m_050"))
        XCTAssertTrue(store.hasNewer("c_1"))
    }

    func testLoadNewerPageDroppedWhenCeilingMovedMeanwhile() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1") // m_040…m_060
        var fired = false
        // 다음 페이지(m_061…m_080)를 받는 사이 사용자가 맨 아래로 이동했다(창이 최신으로 바뀜).
        api.messagesHook = { [weak self] _, _, after, _ in
            guard let self, !fired, after != nil else { return }
            fired = true
            await self.store.jumpToLatest("c_1")
        }
        await store.loadNewer("c_1")
        XCTAssertTrue(fired)
        XCTAssertEqual(ids, serverIds(150..<200), "옮겨 간 창에 빈틈 있는 페이지를 붙였다")
        XCTAssertFalse(store.hasNewer("c_1"))
    }

    /// 아래를 자른 창(hasNewer)에 남은 내 대기 메시지가 넘겨지면 서버가 created_at을 ceiling 뒤로 옮긴다. 그 판을 받아
    /// 들이면 사이의 행 없이 확인된 행이 창 끝에 붙는다: 창에서 빼고, loadNewer가 제자리로 다시 가져온다.
    func testQueuedRowDeliveredPastTheCeilingLeavesTheWindowUntilLoadNewer() async {
        var queued = msg("m_q", role: .user, content: "대기", at: "2026-11-14T08:03:18.500000+09:00")
        queued.dispatchState = "queued"
        api.serverMessages = history(199) + [queued]
        await store.open("c_1")
        await store.loadOlder("c_1")
        store.trim("c_1", keepingAround: "m_135", following: false)
        XCTAssertTrue(store.hasNewer("c_1"))
        XCTAssertEqual(ids.last, "m_q", "아래를 잘라도 내 대기 메시지는 남는다")
        let ceiling = window!.ceiling!

        var delivered = queued
        delivered.dispatchState = "delivered"
        delivered.createdAt = "2026-11-14T09:00:00.000000+09:00"
        delivered.updatedAt = "2026-11-14T09:00:00.000000+09:00"
        api.serverMessages[199] = delivered
        store.apply(.messageUpdated(delivered))
        XCTAssertFalse(ids.contains("m_q"), "ceiling 뒤로 간 확인된 행은 창 밖이다")
        XCTAssertTrue(store.messages["c_1"]!.allSatisfy { $0.createdAt <= ceiling })

        var guardCount = 0
        while store.hasNewer("c_1"), guardCount < 10 {
            await store.loadNewer("c_1")
            guardCount += 1
        }
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertEqual(ids.suffix(3), ["m_197", "m_198", "m_q"], "loadNewer가 빈틈 없이 제자리에 가져온다")
    }

    func testFirstOpenDropsRowsOlderThanFirstPageButKeepsMine() async {
        api.serverMessages = history(200)
        // 열기 전에 WS로 오래된 행의 갱신이 오고, 내 메시지 하나는 보내기에 실패해 남아 있다.
        var old = api.serverMessages[10]
        old.content = "수정됨"
        old.updatedAt = "2026-11-14T09:30:00.000000+09:00"
        api.serverMessages[10] = old
        store.apply(.messageUpdated(old))
        api.sendError = .unreachable
        _ = await store.send(text: "실패한 질문", in: "c_1")
        let localId = ids.last!
        api.sendError = nil

        await store.open("c_1")
        XCTAssertEqual(ids, serverIds(150..<200) + [localId], "첫 페이지 앞의 행이 빈틈을 두고 남았다")
        var guardCount = 0
        while store.hasOlder("c_1"), guardCount < 20 {
            await store.loadOlder("c_1")
            guardCount += 1
        }
        XCTAssertEqual(ids, serverIds(0..<200) + [localId])
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "m_010" }?.content, "수정됨")
    }

    func testSendWhileHasNewerFailsWhenLatestCannotLoadThenRetryDelivers() async {
        api.serverMessages = history(200)
        await store.open("c_1")
        _ = await store.loadAround(messageId: "m_050", in: "c_1")
        api.failingChats = ["c_1"]
        let outcome = await store.send(text: "새 질문", in: "c_1")
        XCTAssertEqual(outcome, .failed)
        XCTAssertTrue(api.sendCalls.isEmpty, "최신에 붙지 않은 창에 보내면 내 메시지가 창 끝(옛 구간)에 붙는다")
        let local = store.messages["c_1"]!.last!
        XCTAssertTrue(local.isLocal)
        XCTAssertEqual(local.status, .failed)
        XCTAssertTrue(store.hasNewer("c_1"))

        api.failingChats = []
        let retried = await store.retry(local.id)
        guard case .sent(_, let messageId, _, _) = retried else { return XCTFail("다시 보내기 실패: \(retried)") }
        XCTAssertFalse(store.hasNewer("c_1"))
        XCTAssertEqual(ids, serverIds(150..<200) + [messageId])
    }
}

/// 타이머가 기다린 시간들(테스트의 sleep 대역이 적는다).
actor DurationLog {
    private(set) var all: [Duration] = []
    func add(_ d: Duration) { all.append(d) }
}

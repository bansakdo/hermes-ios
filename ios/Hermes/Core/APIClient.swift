// 구현 목적: 플러그인 서버 REST 호출과 WebSocket 주소 만들기. Bearer 토큰은 설정에서 읽는다.
// 디자인 패턴: ChatStore가 기대는 부분은 HermesAPI 프로토콜로 떼어 테스트에서 가짜로 바꾼다.
import Foundation

enum APIError: Error, Equatable {
    case unauthorized, notFound, badRequest(String), unreachable, server(Int)
    /// 409: 이미 처리됐거나 만료된 프롬프트. 서버가 알려 준 현재 프롬프트가 있으면 함께 온다.
    case conflict(Prompt?)
    /// 작업 API의 409: 본문의 error("paused" | "not runnable")와 서버가 알려 준 현재 작업.
    case jobConflict(String, CronJob?)
    /// 프로필 API의 409 중 앱이 따로 다루는 것(본문의 error): `describe running`, `user description`,
    /// `app plugin disabled`·`app plugin not installed`·`app plugin path in use`, `assets not writable`,
    /// `conversations running`(끄기·삭제가 진행 중인 대화 때문에 거부됨).
    /// 그 밖의 409(`stale etag` 등)는 지금처럼 .conflict다.
    case profileConflict(String)
    /// 기억 API(`profiles/{name}/memory…`)의 거절: 본문 error 코드. 409 `changed`, 422(`over_limit|blocked|changed|drift|invalid|disabled|failed`),
    /// 501 `memory_unsupported`. 다른 상태는 기존 케이스로 간다.
    case memory(String)
    /// 기억 카드 답변이 코어에 거절됨(422). 카드는 열린 채 payload.error와 함께 돌아온다.
    case promptFailed(Prompt?)
    /// 넘기기(`conversations/{id}/handoff`)의 409: 본문 error(`answering` = 원래 대화의 답이 진행·대기 중,
    /// `profile not available` = 고를 수 없는 프로필).
    case handoffConflict(String)
    /// 시크릿 새 대화 요청의 409 `secret_profile_missing`: 서버에 시크릿 프로필이 없다(앱은 `시크릿 프로필 없음` 안내 후 일반으로 되돌린다).
    case secretProfileMissing
    /// 도구 연결 API(`profiles/{name}/mcp…`·`profiles/{name}/plugins…`)의 409: 본문 error 코드
    /// (`exists`·`plugin_owned`·`test_required`·`managed`·`protected`·`busy`).
    case toolConflict(String)
    /// 단체방 API(`rooms/…`)의 409: 본문 error 코드(`not_paused`·`used_up`·`superseded`·`no_longer_pending` 등).
    case roomConflict(String)
}

/// ChatStore가 쓰는 서버 기능. 실제 구현은 APIClient.
protocol HermesAPI: Sendable {
    func health() async throws -> Bool
    func conversations() async throws -> [Conversation]
    /// archived가 true면 보관 대화만, false면 보관 안 한 대화(와 archivedCount).
    func conversationsPage(archived: Bool) async throws -> ConversationsEnvelope
    /// nil인 필드는 보내지 않는다(서버가 건드리지 않는다).
    func updateConversation(chatId: String, title: String?, archived: Bool?, pinned: Bool?) async throws -> Conversation
    func deleteConversation(chatId: String) async throws
    /// 시크릿 대화를 모두 지운다(DELETE /conversations/secret). 지운 수를 돌려준다. 앱이 꺼졌다 켜질 때 남은 것을 정리한다.
    func deleteSecretConversations() async throws -> Int
    /// 다른 프로필로 이어 가기: 새 대화(201)를 돌려준다. 원래 대화는 서버가 보관한다. 같은 clientHandoffId를 다시 보내면
    /// 처음 만든 새 대화가 온다. 그룹·같은 프로필은 .badRequest, 없는 대화는 .notFound, 409는 .handoffConflict(사유).
    func handoff(chatId: String, profile: String, clientHandoffId: String) async throws -> Conversation
    /// 그룹 고치기·읽기(새로 만들기는 단체방이 대신한다). 요청 중 구성 변경은 .conflict, 프로필 문제는 .badRequest(사유).
    func updateGroup(chatId: String, title: String?, facilitator: String?, members: [String]?, planConfirm: Bool?) async throws -> Conversation
    func group(chatId: String) async throws -> Conversation
    func search(query: String) async throws -> SearchResults
    /// since: updated_at 이후(창 필드 없음), before/after: created_at 기준 이전·이후 한 페이지, around: 그 메시지 둘레.
    /// limit: 한 페이지 크기(nil = 서버 기본 50). 구 서버는 hasOlder/hasNewer를 보내지 않는다(nil).
    func messages(chatId: String, since: String?, before: String?, after: String?, around: String?,
                  limit: Int?) async throws -> MessagesPage
    /// profile: 새 대화를 이 프로필로 고정한다("default" = 기본). nil이면 서버가 자동 연결을 판단한다.
    /// via: 음성 통화에서 말로 보낸 메시지면 "voice"(서버가 저장하고 말투 안내를 붙인다). 아니면 nil.
    /// secret: 새 대화를 시크릿 대화로 시작한다(chatId nil일 때만 보낸다). 시크릿 프로필이 없으면 .secretProfileMissing.
    /// settings: 새 대화를 이 모델·추론 강도로 시작한다(값이 있는 키만 보낸다. 서버는 새 대화를 만들 때만 쓴다).
    func send(chatId: String?, text: String, clientMsgId: String, route: Bool,
              attachmentIds: [String], profile: String?, via: String?, secret: Bool,
              settings: ChatSettings?) async throws -> PostMessageResponse
    /// 음성 통화 시작·끝 표시(POST /conversations/{id}/call). 같은 call_id·event는 서버가 한 번만 남긴다.
    /// 끝은 durationS(초)를 함께 보낸다. 서버가 남긴 시스템 메시지를 돌려준다.
    func callMarker(chatId: String, event: String, callId: String, durationS: Int?) async throws -> ChatMessage
    /// 첨부 하나를 올린다(multipart). progress는 0...1로 불린다.
    func upload(_ draft: DraftAttachment, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment
    /// 첨부 원본 바이트(인증 필요).
    func attachmentData(id: String) async throws -> Data
    func undoRoute(messageId: String, clientMsgId: String) async throws -> PostMessageResponse
    /// 진행 중인 답변을 멈춘다. 멈출 턴이 있었으면 true.
    func stop(chatId: String) async throws -> Bool
    /// 대기 중인 메시지를 취소한다. 이미 전달됐으면 .conflict.
    func cancelQueued(messageId: String) async throws
    func webSocketRequest() async throws -> URLRequest
    func inbox(unreadOnly: Bool) async throws -> InboxEnvelope
    func markInboxRead(id: String) async throws -> InboxItem
    func markInboxUnread(id: String) async throws -> InboxItem
    /// 답을 기다리는 승인·질문 항목이면 .conflict(nil), 없는 항목이면 .notFound.
    func deleteInboxItem(id: String) async throws
    /// 여러 항목을 한 번에(최대 500개). 답을 기다리는 항목은 지우지 않고 skipped로 돌려준다.
    func inboxBatch(ids: [String], action: InboxBatchAction) async throws -> InboxBatchResult
    func followup(itemId: String) async throws -> Conversation
    func answerPrompt(id: String, choice: String?, text: String?) async throws -> Prompt
    func jobs() async throws -> JobsEnvelope
    func pauseJob(id: String) async throws -> CronJob
    func resumeJob(id: String) async throws -> CronJob
    func runJob(id: String) async throws -> CronJob
    func jobDetail(id: String) async throws -> JobDetail
    func createJob(_ body: [String: Any]) async throws -> CronJob
    /// 서버가 일부만 저장하고 409(.jobConflict)를 낼 수 있다.
    func updateJob(id: String, _ body: [String: Any]) async throws -> CronJob
    /// 실행 중이면 .jobConflict("running").
    func deleteJob(id: String) async throws
    func jobTargets() async throws -> [JobTarget]
    /// 끝난 실행, 최신순.
    func jobRuns(id: String, limit: Int) async throws -> [JobRun]
    func jobRunDetail(id: String, runId: String) async throws -> JobRunDetail
    /// 잘못된 형식이면 .badRequest.
    func schedulePreview(_ schedule: [String: Any]) async throws -> SchedulePreview
    func models() async throws -> ModelCatalog
    func settings(chatId: String) async throws -> ChatSettings
    /// 모델·추론 강도를 모두 보낸다(nil은 기본으로). 서버가 적용한 값을 돌려준다.
    func updateSettings(chatId: String, _ settings: ChatSettings) async throws -> ChatSettings
    func profiles() async throws -> [ProfileSummary]
    /// 없는 이름이면 .notFound.
    func profileDetail(name: String) async throws -> ProfileDetail
    func profileSoul(name: String) async throws -> ProfileSoul
    /// etag가 달라졌으면 .conflict, 64KB를 넘으면 .server(413).
    func saveProfileSoul(name: String, text: String, etag: String) async throws -> ProfileSoul
    /// 두 대상(user·memory)의 항목·한도·설정. 기능이 없으면 .memory("memory_unsupported").
    func profileMemory(name: String) async throws -> ProfileMemory
    /// 추가·바꾸기·지우기. allProfiles면 scope "all"(user 대상만). 한 프로필이면 거절은 .memory(코드), 항목이 바뀌었으면 .memory("changed").
    func addMemory(name: String, target: MemoryTarget, content: String, allProfiles: Bool) async throws -> MemoryWriteResult
    func replaceMemory(name: String, target: MemoryTarget, old: String, content: String, allProfiles: Bool) async throws -> MemoryWriteResult
    func removeMemory(name: String, target: MemoryTarget, old: String, allProfiles: Bool) async throws -> MemoryWriteResult
    /// nil인 설정은 보내지 않는다. etag가 달라졌으면 .conflict.
    func saveMemorySettings(name: String, etag: String, memoryEnabled: Bool?, userEnabled: Bool?, writeApproval: Bool?) async throws -> ProfileMemory
    /// 바뀐 필드만 보낸다. etag가 달라졌으면 .conflict. 저장 뒤의 상세를 돌려준다.
    func saveProfileMeta(name: String, displayName: String?, description: String?, etag: String) async throws -> ProfileDetail
    /// 허용 목록(모델·공급자·추론 단계)만 보낸다. 서버가 거절하면 .badRequest, etag가 달라졌으면 .conflict.
    func saveProfileConfig(name: String, model: ModelRef?, reasoning: String?, etag: String) async throws -> ProfileDetail
    /// 그 프로필 범위의 모델 목록(기본 모델은 프로필의 현재 모델).
    func profileModels(name: String) async throws -> ModelCatalog
    /// 서버 상태(CPU·메모리·저장장치·프로세스). 옛 서버는 404, psutil이 없으면 501.
    func system() async throws -> SystemStatus
    /// 새 프로필. cloneFrom이 없으면 빈 프로필. 이름이 이미 있으면 .conflict, 형식이 틀리면 .badRequest.
    func createProfile(name: String, displayName: String?, description: String?, cloneFrom: String?) async throws -> ProfileDetail
    /// 끄기: default·standalone·자체 게이트웨이 실행 중이면 .badRequest(사유).
    func parkProfile(name: String) async throws -> ProfileParkResult
    func unparkProfile(name: String) async throws -> ProfileParkResult
    func profileDeleteCheck(name: String) async throws -> ProfileDeleteCheck
    /// 이름 불일치·default는 .badRequest, 채널 경로가 가리키면 .conflict.
    func deleteProfile(name: String, confirmName: String) async throws -> ProfileDeleteResult
    /// 프로필 사진(인증 필요). etag를 주면 If-None-Match로 보내 바뀌지 않았으면 .notModified. 사진이 없으면 .notFound.
    func profileAvatar(name: String, etag: String?) async throws -> ProfileAvatarResponse
    /// 앱 대화 허용·자동 연결 후보(M13 D4). 끌 때는 autoRoute를 보내지 않는다(서버가 함께 끈다).
    /// default·별도 게이트웨이·꺼진 프로필은 .badRequest, 플러그인 문제는 .profileConflict.
    func setProfileAppChat(name: String, enabled: Bool, autoRoute: Bool?) async throws -> ProfileAppChatResult
    /// 설명 자동 생성(D7, 서버가 최대 60초). 직접 쓴 설명이 있으면 overwrite 없이는 .profileConflict("user description"),
    /// 이미 생성 중이면 .profileConflict("describe running"), 시간 초과 .server(504), 실패 .server(502).
    func describeProfile(name: String, overwrite: Bool) async throws -> ProfileDetail
    /// 이모지·배경색(`#RRGGBB`)을 함께 보낸다. nil은 지운다. etag가 달라졌으면 .conflict, 설명 생성 중이면 .profileConflict.
    func saveProfileIcon(name: String, emoji: String?, color: String?, etag: String) async throws -> ProfileDetail
    /// 프로필 사진 올리기(multipart `file`, 2MB 이하 PNG·JPEG·WEBP). 크기·형식이 틀리면 .badRequest.
    func uploadProfileAvatar(name: String, data: Data, mime: String) async throws -> ProfileDetail
    func deleteProfileAvatar(name: String) async throws -> ProfileDetail
    /// 문장 하나를 Hermes TTS 설정의 목소리로(POST /tts). 1000자 넘으면 .badRequest, TTS 없음 .server(501),
    /// 합성 실패 .server(502), 서버가 바쁨 .server(503). 형식은 Content-Type(Edge는 audio/mpeg).
    func tts(text: String) async throws -> ServerAudio
    /// 지금 Hermes TTS provider와 쓸 수 있는지(GET /tts/info). 설정 안내 줄용.
    func ttsInfo() async throws -> TTSInfo
    /// 앱 목소리 설정(GET /tts/settings). 알 수 없는 엔진·목소리를 보내면 .badRequest.
    func ttsSettings() async throws -> TTSSettings
    func setTTSSettings(_ settings: TTSSettings) async throws -> TTSSettings
    /// 푸시 기기 등록(POST /devices). 같은 토큰이면 서버가 환경·설정을 덮어쓴다. environment: "sandbox" | "production".
    func registerDevice(token: String, environment: String, settings: PushSettings) async throws
    /// 기기 알림 설정 바꾸기(PUT /devices/{token}/settings). 서버가 모르는 기기면 .notFound.
    func updateDeviceSettings(token: String, settings: PushSettings) async throws
    /// 기기 등록 지우기(DELETE /devices/{token}). 서버를 바꿀 때 예전 서버에 보낸다.
    func deleteDevice(token: String) async throws
}

/// PUT /profiles/{name}/app-chat: 상세 + 게이트웨이 재시작이 있어야 적용되는지.
struct ProfileAppChatResult: Decodable, Equatable, Sendable {
    var detail: ProfileDetail
    var restartRequired: Bool

    init(detail: ProfileDetail, restartRequired: Bool) {
        self.detail = detail
        self.restartRequired = restartRequired
    }

    private enum CodingKeys: String, CodingKey { case restartRequired }

    init(from decoder: Decoder) throws {
        detail = try ProfileDetail(from: decoder)
        restartRequired = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Bool.self, forKey: .restartRequired) ?? false
    }
}

/// GET /profiles/{name}/avatar 결과.
enum ProfileAvatarResponse: Equatable, Sendable {
    case image(Data, etag: String?)
    case notModified
}

/// APIClient가 읽는 서버 주소와 토큰. 앱은 AppSettings를, 저장 전 연결 확인은 고정 값(FixedServerCredentials)을 쓴다.
protocol ServerCredentials: AnyObject {
    var serverURL: URL { get }
    var token: String { get }
}

extension AppSettings: ServerCredentials {}

/// 저장하지 않은 후보 주소·토큰. 설정을 건드리지 않고 연결만 확인할 때 쓴다.
final class FixedServerCredentials: ServerCredentials {
    let serverURL: URL
    let token: String

    init(serverURL: URL, token: String) {
        self.serverURL = serverURL
        self.token = token
    }
}

actor APIClient: HermesAPI {
    /// 연결이 안 될 때(Tailscale 꺼짐) 오래 기다리지 않고 실패하게 한다.
    static let requestTimeout: TimeInterval = 15
    /// 프로필 만들기·끄기·켜기: 서버가 게이트웨이의 서빙 변경이 끝날 때까지(코어 1.0은 최대 약 38초씩) 기다린다.
    static let profileLifecycleTimeout: TimeInterval = 90
    /// MCP 연결 시험과 명령형 서버 추가(추가 직후 시험): 서버가 프로세스를 띄워 보는 시간.
    static let toolTestTimeout: TimeInterval = 60
    /// 플러그인 설치: 서버가 내려받고 의존성을 맞추는 시간.
    static let pluginInstallTimeout: TimeInterval = 180
    /// 플러그인 켜기·끄기·삭제: 서버가 같은 프로세스에서 플러그인을 띄우고 게이트웨이 다시 읽기를 기다린다(수십 초).
    static let pluginToggleTimeout: TimeInterval = 90
    /// MCP 추가(주소형)·켜기·도구 고르기·삭제: 서버는 재연결을 몇 초만 기다리지만, 플러그인 켜기가 쓰기 잠금을 잡고 있으면 그만큼 밀린다.
    static let toolWriteTimeout: TimeInterval = 60

    private let settings: any ServerCredentials
    private let session: URLSession
    private static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return d
    }()
    private var decoder: JSONDecoder { Self.decoder }

    /// 앱 API 전용 세션: URL 캐시(메모리·디스크)를 쓰지 않는다. 대화·첨부·검색 응답이 Caches의 캐시 파일에 남지 않게 한다
    /// (시크릿 대화를 지운 뒤에도 남을 곳이 없다). 앱이 쓰는 캐시는 따로 있다(ImageLoader 메모리, 프로필 사진 ETag).
    static let noStoreSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config)
    }()

    init(settings: any ServerCredentials, session: URLSession = APIClient.noStoreSession) {
        self.settings = settings
        self.session = session
    }

    func health() async throws -> Bool {
        _ = try await request("GET", "health")
        return true
    }

    func conversations() async throws -> [Conversation] {
        let data = try await request("GET", "conversations")
        return try decode(ConversationsEnvelope.self, data).conversations
    }

    func conversationsPage(archived: Bool) async throws -> ConversationsEnvelope {
        let data = try await request("GET", "conversations", query: archived ? [URLQueryItem(name: "archived", value: "1")] : [])
        return try decode(ConversationsEnvelope.self, data)
    }

    func updateConversation(chatId: String, title: String?, archived: Bool?, pinned: Bool?) async throws -> Conversation {
        var body: [String: Any] = [:]
        if let title { body["title"] = title }
        if let archived { body["archived"] = archived }
        if let pinned { body["pinned"] = pinned }
        return try decode(Conversation.self, try await request("PATCH", "conversations/\(chatId)", body: body))
    }

    func deleteConversation(chatId: String) async throws {
        _ = try await request("DELETE", "conversations/\(chatId)")
    }

    func deleteSecretConversations() async throws -> Int {
        struct Body: Decodable { var deleted: Int? }
        return try decode(Body.self, try await request("DELETE", "conversations/secret")).deleted ?? 0
    }

    func handoff(chatId: String, profile: String, clientHandoffId: String) async throws -> Conversation {
        let body: [String: Any] = ["profile": profile, "client_handoff_id": clientHandoffId]
        return try decode(Conversation.self, try await request("POST", "conversations/\(chatId)/handoff", body: body))
    }

    func updateGroup(chatId: String, title: String?, facilitator: String?, members: [String]?, planConfirm: Bool?) async throws -> Conversation {
        var body: [String: Any] = [:]
        if let title { body["title"] = title }
        if let facilitator { body["facilitator"] = facilitator }
        if let members { body["members"] = members }
        if let planConfirm { body["plan_confirm"] = planConfirm }
        return try decode(Conversation.self, try await request("PATCH", "groups/\(chatId)", body: body))
    }

    func group(chatId: String) async throws -> Conversation {
        try decode(Conversation.self, try await request("GET", "groups/\(chatId)"))
    }

    func search(query: String) async throws -> SearchResults {
        try decode(SearchResults.self, try await request("GET", "search", query: [URLQueryItem(name: "q", value: query)]))
    }

    func createConversation(title: String?) async throws -> Conversation {
        let data = try await request("POST", "conversations", body: ["title": title as Any? ?? NSNull()])
        return try decode(Conversation.self, data)
    }

    func messages(chatId: String, since: String? = nil, before: String? = nil,
                  after: String? = nil, around: String? = nil, limit: Int? = nil) async throws -> MessagesPage {
        var query: [URLQueryItem] = []
        if let limit { query.append(URLQueryItem(name: "limit", value: String(limit))) }
        if let since { query.append(URLQueryItem(name: "since", value: since)) }
        if let before { query.append(URLQueryItem(name: "before", value: before)) }
        if let after { query.append(URLQueryItem(name: "after", value: after)) }
        if let around { query.append(URLQueryItem(name: "around", value: around)) }
        let data = try await request("GET", "conversations/\(chatId)/messages", query: query)
        let env = try decode(MessagesEnvelope.self, data)
        return MessagesPage(messages: env.messages, hasOlder: env.hasOlder, hasNewer: env.hasNewer)
    }

    func send(chatId: String?, text: String, clientMsgId: String, route: Bool,
              attachmentIds: [String] = [], profile: String? = nil, via: String? = nil,
              secret: Bool = false, settings: ChatSettings? = nil) async throws -> PostMessageResponse {
        var body: [String: Any] = ["chat_id": chatId as Any? ?? NSNull(), "text": text,
                                   "client_msg_id": clientMsgId, "route": route]
        if !attachmentIds.isEmpty { body["attachment_ids"] = attachmentIds }
        if let profile { body["profile"] = profile }
        if let via { body["via"] = via }
        if secret, chatId == nil { body["secret"] = true }
        if let model = settings?.model { body["model"] = ["provider": model.provider, "id": model.id] }
        if let reasoning = settings?.reasoning { body["reasoning"] = reasoning }
        let data = try await request("POST", "messages", body: body)
        return try decode(PostMessageResponse.self, data)
    }

    func callMarker(chatId: String, event: String, callId: String, durationS: Int?) async throws -> ChatMessage {
        struct Body: Decodable { var message: ChatMessage }
        var body: [String: Any] = ["event": event, "call_id": callId]
        if let durationS { body["duration_s"] = durationS }
        let data = try await request("POST", "conversations/\(chatId)/call", body: body)
        return try decode(Body.self, data).message
    }

    func upload(_ draft: DraftAttachment, progress: @escaping @Sendable (Double) -> Void) async throws -> Attachment {
        let boundary = "hermes-\(UUID().uuidString)"
        let body = Self.multipartBody(boundary: boundary, name: "file", filename: draft.name, mime: draft.mime, data: draft.data)
        var req = URLRequest(url: try url("attachments"), timeoutInterval: Self.requestTimeout)
        req.httpMethod = "POST"
        req.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await perform { try await session.upload(for: req, from: body, delegate: UploadProgress(progress)) }
        try Self.check(response, data, path: "attachments")
        progress(1)
        return try decode(Attachment.self, data)
    }

    func attachmentData(id: String) async throws -> Data {
        try await request("GET", "attachments/\(id)")
    }

    /// 파일 이름은 퍼센트 인코딩해 ASCII로 보낸다. 서버(_clean_name)가 한 번 디코딩하고, 따옴표·줄바꿈 같은 문자가 헤더를 깨지 못한다.
    static func multipartBody(boundary: String, name: String, filename: String, mime: String, data: Data) -> Data {
        let safe = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let encoded = filename.addingPercentEncoding(withAllowedCharacters: safe) ?? "file"
        var body = Data()
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"\(name)\"; filename=\"\(encoded)\"\r\n".utf8))
        body.append(Data("Content-Type: \(mime)\r\n\r\n".utf8))
        body.append(data)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return body
    }

    /// 자동 라우팅을 되돌린다: 그 메시지를 새 대화로 옮긴다.
    func undoRoute(messageId: String, clientMsgId: String) async throws -> PostMessageResponse {
        let data = try await request("POST", "route/undo", body: ["message_id": messageId, "client_msg_id": clientMsgId])
        return try decode(PostMessageResponse.self, data)
    }

    func stop(chatId: String) async throws -> Bool {
        struct Body: Decodable { var stopped: Bool }
        return try decode(Body.self, try await request("POST", "conversations/\(chatId)/stop")).stopped
    }

    func cancelQueued(messageId: String) async throws {
        _ = try await request("DELETE", "messages/\(messageId)")
    }

    func inbox(unreadOnly: Bool) async throws -> InboxEnvelope {
        let data = try await request("GET", "inbox", query: unreadOnly ? [URLQueryItem(name: "unread", value: "1")] : [])
        return try decode(InboxEnvelope.self, data)
    }

    func markInboxRead(id: String) async throws -> InboxItem {
        try decode(InboxItem.self, try await request("POST", "inbox/\(id)/read"))
    }

    func markInboxUnread(id: String) async throws -> InboxItem {
        try decode(InboxItem.self, try await request("POST", "inbox/\(id)/unread"))
    }

    func deleteInboxItem(id: String) async throws {
        _ = try await request("DELETE", "inbox/\(id)")
    }

    func inboxBatch(ids: [String], action: InboxBatchAction) async throws -> InboxBatchResult {
        try decode(InboxBatchResult.self, try await request("POST", "inbox/batch",
                                                            body: ["ids": ids, "action": action.rawValue]))
    }

    /// 인박스 항목에서 이어 가는 대화를 만든다.
    func followup(itemId: String) async throws -> Conversation {
        try decode(Conversation.self, try await request("POST", "inbox/\(itemId)/followup"))
    }

    /// choice나 text 중 하나로 프롬프트에 답한다. 이미 처리됐거나 만료면 .conflict.
    func answerPrompt(id: String, choice: String?, text: String?) async throws -> Prompt {
        var body: [String: Any] = [:]
        if let choice { body["choice"] = choice }
        if let text { body["text"] = text }
        return try decode(Prompt.self, try await request("POST", "prompts/\(id)/answer", body: body))
    }

    func profileMemory(name: String) async throws -> ProfileMemory {
        try decode(ProfileMemory.self, try await request("GET", "profiles/\(name)/memory"))
    }

    func addMemory(name: String, target: MemoryTarget, content: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        try await memoryWrite("POST", "profiles/\(name)/memory/\(target.rawValue)", ["content": content], allProfiles)
    }

    func replaceMemory(name: String, target: MemoryTarget, old: String, content: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        try await memoryWrite("PUT", "profiles/\(name)/memory/\(target.rawValue)", ["old": old, "content": content], allProfiles)
    }

    func removeMemory(name: String, target: MemoryTarget, old: String, allProfiles: Bool) async throws -> MemoryWriteResult {
        try await memoryWrite("POST", "profiles/\(name)/memory/\(target.rawValue)/remove", ["old": old], allProfiles)
    }

    private func memoryWrite(_ method: String, _ path: String, _ fields: [String: Any], _ allProfiles: Bool) async throws -> MemoryWriteResult {
        var body = fields
        if allProfiles { body["scope"] = "all" }
        return try decode(MemoryWriteResult.self, try await request(method, path, body: body))
    }

    func saveMemorySettings(name: String, etag: String, memoryEnabled: Bool?, userEnabled: Bool?, writeApproval: Bool?) async throws -> ProfileMemory {
        var body: [String: Any] = ["etag": etag]
        if let memoryEnabled { body["memory_enabled"] = memoryEnabled }
        if let userEnabled { body["user_profile_enabled"] = userEnabled }
        if let writeApproval { body["write_approval"] = writeApproval }
        return try decode(ProfileMemory.self, try await request("PUT", "profiles/\(name)/memory/settings", body: body))
    }

    func jobs() async throws -> JobsEnvelope {
        try decode(JobsEnvelope.self, try await request("GET", "jobs"))
    }

    func pauseJob(id: String) async throws -> CronJob {
        try decode(JobEnvelope.self, try await request("POST", "jobs/\(id)/pause")).job
    }

    func resumeJob(id: String) async throws -> CronJob {
        try decode(JobEnvelope.self, try await request("POST", "jobs/\(id)/resume")).job
    }

    /// 지금 실행(최대 1분 뒤 실행). 일시정지됐거나 실행할 수 없으면 .jobConflict.
    func runJob(id: String) async throws -> CronJob {
        try decode(JobEnvelope.self, try await request("POST", "jobs/\(id)/run")).job
    }

    func jobDetail(id: String) async throws -> JobDetail {
        try decode(JobDetail.self, try await request("GET", "jobs/\(id)"))
    }

    func createJob(_ body: [String: Any]) async throws -> CronJob {
        try decode(JobEnvelope.self, try await request("POST", "jobs", body: body)).job
    }

    func updateJob(id: String, _ body: [String: Any]) async throws -> CronJob {
        try decode(JobEnvelope.self, try await request("PATCH", "jobs/\(id)", body: body)).job
    }

    func deleteJob(id: String) async throws {
        _ = try await request("DELETE", "jobs/\(id)")
    }

    func jobTargets() async throws -> [JobTarget] {
        try decode([JobTarget].self, try await request("GET", "jobs/targets"))
    }

    func jobRuns(id: String, limit: Int) async throws -> [JobRun] {
        try decode([JobRun].self, try await request("GET", "jobs/\(id)/runs", query: [URLQueryItem(name: "limit", value: String(limit))]))
    }

    func jobRunDetail(id: String, runId: String) async throws -> JobRunDetail {
        try decode(JobRunDetail.self, try await request("GET", "jobs/\(id)/runs/\(runId)"))
    }

    func schedulePreview(_ schedule: [String: Any]) async throws -> SchedulePreview {
        try decode(SchedulePreview.self, try await request("POST", "jobs/schedule-preview", body: ["schedule": schedule]))
    }

    func models() async throws -> ModelCatalog {
        try decode(ModelCatalog.self, try await request("GET", "models"))
    }

    func settings(chatId: String) async throws -> ChatSettings {
        try decode(ChatSettings.self, try await request("GET", "conversations/\(chatId)/settings"))
    }

    func updateSettings(chatId: String, _ settings: ChatSettings) async throws -> ChatSettings {
        let model: Any = settings.model.map { ["provider": $0.provider, "id": $0.id] } ?? NSNull()
        let body: [String: Any] = ["model": model, "reasoning": settings.reasoning as Any? ?? NSNull()]
        return try decode(ChatSettings.self, try await request("PUT", "conversations/\(chatId)/settings", body: body))
    }

    func profiles() async throws -> [ProfileSummary] {
        try decode(ProfilesEnvelope.self, try await request("GET", "profiles")).profiles
    }

    func profileDetail(name: String) async throws -> ProfileDetail {
        try decode(ProfileDetail.self, try await request("GET", "profiles/\(name)"))
    }

    func profileSoul(name: String) async throws -> ProfileSoul {
        try decode(ProfileSoul.self, try await request("GET", "profiles/\(name)/soul"))
    }

    func saveProfileSoul(name: String, text: String, etag: String) async throws -> ProfileSoul {
        try decode(ProfileSoul.self, try await request("PUT", "profiles/\(name)/soul", body: ["text": text, "etag": etag]))
    }

    func saveProfileMeta(name: String, displayName: String?, description: String?, etag: String) async throws -> ProfileDetail {
        var body: [String: Any] = ["etag": etag]
        if let displayName { body["display_name"] = displayName }
        if let description { body["description"] = description }
        return try decode(ProfileDetail.self, try await request("PUT", "profiles/\(name)/meta", body: body))
    }

    func saveProfileConfig(name: String, model: ModelRef?, reasoning: String?, etag: String) async throws -> ProfileDetail {
        var body: [String: Any] = ["etag": etag]
        if let model {
            body["model"] = model.id
            body["provider"] = model.provider
        }
        if let reasoning { body["reasoning_effort"] = reasoning }
        return try decode(ProfileDetail.self, try await request("PATCH", "profiles/\(name)/config", body: body))
    }

    func profileModels(name: String) async throws -> ModelCatalog {
        try decode(ModelCatalog.self, try await request("GET", "profiles/\(name)/models"))
    }

    func system() async throws -> SystemStatus {
        try decode(SystemStatus.self, try await request("GET", "system"))
    }

    /// POST /profiles 본문. 비어 있는 표시 이름·설명과 복제 원본 없음은 보내지 않는다.
    static func createProfileBody(name: String, displayName: String?, description: String?, cloneFrom: String?) -> [String: Any] {
        var body: [String: Any] = ["name": name]
        if let displayName, !displayName.isEmpty { body["display_name"] = displayName }
        if let description, !description.isEmpty { body["description"] = description }
        if let cloneFrom { body["clone_from"] = cloneFrom }
        return body
    }

    func createProfile(name: String, displayName: String?, description: String?, cloneFrom: String?) async throws -> ProfileDetail {
        let body = Self.createProfileBody(name: name, displayName: displayName, description: description, cloneFrom: cloneFrom)
        return try decode(ProfileDetail.self, try await request("POST", "profiles", body: body, timeout: Self.profileLifecycleTimeout))
    }

    func parkProfile(name: String) async throws -> ProfileParkResult {
        try decode(ProfileParkResult.self, try await request("POST", "profiles/\(name)/park", timeout: Self.profileLifecycleTimeout))
    }

    func unparkProfile(name: String) async throws -> ProfileParkResult {
        try decode(ProfileParkResult.self, try await request("POST", "profiles/\(name)/unpark", timeout: Self.profileLifecycleTimeout))
    }

    func profileDeleteCheck(name: String) async throws -> ProfileDeleteCheck {
        try decode(ProfileDeleteCheck.self, try await request("GET", "profiles/\(name)/delete-check"))
    }

    func deleteProfile(name: String, confirmName: String) async throws -> ProfileDeleteResult {
        try decode(ProfileDeleteResult.self, try await request("DELETE", "profiles/\(name)", body: ["confirm_name": confirmName]))
    }

    func profileAvatar(name: String, etag: String?) async throws -> ProfileAvatarResponse {
        var req = URLRequest(url: try url("profiles/\(name)/avatar"), timeoutInterval: Self.requestTimeout)
        req.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        // 앱이 직접 캐시한다: URLSession 캐시가 304를 200으로 바꿔 돌려주지 않게 한다.
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if let etag { req.setValue("\"\(etag)\"", forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await perform { try await session.data(for: req) }
        if (response as? HTTPURLResponse)?.statusCode == 304 { return .notModified }
        try Self.check(response, data, path: "profiles")
        let header = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "ETag")
        return .image(data, etag: header.map(Self.unquotedETag))
    }

    func setProfileAppChat(name: String, enabled: Bool, autoRoute: Bool?) async throws -> ProfileAppChatResult {
        var body: [String: Any] = ["enabled": enabled]
        if enabled, let autoRoute { body["auto_route"] = autoRoute }
        return try decode(ProfileAppChatResult.self, try await request("PUT", "profiles/\(name)/app-chat", body: body))
    }

    /// 서버가 60초까지 기다리므로 보통 요청보다 길게 기다린다.
    static let describeTimeout: TimeInterval = 75

    func describeProfile(name: String, overwrite: Bool) async throws -> ProfileDetail {
        let data = try await request("POST", "profiles/\(name)/describe", body: ["overwrite": overwrite],
                                     timeout: Self.describeTimeout)
        return try decode(ProfileDetail.self, data)
    }

    func saveProfileIcon(name: String, emoji: String?, color: String?, etag: String) async throws -> ProfileDetail {
        let body: [String: Any] = ["emoji": emoji as Any? ?? NSNull(), "color": color as Any? ?? NSNull(), "etag": etag]
        return try decode(ProfileDetail.self, try await request("PUT", "profiles/\(name)/icon", body: body))
    }

    func uploadProfileAvatar(name: String, data: Data, mime: String) async throws -> ProfileDetail {
        let path = "profiles/\(name)/avatar"
        let boundary = "hermes-\(UUID().uuidString)"
        let filename = mime == "image/png" ? "avatar.png" : "avatar.jpg"
        let body = Self.multipartBody(boundary: boundary, name: "file", filename: filename, mime: mime, data: data)
        var req = URLRequest(url: try url(path), timeoutInterval: Self.requestTimeout)
        req.httpMethod = "PUT"
        req.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let (respData, response) = try await perform { try await session.upload(for: req, from: body) }
        try Self.check(response, respData, path: path)
        return try decode(ProfileDetail.self, respData)
    }

    func deleteProfileAvatar(name: String) async throws -> ProfileDetail {
        try decode(ProfileDetail.self, try await request("DELETE", "profiles/\(name)/avatar"))
    }

    /// 서버는 8초까지 합성한다. 앱은 문장마다 2초만 기다리고(ServerSpeech) 늦으면 버리지만, 미리 받기는 조금 더 기다려 둔다.
    static let ttsTimeout: TimeInterval = 10

    func tts(text: String) async throws -> ServerAudio {
        let (data, response) = try await send("POST", "tts", body: ["text": text], timeout: Self.ttsTimeout)
        return ServerAudio(data: data, contentType: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Type"))
    }

    /// 설정 안내 줄용: 서버에 닿지 않을 때 줄이 오래 `확인 중`으로 남지 않게 짧게.
    static let ttsInfoTimeout: TimeInterval = 3

    func ttsInfo() async throws -> TTSInfo {
        try decode(TTSInfo.self, try await request("GET", "tts/info", timeout: Self.ttsInfoTimeout))
    }

    func ttsSettings() async throws -> TTSSettings {
        try decode(TTSSettings.self, try await request("GET", "tts/settings", timeout: Self.ttsInfoTimeout))
    }

    func setTTSSettings(_ settings: TTSSettings) async throws -> TTSSettings {
        let body = ["engine": settings.engine.rawValue, "voice": settings.voice]
        return try decode(TTSSettings.self, try await request("PUT", "tts/settings", body: body, timeout: Self.ttsInfoTimeout))
    }

    func registerDevice(token: String, environment: String, settings: PushSettings) async throws {
        let body: [String: Any] = ["token": token, "environment": environment, "settings": settings.body]
        _ = try await request("POST", "devices", body: body)
    }

    func updateDeviceSettings(token: String, settings: PushSettings) async throws {
        _ = try await request("PUT", "devices/\(token)/settings", body: settings.body)
    }

    func deleteDevice(token: String) async throws {
        _ = try await request("DELETE", "devices/\(token)")
    }

    /// `"abc"`·`W/"abc"` → `abc`.
    static func unquotedETag(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("W/") { text.removeFirst(2) }
        return text.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }

    /// WS 업그레이드 요청. 토큰은 URL이 아니라 Authorization 헤더로 보낸다(주소는 로그에 남을 수 있다).
    func webSocketRequest() throws -> URLRequest {
        var c = try components("ws")
        c.scheme = c.scheme?.lowercased() == "http" ? "ws" : "wss"
        guard let url = c.url else { throw APIError.unreachable }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    // MARK: - 내부

    private func request(_ method: String, _ path: String, query: [URLQueryItem] = [],
                         body: [String: Any]? = nil, timeout: TimeInterval = APIClient.requestTimeout) async throws -> Data {
        try await send(method, path, query: query, body: body, timeout: timeout).0
    }

    /// request와 같고 응답 머리글도 돌려준다(TTS의 Content-Type).
    private func send(_ method: String, _ path: String, query: [URLQueryItem] = [],
                      body: [String: Any]? = nil, timeout: TimeInterval = APIClient.requestTimeout) async throws -> (Data, URLResponse) {
        var c = try components(path)
        if !query.isEmpty {
            c.queryItems = query
            // URLComponents는 값의 `+`를 그대로 두는데 서버는 이를 공백으로 읽는다(since의 +09:00).
            c.percentEncodedQuery = c.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = c.url else { throw APIError.unreachable }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.cachePolicy = .reloadIgnoringLocalCacheData  // 다른 세션을 주입해도 캐시를 읽지 않는다
        req.setValue("Bearer \(settings.token)", forHTTPHeaderField: "Authorization")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let (data, response) = try await perform { try await session.data(for: req) }
        try Self.check(response, data, path: path)
        return (data, response)
    }

    private func url(_ path: String) throws -> URL {
        guard let url = try components(path).url else { throw APIError.unreachable }
        return url
    }

    /// 네트워크 호출을 감싸 실패를 APIError로 바꾼다.
    private func perform(_ call: () async throws -> (Data, URLResponse)) async throws -> (Data, URLResponse) {
        do {
            return try await call()
        } catch {
            // 작업이 취소된 것(화면을 떠남·폴링 멈춤)은 서버에 닿지 않은 게 아니다. 호출한 쪽이 상태를 건드리지 않게 취소로 알린다.
            if error is CancellationError || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw APIError.unreachable
        }
    }

    private static func check(_ response: URLResponse, _ data: Data, path: String) throws {
        guard let http = response as? HTTPURLResponse else { throw APIError.unreachable }
        switch http.statusCode {
        case 200..<300: return
        case 401: throw APIError.unauthorized
        case 404: throw APIError.notFound
        case 400: throw APIError.badRequest(errorMessage(data))
        case 409:
            if isMemoryPath(path), errorMessage(data) == "changed" { throw APIError.memory("changed") }
            if isToolPath(path) { throw APIError.toolConflict(errorMessage(data)) }
            if path.hasPrefix("rooms/") { throw APIError.roomConflict(errorMessage(data)) }
            if errorMessage(data) == "secret_profile_missing" { throw APIError.secretProfileMissing }
            if path.hasPrefix("jobs/") { throw jobConflict(data) }
            if path.hasPrefix("conversations/"), path.hasSuffix("/handoff") { throw APIError.handoffConflict(errorMessage(data)) }
            if path.hasPrefix("profiles/") {
                let message = errorMessage(data)
                if profileConflictReasons.contains(message) { throw APIError.profileConflict(message) }
            }
            throw APIError.conflict(conflictPrompt(data))
        case 422:
            if isMemoryPath(path) { throw APIError.memory(errorMessage(data)) }
            if path.hasPrefix("prompts/") { throw APIError.promptFailed(conflictPrompt(data)) }
            throw APIError.server(422)
        case 501:
            if isMemoryPath(path) { throw APIError.memory(errorMessage(data)) }
            throw APIError.server(501)
        default: throw APIError.server(http.statusCode)
        }
    }

    private static func isToolPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count >= 3 && parts[0] == "profiles" && (parts[2] == "mcp" || parts[2] == "plugins")
    }

    private static func isMemoryPath(_ path: String) -> Bool {
        let parts = path.split(separator: "/")
        return parts.count >= 3 && parts[0] == "profiles" && parts[2] == "memory"
    }

    /// .profileConflict로 따로 알리는 프로필 409 사유.
    static let profileConflictReasons: Set<String> = [
        "describe running", "user description", "app plugin disabled", "app plugin not installed", "app plugin path in use",
        "assets not writable", "conversations running",
    ]

    /// 설정의 서버 주소가 http(s)가 아니거나 깨져 있으면 앱을 멈추지 않고 unreachable로 실패한다.
    private func components(_ path: String) throws -> URLComponents {
        guard let c = URLComponents(url: settings.serverURL.appendingPathComponent(path), resolvingAgainstBaseURL: false),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              c.host?.isEmpty == false else { throw APIError.unreachable }
        return c
    }

    private func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        do { return try decoder.decode(type, from: data) } catch { throw APIError.server(200) }
    }

    private static func conflictPrompt(_ data: Data) -> Prompt? {
        struct Body: Decodable { var prompt: Prompt? }
        return try? Self.decoder.decode(Body.self, from: data).prompt
    }

    private static func jobConflict(_ data: Data) -> APIError {
        struct Body: Decodable { var error: String?; var job: CronJob? }
        let body = try? Self.decoder.decode(Body.self, from: data)
        return .jobConflict(body?.error ?? "", body?.job)
    }

    private static func errorMessage(_ data: Data) -> String {
        (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?["error"] as? String ?? ""
    }
}

extension APIClient: ToolConnectionsAPI {
    func mcpServers(profile: String) async throws -> McpList {
        try decode(McpList.self, try await request("GET", "profiles/\(profile)/mcp"))
    }

    func mcpDetail(profile: String, server: String) async throws -> McpDetail {
        try decode(McpDetail.self, try await request("GET", "profiles/\(profile)/mcp/\(server)"))
    }

    func addMcpServer(profile: String, _ new: NewMcpServer) async throws -> McpCreateResult {
        // 명령형은 추가 직후 연결 시험까지 하므로 시험 시간만큼 기다린다.
        let timeout = new.transport == .stdio ? Self.toolTestTimeout : Self.toolWriteTimeout
        return try decode(McpCreateResult.self, try await request("POST", "profiles/\(profile)/mcp", body: new.body, timeout: timeout))
    }

    func setMcpEnabled(profile: String, server: String, enabled: Bool) async throws -> McpMutation {
        try decode(McpMutation.self, try await request("PUT", "profiles/\(profile)/mcp/\(server)/enabled", body: ["enabled": enabled],
                                                       timeout: Self.toolWriteTimeout))
    }

    func setMcpTools(profile: String, server: String, include: [String]?, exclude: [String]?) async throws -> McpMutation {
        let body: [String: Any] = ["include": include ?? NSNull(), "exclude": exclude ?? NSNull()]
        return try decode(McpMutation.self, try await request("PUT", "profiles/\(profile)/mcp/\(server)/tools", body: body,
                                                              timeout: Self.toolWriteTimeout))
    }

    func testMcpServer(profile: String, server: String) async throws -> McpTestResult {
        try decode(McpTestResult.self, try await request("POST", "profiles/\(profile)/mcp/\(server)/test", timeout: Self.toolTestTimeout))
    }

    func deleteMcpServer(profile: String, server: String) async throws {
        _ = try await request("DELETE", "profiles/\(profile)/mcp/\(server)", timeout: Self.toolWriteTimeout)
    }

    func plugins(profile: String) async throws -> [PluginItem] {
        struct Body: Decodable { var plugins: [PluginItem] }
        return try decode(Body.self, try await request("GET", "profiles/\(profile)/plugins")).plugins
    }

    func setPluginEnabled(profile: String, key: String, enabled: Bool) async throws -> PluginToggleResult {
        try decode(PluginToggleResult.self,
                   try await request("PUT", "profiles/\(profile)/plugins/enabled", body: ["key": key, "enabled": enabled],
                                     timeout: Self.pluginToggleTimeout))
    }

    func savePluginEnv(profile: String, key: String, values: [String: String]) async throws -> PluginItem? {
        struct Body: Decodable { var plugin: PluginItem? }
        return try decode(Body.self, try await request("PUT", "profiles/\(profile)/plugins/env", body: ["key": key, "values": values])).plugin
    }

    func removePlugin(profile: String, key: String) async throws -> PluginActivation? {
        struct Body: Decodable { var activation: PluginActivation? }
        return try decode(Body.self, try await request("POST", "profiles/\(profile)/plugins/remove", body: ["key": key],
                                                       timeout: Self.pluginToggleTimeout)).activation
    }

    func pluginCatalog(profile: String, query: String, limit: Int) async throws -> CatalogPage {
        let q = [URLQueryItem(name: "q", value: query), URLQueryItem(name: "limit", value: String(limit))]
        return try decode(CatalogPage.self, try await request("GET", "profiles/\(profile)/plugins/catalog", query: q))
    }

    func installPlugin(profile: String, catalogName: String, env: [String: String]) async throws -> PluginInstallResult {
        try decode(PluginInstallResult.self,
                   try await request("POST", "profiles/\(profile)/plugins/install",
                                     body: ["catalog_name": catalogName, "env": env], timeout: Self.pluginInstallTimeout))
    }
}

/// 업로드 진행률을 task delegate로 받아 0...1로 넘긴다.
private final class UploadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let report: @Sendable (Double) -> Void
    init(_ report: @escaping @Sendable (Double) -> Void) { self.report = report }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        report(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend)))
    }
}

extension APIClient: RoomsAPI {
    /// 방 만들기·참여자 추가: 서버가 프로필마다 연결을 맺느라 오래 걸릴 수 있다.
    static let roomSeatingTimeout: TimeInterval = 150

    func rooms() async throws -> RoomsEnvelope {
        try decode(RoomsEnvelope.self, try await request("GET", "rooms"))
    }

    func room(id: String) async throws -> RoomDetail {
        try decode(RoomDetail.self, try await request("GET", "rooms/\(id)"))
    }

    func createRoom(clientId: String, profiles: [String], lead: String, name: String?) async throws -> Room {
        var body: [String: Any] = ["client_id": clientId, "profiles": profiles, "lead": lead]
        if let name { body["name"] = name }
        return try decode(Room.self, try await request("POST", "rooms", body: body, timeout: Self.roomSeatingTimeout))
    }

    func updateRoom(id: String, name: String?, leadMemberId: String?, addProfiles: [String]?, conclusionBy: RoomConclusionBy?) async throws -> Room {
        var body: [String: Any] = [:]
        if let name { body["name"] = name }
        if let leadMemberId { body["lead_member_id"] = leadMemberId }
        if let addProfiles { body["add_profiles"] = addProfiles }
        if let conclusionBy { body["conclusion_by"] = conclusionBy.rawValue }
        return try decode(Room.self, try await request("PATCH", "rooms/\(id)", body: body,
                                                   timeout: addProfiles == nil ? Self.requestTimeout : Self.roomSeatingTimeout))
    }

    func deleteRoom(id: String) async throws {
        _ = try await request("DELETE", "rooms/\(id)")
    }

    func sendRoomMessage(roomId: String, clientId: String, text: String, to: String?, cardId: String?) async throws -> RoomPending {
        let body: [String: Any] = ["client_id": clientId, "text": text,
                                   "to": to as Any? ?? NSNull(), "card_id": cardId as Any? ?? NSNull()]
        return try decode(RoomPending.self, try await request("POST", "rooms/\(roomId)/messages", body: body))
    }

    func cancelRoomMessage(roomId: String, clientId: String) async throws {
        _ = try await request("DELETE", "rooms/\(roomId)/messages/\(clientId)")
    }

    func concludeRoomCard(roomId: String, cardId: String) async throws {
        _ = try await request("POST", "rooms/\(roomId)/cards/\(cardId)/conclude", body: [:])
    }

    func continueRoomCard(roomId: String, cardId: String) async throws {
        _ = try await request("POST", "rooms/\(roomId)/cards/\(cardId)/continue", body: [:])
    }

    func stopRoom(id: String) async throws {
        _ = try await request("POST", "rooms/\(id)/stop", body: [:])
    }

    func resolveRoomTask(roomId: String, task: RoomCard.UncertainTask, retry: Bool) async throws {
        _ = try await request("POST", "rooms/\(roomId)/tasks/\(task.taskId)/\(retry ? "retry" : "discard")",
                              body: ["member_id": task.memberId, "execution_generation": task.executionGeneration])
    }

    func approveRoomCommand(roomId: String, approval: RoomCard.Approval, choice: String) async throws {
        _ = try await request("POST", "rooms/\(roomId)/approve",
                              body: ["member_id": approval.memberId, "task_id": approval.taskId,
                                     "execution_generation": approval.executionGeneration,
                                     "request_id": approval.requestId, "choice": choice])
    }

    func setRoomViewing(roomId: String, viewing: Bool) async throws {
        _ = try await request("POST", "rooms/\(roomId)/viewing", body: ["viewing": viewing])
    }
}

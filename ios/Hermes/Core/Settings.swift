// 구현 목적: 서버 주소(UserDefaults)와 토큰(키체인) 설정. 주소는 http(s)만 받는다.
import Foundation
import Observation

@Observable
final class AppSettings {
    /// 처음 실행할 때의 서버 주소: 빌드 설정 HERMES_DEFAULT_SERVER_URL(Config/Local.xcconfig, git 제외)이 Info.plist
    /// `HermesDefaultServerURL`로 들어온다. 값이 없거나 http(s)가 아니면 nil: 서버 연결 화면에서 주소를 넣어야 한다.
    static let defaultServerURL: URL? = configuredServerURL(Bundle.main.infoDictionary)
    static let defaultServerURLInfoKey = "HermesDefaultServerURL"
    /// 저장된 주소도 기본 주소도 없을 때 serverURL 자리. http(s)가 아니라 요청은 unreachable로 실패한다(APIClient.components).
    static let noServerURL = URL(string: "about:blank")!
    private static let urlKey = "serverURL"
    private static let tokenAccount = "token"
    private static let showSummaryKey = "home.showSummary"
    private static let showWaitingKey = "home.showWaiting"
    private static let showRecentKey = "home.showRecent"
    private static let showJobsKey = "home.showJobs"
    private static let voiceEndpointDelayKey = "voiceCall.endpointDelay"
    private static let voiceCallVoiceKey = "voiceCall.voice"
    private static let thinkingCueKey = "voiceCall.thinkingCue"
    private static let startSoundKey = "voiceCall.startSound"
    private static let ttsEngineKey = "tts.lastEngine"
    private static let inboxChipKey = "inbox.chip"
    private static let chatProfileFilterKey = "chat.profileFilter"
    private static let archiveProfileFilterKey = "chat.archiveProfileFilter"
    private static let dockedListWidthKey = "chat.dockedListWidth"
    private static let dockedListCollapsedKey = "chat.dockedListCollapsed"
    private static let pushSettingsKey = "push.settings"

    /// 음성 통화 말 끝 판단 시간(초): 이만큼 조용하면 지금까지 말한 글을 보낸다(M14 D2·D7).
    static let defaultVoiceEndpointDelay: Double = 1.5
    static let voiceEndpointDelayRange: ClosedRange<Double> = 0.8...3.0

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let keychain: TokenStoring

    var serverURL: URL {
        didSet { defaults.set(serverURL.absoluteString, forKey: Self.urlKey) }
    }
    var showSummary: Bool { didSet { defaults.set(showSummary, forKey: Self.showSummaryKey) } }
    var showWaiting: Bool { didSet { defaults.set(showWaiting, forKey: Self.showWaitingKey) } }
    var showRecent: Bool { didSet { defaults.set(showRecent, forKey: Self.showRecentKey) } }
    var showJobs: Bool { didSet { defaults.set(showJobs, forKey: Self.showJobsKey) } }
    /// 말 끝 판단 시간(초). 쓰는 쪽은 `clampedEndpointDelay`를 거친다(0.8~3.0, 0.1초 단위).
    var voiceEndpointDelay: Double { didSet { defaults.set(voiceEndpointDelay, forKey: Self.voiceEndpointDelayKey) } }
    /// 통화 목소리(AVSpeechSynthesisVoice identifier). nil = 기본: 설치된 ko-KR 중 품질이 가장 좋은 목소리.
    var voiceCallVoiceID: String? { didSet { defaults.set(voiceCallVoiceID, forKey: Self.voiceCallVoiceKey) } }
    /// 통화의 생각 중 소리. nil = 끔. 저장한 적 없으면 기본(울림).
    var thinkingCue: ThinkingCue? {
        didSet { defaults.set(ThinkingCue.storedValue(thinkingCue), forKey: Self.thinkingCueKey) }
    }
    /// 통화 시작 소리. nil = 끔. 저장한 적 없으면 기본(올라가는 두 음).
    var callStartSound: CallStartSound? {
        didSet { defaults.set(CallStartSound.storedValue(callStartSound), forKey: Self.startSoundKey) }
    }
    /// 편지함에서 고른 칩(InboxChip.rawValue). 앱이 켜져 있는 동안만 기억하고, 다시 켜면 `전체`로 시작한다
    /// (사용자 요청 2026-11-25). 모르는 값이면 화면이 `전체`로 읽는다.
    var inboxChip = "all"
    /// 채팅 목록·보관함에서 마지막으로 고른 프로필 칩(ConversationProfileFilter.Selection.raw). 없어진 값은 화면이 `전체`로 읽는다.
    var chatProfileFilter: String { didSet { defaults.set(chatProfileFilter, forKey: Self.chatProfileFilterKey) } }
    var archiveProfileFilter: String { didSet { defaults.set(archiveProfileFilter, forKey: Self.archiveProfileFilterKey) } }
    /// Duo 안쪽 화면 가로의 옆 목록 폭(경계를 끌어 정한 값). 화면이 쓸 때 ChatLayoutMode.clampedDockedListWidth로 자른다.
    var dockedListWidth: Double { didSet { defaults.set(dockedListWidth, forKey: Self.dockedListWidthKey) } }
    /// Duo 안쪽 화면 가로의 옆 목록을 접었는지.
    var dockedListCollapsed: Bool { didSet { defaults.set(dockedListCollapsed, forKey: Self.dockedListCollapsedKey) } }
    /// 받을 알림 설정(JSON). 바꿀 때는 PushNotifications.update를 거쳐 서버에도 반영한다.
    var pushSettings: PushSettings {
        didSet { defaults.set(try? JSONEncoder().encode(pushSettings), forKey: Self.pushSettingsKey) }
    }
    /// 바꿀 때는 `saveToken(_:)`을 쓴다(키체인 저장이 성공해야 바뀐다).
    private(set) var token: String

    init(defaults: UserDefaults = .standard, keychain: TokenStoring = Keychain(),
         defaultServerURL: URL? = AppSettings.defaultServerURL) {
        self.defaults = defaults
        self.keychain = keychain
        defaults.removeObject(forKey: "firstScreen")  // 첫 화면 설정은 없어졌다(홈 고정). 남은 값을 지운다.
        serverURL = defaults.string(forKey: Self.urlKey).flatMap(Self.validatedServerURL) ?? defaultServerURL ?? Self.noServerURL
        showSummary = defaults.object(forKey: Self.showSummaryKey) as? Bool ?? true
        showWaiting = defaults.object(forKey: Self.showWaitingKey) as? Bool ?? true
        showRecent = defaults.object(forKey: Self.showRecentKey) as? Bool ?? true
        showJobs = defaults.object(forKey: Self.showJobsKey) as? Bool ?? true
        voiceEndpointDelay = Self.clampedEndpointDelay(
            defaults.object(forKey: Self.voiceEndpointDelayKey) as? Double ?? Self.defaultVoiceEndpointDelay)
        voiceCallVoiceID = defaults.string(forKey: Self.voiceCallVoiceKey)
        thinkingCue = ThinkingCue.stored(defaults.string(forKey: Self.thinkingCueKey))
        callStartSound = CallStartSound.stored(defaults.string(forKey: Self.startSoundKey))
        defaults.removeObject(forKey: Self.inboxChipKey)  // 예전 빌드가 저장해 둔 칩
        chatProfileFilter = defaults.string(forKey: Self.chatProfileFilterKey) ?? "all"
        archiveProfileFilter = defaults.string(forKey: Self.archiveProfileFilterKey) ?? "all"
        dockedListWidth = defaults.object(forKey: Self.dockedListWidthKey) as? Double ?? Double(ChatLayoutMode.dockedListWidth)
        dockedListCollapsed = defaults.object(forKey: Self.dockedListCollapsedKey) as? Bool ?? false
        pushSettings = defaults.data(forKey: Self.pushSettingsKey)
            .flatMap { try? JSONDecoder().decode(PushSettings.self, from: $0) } ?? .default
        token = keychain.get(Self.tokenAccount) ?? ""
    }

    /// 서버가 마지막으로 알려 준 읽기 엔진(heygen·hermes): 통화·읽기 세션이 /tts/info 답이 오기 전에도 맞는 문장 마감으로 시작한다.
    static func rememberTTSEngine(_ engine: String, defaults: UserDefaults = .standard) {
        defaults.set(engine, forKey: ttsEngineKey)
    }

    static func rememberedTTSEngine(defaults: UserDefaults = .standard) -> String? {
        defaults.string(forKey: ttsEngineKey)
    }

    func saveToken(_ value: String) throws {
        let clean = Self.sanitizedToken(value)
        try keychain.set(clean, for: Self.tokenAccount)
        token = clean
    }

    /// 토큰을 먼저 저장하고, 성공했을 때만 서버 주소를 바꾼다. 토큰 저장이 실패하면 던지고 주소는 그대로다.
    func save(serverURL url: URL, token value: String) throws {
        if Self.sanitizedToken(value) != token { try saveToken(value) }
        serverURL = url
    }

    /// 복사·붙여넣기로 딸려 오는 공백, 줄바꿈, 보이지 않는 문자, zsh의 `%` 표시를 걷어낸다.
    /// 토큰은 영문·숫자·`-`·`_`만 쓰므로 그 밖의 문자는 모두 버린다.
    static func sanitizedToken(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn:
            "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_")
        return String(String.UnicodeScalarView(text.unicodeScalars.filter { allowed.contains($0) }))
    }

    /// 말 끝 판단 시간을 0.8~3.0초, 0.1초 단위로 맞춘다. 숫자가 아니면 기본값.
    static func clampedEndpointDelay(_ value: Double) -> Double {
        guard value.isFinite else { return defaultVoiceEndpointDelay }
        let clamped = min(max(value, voiceEndpointDelayRange.lowerBound), voiceEndpointDelayRange.upperBound)
        return (clamped * 10).rounded() / 10
    }

    /// Info.plist의 기본 서버 주소. 빌드 설정이 비어 있으면 빈 글이 들어오므로 검사를 거친다.
    static func configuredServerURL(_ info: [String: Any]?) -> URL? {
        (info?[defaultServerURLInfoKey] as? String).flatMap(validatedServerURL)
    }

    /// 사용자가 입력한 주소를 검사한다. http/https 이고 호스트가 있어야 한다.
    static func validatedServerURL(_ text: String) -> URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed),
              let scheme = c.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = c.host, !host.isEmpty,
              let url = c.url else { return nil }
        return url
    }
}

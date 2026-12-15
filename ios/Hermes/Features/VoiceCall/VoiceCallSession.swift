// 구현 목적: 음성 통화 한 번의 상태 기계(D4). 듣기 → 보내기 → 확인 → 말하기 → 다시 듣기로 돌고, 끝내기·중단이면 끝난다.
// 디자인 패턴: 오디오는 VoiceCallEngine(실제는 VoiceCallAudio)이 맡고, 보내기·답변은 ChatStore 기존 경로를 그대로 쓴다.
// 답변은 스토어의 메시지를 다시 훑어(scan) 아직 넘기지 않은 글만 엔진의 문장 큐로 넘긴다. 이벤트 순서와 상관없이
// 같은 글을 두 번 읽지 않는다. 시간은 VoiceCallClock으로만 재서 테스트가 가짜 시계로 90초 제한까지 돌린다.
// 글과 목소리 맞추기(call-sync): `말하는 중`과 그 자막은 엔진이 소리를 내기 시작한 문장(voicedSentence)을 따른다. 소리가 나기 전에는
// `확인 중`이고, 보내는 중·답을 기다리거나 읽는 중에는 엔진에 기다림을 알려(setThinking) 소리가 없는 동안 생각 중 소리가 나게 한다.
import Foundation
import Observation
import Speech

/// 통화 화면이 쓰는 엔진 면. VoiceCallAudio가 그대로 따르고, 테스트·화면 캡처는 가짜 엔진을 넣는다.
@MainActor
protocol VoiceCallEngine: AnyObject {
    var isRunning: Bool { get }
    var isMuted: Bool { get }
    var isSpeaking: Bool { get }
    /// 소리가 나는 중이거나 읽을 문장이 남았다(답을 기다리며 조용한 동안은 거짓).
    var isPlayingSpeech: Bool { get }
    var micLevel: Double { get }
    var speakLevel: Double { get }
    var levelSampleInterval: TimeInterval { get }
    var transcript: String { get }
    var speakingSentence: String? { get }
    /// 소리가 실제로 나기 시작한 문장(자막). 첫 소리 전·끊긴 뒤는 nil.
    var voicedSentence: String? { get }
    var endpointDelay: TimeInterval { get set }
    var voiceIdentifier: String? { get set }
    /// 생각 중 소리(nil = 끔).
    var thinkingCue: ThinkingCue? { get set }
    /// 통화 시작 소리(nil = 끔). start가 듣기 시작할 때 한 번 튼다.
    var startSound: CallStartSound? { get set }
    var onEvent: ((VoiceCallAudioEvent) -> Void)? { get set }
    func start() async throws
    func stop()
    func setMuted(_ muted: Bool)
    func enqueueSpeech(_ chunk: String)
    func finishSpeech()
    func stopSpeaking()
    /// 끼어들기로 끊은 읽기를 끊긴 문장부터 다시 읽는다. 이어 읽을 것이 없거나 지원하지 않으면 false.
    func resumeSpeech() -> Bool
    /// 통화가 답을 기다리는 중인지. 참이면 엔진은 소리가 나지 않는 동안 생각 중 소리를 튼다.
    func setThinking(_ thinking: Bool)
}

extension VoiceCallAudio: VoiceCallEngine {}

/// 화면이 보이는 상태. VoiceOver는 듣는 중·확인 중·말하는 중으로 읽는다(sending도 확인 중).
enum VoiceCallPhase: Equatable {
    case idle, listening, sending, thinking, speaking, ended

    var accessibilityText: String {
        switch self {
        case .idle: "연결 중"
        case .listening: "듣는 중"
        case .sending, .thinking: "확인 중"
        case .speaking: "말하는 중"
        case .ended: "통화 끝"
        }
    }
}

/// 통화를 시작하지 못한 이유(명사형 안내). 권한이면 설정 링크를 함께 보인다.
enum VoiceCallStartFailure: Equatable {
    case microphoneDenied, speechDenied, startFailed

    var title: String {
        switch self {
        case .microphoneDenied: "마이크 권한 필요"
        case .speechDenied: "음성 인식 권한 필요"
        case .startFailed: "통화 시작 실패"
        }
    }

    var message: String {
        switch self {
        case .microphoneDenied: "설정에서 마이크 허용 필요"
        case .speechDenied: "설정에서 음성 인식 허용 필요"
        case .startFailed: "잠시 후 다시 시도 필요"
        }
    }

    var opensSettings: Bool { self != .startFailed }

    /// 권한 거절 뒤 어느 쪽이 막혔는지: 음성 인식을 먼저 묻으므로(requestSpeechAndMicPermissions) 그쪽부터 본다.
    static func deniedPermission() -> VoiceCallStartFailure {
        SFSpeechRecognizer.authorizationStatus() == .authorized ? .microphoneDenied : .speechDenied
    }
}

/// 확인 중 자막 위의 도구 한 줄: `<도구 이름> · 도구 N개`.
struct VoiceCallToolLine: Equatable {
    let name: String
    let icon: String
    let count: Int

    var text: String { "\(name) · 도구 \(count)개" }

    /// 이 턴의 도구 줄들 중 마지막 도구의 한국어 이름과 아이콘(도구 카드와 같은 이름·아이콘), 개수.
    static func make(_ tools: [ChatMessage]) -> VoiceCallToolLine? {
        guard let last = tools.last else { return nil }
        guard let raw = last.tool?.name else {
            let legacy = legacyName(last.content)
            return VoiceCallToolLine(name: legacy, icon: ToolCallPresentation.icon(for: legacy), count: tools.count)
        }
        return VoiceCallToolLine(name: ToolCallPresentation.displayName(raw), icon: ToolCallPresentation.icon(for: raw),
                                 count: tools.count)
    }

    /// 구조화되지 않은 옛 도구 줄: 첫 줄 앞부분.
    private static func legacyName(_ content: String) -> String {
        let line = content.split(separator: "\n").first.map(String.init) ?? content
        return String(line.trimmingCharacters(in: .whitespaces).prefix(24))
    }
}

enum VoiceCallFormat {
    /// 통화 시간: `0:42`, `12:05`, 한 시간 넘으면 `1:02:03`.
    static func elapsed(_ seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60, r = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, r) : String(format: "%d:%02d", m, r)
    }

    /// 글로 보기 띠: `통화 중 0:42`.
    static func banner(_ seconds: Int) -> String { "통화 중 \(elapsed(seconds))" }
}

/// 맞장구(`응`, `네네.`, `오케이`): 답하는 중에 들어오면 보내지도, 턴을 멈추지도 않는다.
enum VoiceCallFiller {
    static let words = ["응", "어", "네", "예", "음", "아", "그래", "그렇지", "맞아", "오케이", "ok", "okay"]

    /// 문장부호·띄어쓰기를 빼고 나눈 조각이 모두 맞장구 말(되풀이·섞임 포함, `응응`, `아 네`)로만 이루어졌다.
    static func isFiller(_ text: String) -> Bool {
        let tokens = text.lowercased().components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        return !tokens.isEmpty && tokens.allSatisfy(isFillerRun)
    }

    /// 조각을 맞장구 말을 이어 붙인 것으로 끝까지 나눌 수 있나.
    private static func isFillerRun(_ token: String) -> Bool {
        let chars = Array(token)
        var reachable = [Bool](repeating: false, count: chars.count + 1)
        reachable[0] = true
        for i in chars.indices where reachable[i] {
            for word in words.map(Array.init) where i + word.count <= chars.count && Array(chars[i..<(i + word.count)]) == word {
                reachable[i + word.count] = true
            }
        }
        return reachable[chars.count]
    }
}

@Observable @MainActor
final class VoiceCallSession {
    /// 답이 이만큼 아무 진전이 없으면 `응답 없음`을 읽고 듣기로 간다(Review Focus 3).
    static let answerTimeout: TimeInterval = 90
    /// 끝 신호가 확실하지 않을 때(끝난 답만 있고 typing.stopped 없음, 또는 typing.stopped만 있고 답 행 없음) 기다리는 시간.
    /// 코어의 입력 중 틱 간격(약 2초)보다 길어 그 사이 틱이 오면 턴이 이어진다고 알아본다.
    static let answerSettleDelay: TimeInterval = 2.5
    /// typing.stopped 뒤 끝난 답이 마지막이거나 멈춤 줄이 왔을 때: 확실한 끝이라 짧게만 기다린다.
    static let stopSettleDelay: TimeInterval = 0.5
    /// 끼어든 뒤 말 끝 판단 시간에 이만큼 더 기다려도 말(맞장구 말고)이 없으면 끊긴 문장부터 이어 읽는다.
    static let bargeInResumeGrace: TimeInterval = 1.0
    /// 새 말 앞의 멈추기를 이만큼만 기다리고 보낸다(멈추는 중이면 플러그인이 새 말을 대기열에 넣어 멈춘 뒤에 넘긴다).
    static let stopWaitCap: Duration = .seconds(3)
    /// 보낸 직후 이 시간 안의 입력 중 틱은 새 턴의 기척으로 보지 않는다(멈춘 턴의 늦은 틱일 수 있다).
    static let staleTickWindow: TimeInterval = 0.5
    static let sendFailedPhrase = "통화 중 전송 실패"
    static let noAnswerPhrase = "응답 없음"

    enum Stage: Equatable {
        /// 시작 전.
        case idle
        /// 권한·오디오를 여는 중.
        case starting
        case listening
        /// 보내는 중(POST).
        case sending
        /// 답을 기다리거나 받아 읽는 중.
        case answering
        /// 답이 끝나 남은 문장을 다 읽기를 기다린다(finishSpeech를 한 번 불렀다).
        case finishing
        /// 정해진 문구(`통화 중 전송 실패`·`응답 없음`)를 읽는 중.
        case notice
        case ended
    }

    enum EndReason: Equatable {
        case user
        case interrupted(VoiceCallInterruption)
        case failed(VoiceCallStartFailure)
    }

    let callId: String
    let request: VoiceCallStart
    let engine: VoiceCallEngine
    /// 통화하는 대화. 새 대화면 첫 말이 대화를 만든 뒤 정해진다.
    private(set) var chatId: String?
    private(set) var stage: Stage = .idle {
        didSet { if stage != oldValue { engine.setThinking(Self.waits(stage)) } }
    }
    private(set) var endReason: EndReason?
    /// 확인 중 자막 위 도구 한 줄.
    private(set) var toolLine: VoiceCallToolLine?
    /// 마지막으로 보낸 말(확인 중 자막에 따옴표로 보인다).
    private(set) var lastUtterance: String?
    /// 오디오가 열린 시각(clock). 통화 시간은 여기서 잰다.
    private(set) var startedAt: TimeInterval?
    private(set) var endedAt: TimeInterval?
    /// 끝났을 때(사용자·중단). 시작 실패는 화면이 안내를 닫은 뒤에 닫으므로 부르지 않는다.
    @ObservationIgnored var onEnded: (() -> Void)?

    @ObservationIgnored private let store: ChatStore
    @ObservationIgnored private let clock: VoiceCallClock
    @ObservationIgnored private let deniedPermission: () -> VoiceCallStartFailure
    /// 지금 따라가는 턴: 보낸 내 메시지 id와 그 뒤 답변 중 엔진에 넘긴 글자 수.
    @ObservationIgnored private var turn: Turn?
    /// 보내는 동안 들어온 다음 말. 보내기가 끝나면 이어서 보낸다(새 대화가 두 개 생기지 않게).
    @ObservationIgnored private var heldUtterance: String?
    /// 이 통화가 마지막으로 보낸 내 메시지 id. 서버에서 그 턴이 아직 도는지 볼 때 쓴다(통화가 시작하지 않은 턴은 멈추지 않는다).
    @ObservationIgnored private var lastSentId: String?
    /// 끼어들기로 끊은 답(그때의 단계와 턴). 다음 말이 맞장구면 이어 읽고, 아니면 버린다.
    @ObservationIgnored private var pausedAnswer: (stage: Stage, turn: Turn?)?
    @ObservationIgnored private var timeoutTimer: VoiceCallTimer?
    @ObservationIgnored private var settleTimer: VoiceCallTimer?
    /// 끼어든 뒤 말이 없으면 이어 읽는 타이머.
    @ObservationIgnored private var resumeTimer: VoiceCallTimer?
    @ObservationIgnored private var settleWait: TimeInterval = 0
    @ObservationIgnored private var startMarker: Task<Void, Never>?
    @ObservationIgnored private var endMarker: Task<Void, Never>?
    /// 새 대화에서 첫 말을 보내는 중에 끝났다: 대화가 생기면 시작·끝 표시를 함께 남긴다.
    @ObservationIgnored private var endMarkerAwaitingChat = false

    private struct Turn {
        let messageId: String
        /// 답 id → 엔진에 넘긴 글(앞부분이 같을 때만 뒤를 이어 넘긴다).
        var forwarded: [String: String] = [:]
        /// 앞부분이 고쳐져 더 읽지 않는 답.
        var diverged: Set<String> = []
        var flushed: Set<String> = []
        var toolState: [String] = []
        /// 마지막 진전(글·도구·입력 중 틱) 뒤에 typing.stopped가 왔다.
        var typingStopped = false
        /// 앞 턴을 멈추고 보낸 말: 멈춘 턴의 늦은 typing.stopped를 이 턴의 끝으로 보지 않는다.
        var followsStop = false
        /// 내 메시지가 넘어간 뒤 입력 중 틱을 받았다(이 턴이 시작됐다는 기척).
        var sawTyping = false
        /// 보내기가 끝난 시각(clock).
        var sentAt: TimeInterval = 0
    }

    init(request: VoiceCallStart, store: ChatStore, engine: VoiceCallEngine, clock: VoiceCallClock,
         callId: String = UUID().uuidString,
         deniedPermission: @escaping () -> VoiceCallStartFailure = VoiceCallStartFailure.deniedPermission) {
        self.request = request
        self.store = store
        self.engine = engine
        self.clock = clock
        self.callId = callId
        self.deniedPermission = deniedPermission
        chatId = request.chatId
    }

    // MARK: 화면이 읽는 값

    /// 답을 기다리는 단계(보내는 중·답을 받거나 읽는 중·끝난 답의 남은 문장): 소리가 없으면 생각 중 소리가 난다.
    static func waits(_ stage: Stage) -> Bool { stage == .sending || stage == .answering || stage == .finishing }

    /// 답·안내는 소리가 실제로 나기 시작해야 `말하는 중`이다(서버 음성을 받는 동안은 `확인 중`).
    var phase: VoiceCallPhase {
        switch stage {
        case .idle, .starting: .idle
        case .listening: .listening
        case .sending: .sending
        case .answering, .finishing, .notice: engine.voicedSentence != nil ? .speaking : .thinking
        case .ended: .ended
        }
    }

    /// 통화가 열려 있다(시작 중 포함). 글로 보기 띠는 이때만 보인다.
    var isActive: Bool { stage != .idle && stage != .ended }

    var isMuted: Bool { engine.isMuted }

    var failure: VoiceCallStartFailure? {
        if case .failed(let f) = endReason { return f }
        return nil
    }

    /// 자막: 듣는 중에는 내 말(실시간), 말하는 중에는 소리가 나는 문장(소리와 함께 문장마다 바뀐다), 확인 중에는 덧붙이는 말이나 보낸 말.
    var caption: String? {
        func nonEmpty(_ s: String?) -> String? { s.flatMap { $0.isEmpty ? nil : $0 } }
        switch phase {
        case .listening: return nonEmpty(engine.transcript)
        case .speaking: return nonEmpty(engine.voicedSentence) ?? nonEmpty(engine.transcript)
        case .sending, .thinking: return nonEmpty(engine.transcript) ?? lastUtterance.map { "“\($0)”" }
        case .idle, .ended: return nil
        }
    }

    /// 통화 시간(초). 끝났으면 끝난 시각에서 멈춘다.
    var elapsedSeconds: Int {
        guard let startedAt else { return 0 }
        return max(0, Int(((endedAt ?? clock.now) - startedAt).rounded(.down)))
    }

    // MARK: 시작·끝

    /// 권한 → 오디오 → `call start`(대화가 있으면 바로) → 듣기. 실패하면 endReason에 이유를 남기고 끝난다.
    func begin() async {
        guard stage == .idle else { return }
        stage = .starting
        engine.onEvent = { [weak self] in self?.handle($0) }
        do {
            try await engine.start()
        } catch DictationError.permissionDenied {
            fail(deniedPermission())
            return
        } catch {
            fail(.startFailed)
            return
        }
        // 권한을 묻는 동안 끝내기를 눌렀으면 그대로 끝난 상태다.
        guard stage == .starting else { engine.stop(); return }
        // 엔진은 다시 들어온 시작이나 권한 창 중의 멈춤이면 던지지 않고 돌아온다(M7): 실제로 열렸는지 본다.
        guard engine.isRunning else { fail(.startFailed); return }
        startedAt = clock.now
        store.onChatChange = { [weak self] change in self?.chatChanged(change) }
        if let chatId { postStartMarker(chatId) }
        stage = .listening
    }

    /// 끝내기: 마이크·스피커를 바로 멈추고 `call end`(시간 포함)를 남긴다.
    func end() {
        guard stage != .ended else { return }
        engine.stop()
        finish(.user)
    }

    func toggleMute() { engine.setMuted(!engine.isMuted) }

    /// 남긴 표시 요청이 모두 끝날 때까지 기다린다(앱이 백그라운드로 갈 때 끝 표시를 마저 보내려고).
    func waitForMarkers() async {
        await startMarker?.value
        await endMarker?.value
    }

    private func fail(_ failure: VoiceCallStartFailure) {
        engine.stop()
        cancelTimers()
        endReason = .failed(failure)
        stage = .ended
    }

    private func finish(_ reason: EndReason) {
        guard stage != .ended else { return }
        let wasStarted = startedAt != nil
        stage = .ended
        endReason = reason
        endedAt = clock.now
        cancelTimers()
        turn = nil
        heldUtterance = nil
        pausedAnswer = nil
        store.onChatChange = nil
        if wasStarted {
            if let chatId { postEndMarker(chatId) } else { endMarkerAwaitingChat = true }
        }
        onEnded?()
    }

    private var durationSeconds: Int {
        guard let startedAt else { return 0 }
        return max(0, Int(((endedAt ?? clock.now) - startedAt).rounded()))
    }

    private func postStartMarker(_ chatId: String) {
        guard startMarker == nil else { return }
        let store = store, callId = callId
        startMarker = Task { _ = await store.postCallMarker(chatId: chatId, event: "start", callId: callId) }
    }

    /// 시작 표시가 끝난 뒤에 보내 대화에 시작 → 끝 순서로 남는다. 한 통화에 한 번만.
    private func postEndMarker(_ chatId: String) {
        guard endMarker == nil else { return }
        let store = store, callId = callId, duration = durationSeconds, start = startMarker
        endMarker = Task {
            await start?.value
            _ = await store.postCallMarker(chatId: chatId, event: "end", callId: callId, durationS: duration)
        }
    }

    // MARK: 엔진 이벤트

    private func handle(_ event: VoiceCallAudioEvent) {
        switch event {
        case .partial:
            break  // 자막은 engine.transcript를 바로 읽는다.
        case .utterance(let text):
            utter(text)
        case .bargeIn:
            // 엔진이 읽기를 끊고 이미 새로 듣고 있다. 읽기만 멈추고 서버의 턴은 그대로 둔다(소음이 긴 작업을 끊지 않게).
            // 남은 답은 화면에만 남는다. 다음 말이 맞장구면 이어 읽고, 다른 말이면 그때 턴을 멈추고 보낸다.
            // 말 끝 판단 시간 + bargeInResumeGrace 안에 말이 끝나지 않으면(소음·맞장구) 이어 읽는다.
            guard stage == .answering || stage == .finishing || stage == .notice else { return }
            pausedAnswer = stage == .notice ? nil : (stage, turn)
            abandonAnswer(stopSpeech: false)
            stage = .listening
            if pausedAnswer != nil { armResume() }
        case .speakingFinished:
            // 끊었거나 버린 답의 늦은 끝 알림은 무시한다.
            guard stage == .finishing || stage == .notice else { return }
            toListening()
        case .interrupted(let reason):
            finish(.interrupted(reason))  // 엔진은 이미 정리했다.
        }
    }

    private func utter(_ text: String) {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        switch stage {
        case .idle, .starting, .ended:
            return
        case .listening, .sending, .answering, .finishing, .notice:
            break
        }
        // 답하는 중(보내는 중 포함)의 맞장구는 없던 말로 친다: 보내지도 턴을 멈추지도 않고, 끼어들기로 끊긴 읽기는 이어 간다.
        // 보내는 중의 맞장구를 붙여 두면 그 말이 따로 보내져, 통화가 진짜 질문의 답 대신 맞장구의 턴을 따라간다.
        if VoiceCallFiller.isFiller(text), stage == .sending || isAnswerInProgress {
            if stage == .listening { resumePausedAnswer() }
            return
        }
        if stage == .sending {
            // 앞 말이 아직 가는 중: 붙여 두었다가 그 뒤에 보낸다(새 대화가 두 번 생기지 않게).
            heldUtterance = [heldUtterance, text].compactMap { $0 }.joined(separator: " ")
            return
        }
        // 앞 턴이 서버에서 아직 돌면 먼저 멈춘 뒤 보낸다(새 말이 그 턴 뒤 대기열에서 기다리지 않게).
        let stopFirst = shouldStopTurn
        // 답을 받거나 읽는 중에 새로 말했다: 읽기를 멈추고 남은 답은 읽지 않는다(화면에는 남는다).
        if stage != .listening { abandonAnswer(stopSpeech: true) }
        pausedAnswer = nil
        resumeTimer?.cancel()
        resumeTimer = nil
        send(text, stoppingTurn: stopFirst)
    }

    /// Hermes가 답하는 중: 답을 받거나 읽는 중, 끼어들기로 읽기만 멈춘 답, 또는 이 통화의 턴이 서버에서 아직 돈다.
    private var isAnswerInProgress: Bool {
        stage == .answering || stage == .finishing || pausedAnswer != nil || lastTurnRunning
    }

    /// 새 말을 보내기 전에 앞 턴을 멈출까: 답을 기다리는 중이거나(끼어들기로 읽기만 멈춘 경우 포함), 그 턴이 서버에서 아직 돈다.
    /// 내 메시지가 아직 대기열에 있으면 도는 턴은 내 것이 아니라 멈추지 않는다.
    private var shouldStopTurn: Bool {
        guard let mine = lastSentMessage(), !mine.isQueued, !mine.needsRetry else { return false }
        return stage == .answering || pausedAnswer?.stage == .answering || lastTurnRunning
    }

    /// 이 통화가 마지막으로 보낸 턴이 서버에서 아직 돈다: 입력 중 표시, 도는 도구, 스트리밍 중인 마지막 답.
    /// 그 뒤 `답변 중단됨` 줄이 왔으면 끝났고, 오래 갱신이 없는 스트리밍 행(끊긴 스트림)은 세지 않는다(ChatStore.isAnswering과 같은 규칙).
    private var lastTurnRunning: Bool {
        guard let chatId, let list = store.messages[chatId], let id = lastSentId,
              let index = list.firstIndex(where: { $0.id == id }), !list[index].isQueued, !list[index].needsRetry
        else { return false }
        let after = list[(index + 1)...]
        if after.contains(where: \.isStopLine) { return false }
        if store.typingChatIds.contains(chatId) { return true }
        if after.contains(where: { $0.tool?.status == "running" }) { return true }
        guard let last = after.last(where: { $0.role == .assistant }), last.status == .streaming else { return false }
        return Date(serverTimestamp: last.updatedAt).map { Date.now.timeIntervalSince($0) < ChatStore.answeringMaxAge } ?? false
    }

    private func lastSentMessage() -> ChatMessage? {
        guard let chatId, let id = lastSentId else { return nil }
        return store.messages[chatId]?.first { $0.id == id }
    }

    /// 끼어들기로 끊은 답을 이어 간다: 엔진이 끊긴 문장부터 다시 읽고, 받는 중이던 답은 다시 따라간다.
    private func resumePausedAnswer() {
        resumeTimer?.cancel()
        resumeTimer = nil
        guard let paused = pausedAnswer else { return }
        pausedAnswer = nil
        switch paused.stage {
        case .answering:
            guard let pausedTurn = paused.turn else { return }
            turn = pausedTurn
            stage = .answering
            _ = engine.resumeSpeech()  // 이어 읽지 못해도 이 뒤에 오는 글은 읽는다
            armTimeout()
            // 멈춘 동안 온 글은 그동안 받은 typing.stopped보다 먼저 온 것이다(멈춘 동안 행이 오면 이미 지웠다).
            scan(keepingTypingStopped: true)
        case .finishing:
            // 끝 신호까지 받은 답: 남은 꼬리를 다 읽으면 `.speakingFinished`로 듣기에 돌아온다.
            stage = .finishing
            if !engine.resumeSpeech(), stage == .finishing { stage = .listening }
        default:
            break
        }
    }

    private func armResume() {
        resumeTimer?.cancel()
        resumeTimer = clock.schedule(after: engine.endpointDelay + Self.bargeInResumeGrace) { [weak self] in
            self?.resumeIfStillSilent()
        }
    }

    /// 끼어든 뒤 기다림이 끝났다: 아직 말하는 중이면(받아쓰는 글이 있음) 그 말이 끝나길 더 기다리고, 아니면 이어 읽는다.
    private func resumeIfStillSilent() {
        resumeTimer = nil
        guard stage == .listening, pausedAnswer != nil else { return }
        if !engine.transcript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            armResume()
            return
        }
        resumePausedAnswer()
    }

    // MARK: 보내기

    private func send(_ text: String, stoppingTurn: Bool = false) {
        stage = .sending
        // 이미 보내는 중이었으면(덧붙인 말) 단계가 그대로라 didSet이 다시 알리지 않는다. 끼어들기로 꺼진 생각 중 소리를 다시 켠다.
        engine.setThinking(true)
        lastUtterance = text
        toolLine = nil
        let stopChat = stoppingTurn ? chatId : nil
        Task { await deliver(text, stoppingFirst: stopChat) }
    }

    /// stoppingFirst: 이 대화의 도는 턴을 먼저 멈춘다(`답변 중단됨` 줄이 남는다). 멈추기가 끝난 뒤에 보내므로 새 말은
    /// 멈춘 턴 뒤에 놓이고, 코어가 아직 세션을 붙잡고 있으면 플러그인 대기열에 들어갔다가 풀리는 대로 한 번 넘어간다.
    /// 멈추기가 실패해도 보낸다(그 턴 뒤 대기열에서 기다린다).
    /// 멈추기는 stopWaitCap까지만 기다린다. 그 사이 통화가 끝났으면 보내지 않는다(아무도 듣지 않을 턴을 만들지 않게).
    private func deliver(_ text: String, stoppingFirst stopChat: String?) async {
        if let stopChat {
            let store = store, cap = Self.stopWaitCap
            let stopping = Task { _ = await store.stop(stopChat, report: false) }
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await stopping.value }
                group.addTask { try? await Task.sleep(for: cap) }
                await group.next()
                group.cancelAll()  // 기다림만 끝낸다: 멈추기 요청은 끝까지 간다
            }
            guard stage == .sending else { return }
        }
        let outcome = await store.send(text: text, in: chatId, profile: chatId == nil ? request.profile : nil,
                                       via: ChatMessage.voiceVia)
        await resolve(outcome, followsStop: stopChat != nil)
    }

    /// 통화 중의 질문(어느 대화로 이을지·어느 프로필로 보낼지)은 묻지 않고 기본값으로 답한다:
    /// 주제 질문은 새 대화, 프로필 질문은 기본 프로필.
    private func resolve(_ outcome: SendOutcome, followsStop: Bool) async {
        switch outcome {
        case let .ask(_, localId):
            await resolve(store.confirmRoute(localId, continueIn: nil), followsStop: followsStop)
        case let .askProfile(names, localId):
            let pick = names.contains("default") ? "default" : (names.last ?? "default")
            await resolve(store.confirmProfile(localId, profile: pick), followsStop: followsStop)
        case let .sent(newChatId, messageId, _, _):
            adoptChat(newChatId)
            lastSentId = messageId
            guard stage == .sending else { return }
            if let held = takeHeld() {
                // 보내는 동안 이어 한 말: 방금 시작된 턴을 멈추고 보낸다(요구 1과 같은 규칙). 방금 보낸 말이 대기열에 있으면
                // 도는 턴은 내 것이 아니라 멈추지 않는다. 이미 간 POST에는 합칠 수 없어 따로 보낸다(보내기는 한 번씩).
                let mine = lastSentMessage()
                send(held, stoppingTurn: mine.map { !$0.isQueued && !$0.needsRetry } ?? false)
                return
            }
            turn = Turn(messageId: messageId, followsStop: followsStop, sentAt: clock.now)
            stage = .answering
            armTimeout()
            scan()
        case .failed, .secretUnavailable, .settingsRejected:  // 통화는 시크릿·모델 설정으로 보내지 않는다
            guard stage == .sending else { return }
            if let held = takeHeld() { send(held); return }
            speakNotice(Self.sendFailedPhrase)
        }
    }

    private func takeHeld() -> String? {
        defer { heldUtterance = nil }
        return heldUtterance
    }

    /// 새 대화의 첫 말이 대화를 만들었다: 이제 그 대화로 보내고, 시작 표시를 붙인다(끝났으면 끝 표시도).
    private func adoptChat(_ newChatId: String) {
        guard chatId == nil else { return }
        chatId = newChatId
        guard startedAt != nil else { return }
        postStartMarker(newChatId)
        if endMarkerAwaitingChat {
            endMarkerAwaitingChat = false
            postEndMarker(newChatId)
        }
    }

    // MARK: 답 따라가기

    /// 스토어 변화: 메시지면 다시 훑고, 입력 중 틱은 턴이 이어진다는 뜻이며, `typing.stopped`는 턴 끝 신호다.
    /// 알림은 스토어 상태가 바뀐 뒤에 오므로(입력 중 표시를 끈 뒤 포함) 훑을 때 늘 지금 상태를 본다.
    private func chatChanged(_ change: ChatChange) {
        if stage == .answering, var current = turn {
            guard note(change, on: &current, paused: false) else { return }
            turn = current
            scan()
        } else if stage == .listening, let paused = pausedAnswer, paused.stage == .answering, var current = paused.turn {
            // 끼어들기로 읽기만 멈춘 동안에도 끝 신호는 챙긴다(이어 읽은 뒤 턴 끝을 놓치지 않게). 글은 이어 읽을 때 훑는다.
            guard note(change, on: &current, paused: true) else { return }
            pausedAnswer = (paused.stage, current)
        }
    }

    /// 이 대화의 변화면 입력 중 신호를 턴에 적고 true(훑을 일). paused: 읽기만 멈춘 턴이라 훑지 않으므로 여기서 진전을 적는다.
    private func note(_ change: ChatChange, on current: inout Turn, paused: Bool) -> Bool {
        switch change {
        case .message(let m):
            guard m.chatId == chatId else { return false }
            // 새 글·도구가 왔으면 앞서 온 typing.stopped는 턴 중간의 것이었다(멈추지 않은 턴은 scan이 판단한다).
            if paused, m.role == .assistant || m.role == .tool { current.typingStopped = false }
            return true
        case let .typing(changedChat, active):
            guard changedChat == chatId else { return false }
            if active {
                current.typingStopped = false
                if message(current.messageId)?.isQueued == false, clock.now - current.sentAt >= Self.staleTickWindow {
                    current.sawTyping = true
                }
            }
            return true
        case .typingStopped(let changedChat):
            // 내 말이 아직 대기열에 있으면 앞 턴의 끝이다.
            guard changedChat == chatId, let (mine, after) = rows(after: current.messageId), !mine.isQueued else { return false }
            // 앞 턴을 멈추고 보냈는데 이 턴은 아직 아무 기척(입력 중 틱·답·도구)이 없다: 멈춘 턴의 늦은 끝 신호다.
            if current.followsStop, !current.sawTyping,
               !after.contains(where: { $0.role == .assistant || $0.role == .tool }) { return false }
            current.typingStopped = true
            return true
        }
    }

    private func message(_ id: String) -> ChatMessage? {
        guard let chatId else { return nil }
        return store.messages[chatId]?.first { $0.id == id }
    }

    /// 내 메시지 뒤의 이 턴 행(다음 확정된 내 메시지 앞까지). 내 메시지를 못 찾으면 nil.
    private func turnRows() -> (mine: ChatMessage, after: [ChatMessage])? {
        turn.flatMap { rows(after: $0.messageId) }
    }

    private func rows(after messageId: String) -> (mine: ChatMessage, after: [ChatMessage])? {
        guard let chatId else { return nil }
        let list = store.messages[chatId] ?? []
        guard let index = list.firstIndex(where: { $0.id == messageId }) else { return nil }
        let after = list[(index + 1)...].prefix { !($0.role == .user && !$0.isQueued) }
        return (list[index], Array(after))
    }

    /// 보낸 내 메시지 뒤의 답을 훑어 새 글만 읽기 큐로 넘기고, 도구 줄과 턴 끝을 판단한다.
    /// keepingTypingStopped: 이어 읽을 때 처음 훑는 경우(멈춘 동안 온 글은 그동안 받은 끝 신호보다 앞선 것).
    private func scan(keepingTypingStopped: Bool = false) {
        guard stage == .answering, var current = turn, let chatId, let (mine, after) = turnRows() else { return }
        // Hermes에 넘기지 못했다(전달 실패).
        if mine.needsRetry {
            abandonAnswer(stopSpeech: true)
            speakNotice(Self.sendFailedPhrase)
            return
        }
        // 앞 턴이 끝나길 기다리는 중이다: 그 사이의 답은 앞 턴 것이다.
        guard !mine.isQueued else { return }
        var progressed = false
        for m in after where m.role == .assistant {
            // 오래 스트리밍한 답은 게이트웨이가 전체 글을 새 행으로 다시 보낸다(fresh final, 옛 행은 남는다).
            // 이미 읽은 앞 행의 글로 시작하는 새 행은 그 뒤부터만 읽고, 옛 행은 더 읽지 않는다.
            if current.forwarded[m.id] == nil,
               let earlier = current.forwarded
                   .filter({ $0.key != m.id && !$0.value.isEmpty && !current.diverged.contains($0.key) && m.content.hasPrefix($0.value) })
                   .max(by: { $0.value.count < $1.value.count }) {
                current.forwarded[m.id] = earlier.value
                current.diverged.insert(earlier.key)
            }
            let sent = current.forwarded[m.id] ?? ""
            if !current.diverged.contains(m.id), m.content != sent {
                if m.content.hasPrefix(sent) {
                    engine.enqueueSpeech(String(m.content.dropFirst(sent.count)))
                    current.forwarded[m.id] = m.content
                    progressed = true
                } else {
                    // 앞부분이 고쳐졌다: 어디부터 읽을지 알 수 없어 이 답은 더 읽지 않는다(화면에는 그대로).
                    current.diverged.insert(m.id)
                }
            }
            // 끝난 답(또는 typing.stopped 뒤의 답)의 꼬리를 바로 읽게 줄을 끝낸다.
            if m.status != .streaming || current.typingStopped, !current.flushed.contains(m.id) {
                if !(current.forwarded[m.id] ?? "").isEmpty { engine.enqueueSpeech("\n") }
                current.flushed.insert(m.id)
            }
        }
        let tools = after.filter { $0.role == .tool }
        // 도구가 새로 생기거나 상태가 바뀌어도 진전이다(오래 도는 도구가 90초 제한에 걸리지 않게).
        let toolState = tools.map { "\($0.id):\($0.tool?.status ?? "")" }
        if toolState != current.toolState { progressed = true }
        current.toolState = toolState
        // 새 글·도구가 왔으면 앞서 온 typing.stopped는 턴 중간의 것이었다.
        if progressed, !keepingTypingStopped { current.typingStopped = false }
        toolLine = VoiceCallToolLine.make(tools)
        turn = current
        if progressed { armTimeout() }
        let wait = Self.turnEndWait(after, typing: store.typingChatIds.contains(chatId), typingStopped: current.typingStopped)
        if let wait {
            if progressed || settleTimer == nil || wait < settleWait { scheduleSettle(wait) }
        } else {
            settleTimer?.cancel()
            settleTimer = nil
        }
    }

    /// 턴이 끝난 모양이면 끝으로 보기 전 기다릴 시간, 아직이면 nil.
    /// - 멈춤 줄이 왔거나, typing.stopped 뒤 마지막 행이 끝난 답이면 확실한 끝: 짧게(stopSettleDelay) 기다린다.
    /// - typing.stopped는 왔지만 답 행이 없거나(도구만 쓴 턴) 아직 끝 표시 전이면, 또는 끝 신호 없이 마지막 답이 끝났으면
    ///   입력 중 틱 간격(약 2초)보다 길게(answerSettleDelay) 기다린다. 그 사이 틱·도구·글이 오면 다시 잰다.
    /// 도는 도구나 입력 중 표시가 있으면 끝나지 않았다.
    static func turnEndWait(_ after: [ChatMessage], typing: Bool, typingStopped: Bool) -> TimeInterval? {
        if after.contains(where: \.isStopLine) { return stopSettleDelay }
        if typing || after.contains(where: { $0.tool?.status == "running" }) { return nil }
        let last = after.last { $0.role == .assistant || $0.role == .tool }
        let finishedAnswerLast = last?.role == .assistant && last?.status != .streaming
        if typingStopped { return finishedAnswerLast ? stopSettleDelay : answerSettleDelay }
        return finishedAnswerLast ? answerSettleDelay : nil
    }

    private func scheduleSettle(_ wait: TimeInterval) {
        settleTimer?.cancel()
        settleWait = wait
        settleTimer = clock.schedule(after: wait) { [weak self] in self?.settled() }
    }

    /// 기다림이 끝났다: 아직 끝난 모양이면 끝내고, 아니면 다시 잰다(변화 알림이 다시 걸기 전까지 놓치지 않게).
    private func settled() {
        settleTimer = nil
        guard stage == .answering, let current = turn, let chatId, let (_, after) = turnRows() else { return }
        if Self.turnEndWait(after, typing: store.typingChatIds.contains(chatId), typingStopped: current.typingStopped) != nil {
            finishAnswer()
        } else {
            scheduleSettle(Self.answerSettleDelay)
        }
    }

    /// 답이 끝났다: 남은 꼬리를 읽고 다 읽으면 `.speakingFinished`(읽을 게 없으면 바로) → 듣기.
    private func finishAnswer() {
        timeoutTimer?.cancel()
        timeoutTimer = nil
        turn = nil
        stage = .finishing
        engine.finishSpeech()  // 답마다 한 번(M8).
    }

    private func armTimeout() {
        timeoutTimer?.cancel()
        timeoutTimer = clock.schedule(after: Self.answerTimeout) { [weak self] in self?.timedOut() }
    }

    /// 90초 동안 답에 진전이 없다. 입력 중 표시가 살아 있거나 지금 소리가 나는 중이면 더 기다린다.
    /// isSpeaking(읽기 차례가 열림)이 아니라 실제 재생으로 본다: 받은 문장을 다 읽고 스트림이 멈췄으면 끝낸다.
    private func timedOut() {
        timeoutTimer = nil
        guard stage == .answering else { return }
        if engine.isPlayingSpeech || chatId.map({ store.typingChatIds.contains($0) }) == true {
            armTimeout()
            return
        }
        abandonAnswer(stopSpeech: true)
        speakNotice(Self.noAnswerPhrase)
    }

    /// 지금 답을 더는 읽지 않는다(화면에는 그대로 남는다).
    private func abandonAnswer(stopSpeech: Bool) {
        if stopSpeech { engine.stopSpeaking() }
        cancelTimers()
        turn = nil
        toolLine = nil
    }

    private func speakNotice(_ phrase: String) {
        engine.stopSpeaking()
        cancelTimers()
        turn = nil
        toolLine = nil
        stage = .notice
        engine.enqueueSpeech(phrase)
        engine.finishSpeech()
    }

    private func toListening() {
        cancelTimers()
        turn = nil
        toolLine = nil
        stage = .listening
    }

    private func cancelTimers() {
        timeoutTimer?.cancel()
        timeoutTimer = nil
        settleTimer?.cancel()
        settleTimer = nil
        resumeTimer?.cancel()
        resumeTimer = nil
    }
}

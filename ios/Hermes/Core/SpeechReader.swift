// 구현 목적: 답변을 기기 안 음성 합성으로 소리 내어 읽는다(D4). 한 번에 하나만 읽고, 새로 시작하면 앞의 것을 멈춘다.
// 설계: 합성기는 프로토콜 뒤에 둔다(테스트는 가짜). 읽는 글은 MarkdownPlain.spoken(기호·코드 블록 제외).
// 결정: 읽는 문장 강조는 하지 않는다. 읽는 글(기호 제거본)과 화면 글(마크다운 렌더)의 위치가 달라 cheap하게 대응시킬 수 없다.
//       그래서 willSpeak 범위는 속도를 바꿀 때 이어 읽을 위치로만 쓴다. currentRange는 그 범위(읽는 글 기준).
//       서버 음성(server-tts): 앱의 합성기는 ServerSpeechSynthesizer(문장마다 서버 소리를 AVAudioPlayer로, 안 되면 그 문장만
//       SystemSpeechSynthesizer)다. 서버 소리의 범위는 문장 단위다. 두 재생이 한 오디오 세션을 나눠 쓰므로, 서버 소리가 세션을 쥐고 있는
//       동안 SystemSpeechSynthesizer는 미뤄 둔 세션 끄기를 하지 않는다(keepsSession).
import AVFoundation
import Foundation
import Observation

@MainActor
protocol SpeechSynthesizing: AnyObject {
    /// 합성기가 가진 목소리 언어 코드(예: "ko-KR").
    var voiceLanguages: [String] { get }
    /// 읽기 시작. 끝나거나(finished) 다른 읽기로 바뀌어 끊기는 것은 구분해 알린다: 끊긴 것은 알리지 않는다.
    func speak(_ text: String, language: String?, rate: Float,
               onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void)
    func pause()
    func resume()
    /// 즉시 멈춘다. 이 호출로 끊긴 읽기의 onFinish는 불리지 않는다.
    func stop()
    /// speak와 같고, 시스템이 끊은 읽기(전화·Siri·알람)는 끝(onFinish)이 아니라 onInterrupted로 알린다.
    /// 기본 구현은 끊김도 onFinish로 알린다(SpeechReader가 직접 쓰는 합성기는 끊김도 끝으로 본다).
    func speak(_ text: String, language: String?, rate: Float, onRange: @escaping (NSRange) -> Void,
               onFinish: @escaping () -> Void, onInterrupted: @escaping () -> Void)
}

extension SpeechSynthesizing {
    func speak(_ text: String, language: String?, rate: Float, onRange: @escaping (NSRange) -> Void,
               onFinish: @escaping () -> Void, onInterrupted: @escaping () -> Void) {
        speak(text, language: language, rate: rate, onRange: onRange, onFinish: onFinish)
    }
}

@MainActor @Observable
final class SpeechReader {
    enum State: Equatable {
        case idle
        case reading(String)
        case paused(String)
    }

    static let rates: [Double] = [0.8, 1.0, 1.25, 1.5]

    private(set) var state: State = .idle
    private(set) var currentRange: NSRange?
    var rate: Double = 1.0

    @ObservationIgnored private let synthesizer: SpeechSynthesizing
    @ObservationIgnored private var spokenText = ""
    /// 지금 합성기에 넘긴 글이 spokenText의 어디에서 시작하는지(속도를 바꿔 이어 읽을 때 0이 아니다).
    @ObservationIgnored private var baseOffset = 0
    @ObservationIgnored private var session = 0
    /// 일시정지 중에 속도를 바꾸면 합성기는 이미 멈춰 있다: 다시 누를 때 baseOffset부터 새로 읽는다.
    @ObservationIgnored private var needsRestart = false

    init(synthesizer: SpeechSynthesizing) {
        self.synthesizer = synthesizer
    }

    /// 읽을 글이 비어 있으면(코드 블록만 있는 답 등) 아무것도 하지 않는다.
    func read(_ markdown: String, id: String) {
        let text = MarkdownPlain.spoken(markdown)
        stop()
        guard !text.isEmpty else { return }
        spokenText = text
        baseOffset = 0
        state = .reading(id)
        start(from: 0, id: id)
    }

    func pause() {
        guard case .reading(let id) = state else { return }
        synthesizer.pause()
        state = .paused(id)
    }

    func resume() {
        guard case .paused(let id) = state else { return }
        state = .reading(id)
        if needsRestart {
            needsRestart = false
            start(from: baseOffset, id: id)
        } else {
            synthesizer.resume()
        }
    }

    func stop() {
        session += 1
        synthesizer.stop()
        state = .idle
        currentRange = nil
        spokenText = ""
        baseOffset = 0
        needsRestart = false
    }

    /// 속도 칩: 0.8 → 1.0 → 1.25 → 1.5 → 0.8. 읽는 중이면 지금 위치부터 새 속도로 이어 읽는다.
    func cycleRate() {
        let index = Self.rates.firstIndex(of: rate) ?? 1
        rate = Self.rates[(index + 1) % Self.rates.count]
        let id: String
        switch state {
        case .idle: return
        case .reading(let value), .paused(let value): id = value
        }
        // currentRange는 이미 읽는 글 전체 기준이다(start가 offset을 더해 둔다).
        let offset = currentRange?.location ?? baseOffset
        session += 1
        synthesizer.stop()
        baseOffset = min(offset, (spokenText as NSString).length)
        currentRange = nil
        if case .paused = state {
            needsRestart = true
        } else {
            start(from: baseOffset, id: id)
        }
    }

    /// 1.0배 = 시스템 기본 속도. 배율을 곱해 합성기가 받는 범위로 자른다.
    nonisolated static func utteranceRate(factor: Double) -> Float {
        let value = Double(AVSpeechUtteranceDefaultSpeechRate) * factor
        return Float(min(max(value, Double(AVSpeechUtteranceMinimumSpeechRate)), Double(AVSpeechUtteranceMaximumSpeechRate)))
    }

    /// 한국어 목소리가 있으면 ko-KR, 없으면 nil(합성기 기본 목소리).
    nonisolated static func preferredLanguage(in languages: [String]) -> String? {
        languages.first { $0.replacingOccurrences(of: "_", with: "-").lowercased() == "ko-kr" }
            ?? languages.first { $0.lowercased().hasPrefix("ko") }
    }

    private func start(from offset: Int, id: String) {
        let text = (spokenText as NSString).substring(from: offset)
        let mine = session
        synthesizer.speak(text, language: Self.preferredLanguage(in: synthesizer.voiceLanguages),
                          rate: Self.utteranceRate(factor: rate),
                          onRange: { [weak self] range in
                              guard let self, self.session == mine else { return }
                              self.currentRange = NSRange(location: range.location + offset, length: range.length)
                          },
                          onFinish: { [weak self] in
                              guard let self, self.session == mine else { return }
                              self.state = .idle
                              self.currentRange = nil
                          })
    }
}

/// 실제 합성기. 끊긴 읽기의 didCancel은 알리지 않는다.
@MainActor
final class SystemSpeechSynthesizer: NSObject, SpeechSynthesizing, AVSpeechSynthesizerDelegate {
    private let synthesizer = AVSpeechSynthesizer()
    private var current: AVSpeechUtterance?
    private var onRange: ((NSRange) -> Void)?
    private var onFinish: (() -> Void)?
    /// 시스템이 끊은 읽기(didCancel, 우리가 stop()한 것 말고)를 따로 받을 곳. nil이면 onFinish로 알린다.
    private var onInterrupted: (() -> Void)?
    /// stop() 직후에는 합성기가 아직 소리를 내는 중이라 세션을 끄면 busy로 실패한다(다른 소리의 낮춤이 풀리지 않는다).
    /// 그래서 끄기를 미뤄 두고 didCancel/didFinish에서, 그것도 안 오면 잠시 뒤 한 번 더 끈다.
    private var pendingDeactivate = false
    private var fallback: Task<Void, Never>?
    /// 다른 재생(서버 소리)이 같은 세션을 쓰는 중이면 true: 그동안은 세션을 끄지 않는다.
    var keepsSession: () -> Bool = { false }

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    var voiceLanguages: [String] { AVSpeechSynthesisVoice.speechVoices().map(\.language) }

    func speak(_ text: String, language: String?, rate: Float,
               onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {
        start(text, language: language, rate: rate, onRange: onRange, onFinish: onFinish, onInterrupted: nil)
    }

    func speak(_ text: String, language: String?, rate: Float, onRange: @escaping (NSRange) -> Void,
               onFinish: @escaping () -> Void, onInterrupted: @escaping () -> Void) {
        start(text, language: language, rate: rate, onRange: onRange, onFinish: onFinish, onInterrupted: onInterrupted)
    }

    private func start(_ text: String, language: String?, rate: Float, onRange: @escaping (NSRange) -> Void,
                       onFinish: @escaping () -> Void, onInterrupted: (() -> Void)?) {
        let utterance = AVSpeechUtterance(string: text)
        if let language { utterance.voice = AVSpeechSynthesisVoice(language: language) }
        utterance.rate = rate
        cancelPendingDeactivate()
        activateAudio()
        current = utterance
        self.onRange = onRange
        self.onFinish = onFinish
        self.onInterrupted = onInterrupted
        synthesizer.speak(utterance)
    }

    func pause() { synthesizer.pauseSpeaking(at: .immediate) }
    func resume() { synthesizer.continueSpeaking() }

    func stop() {
        current = nil
        onRange = nil
        onFinish = nil
        onInterrupted = nil
        synthesizer.stopSpeaking(at: .immediate)
        deferDeactivate(tryNow: false)  // 바로 끄면 busy: didCancel이나 재시도에서 끈다
    }

    /// 소리 내어 읽는 동안만 재생 세션을 쓴다(무음 스위치에도 들리고 다른 소리는 낮춘다). 받아쓰기는 시작할 때 자기 세션을 다시 설정한다.
    private func activateAudio() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? session.setActive(true)
    }

    private func deferDeactivate(tryNow: Bool) {
        pendingDeactivate = true
        if tryNow { deactivateIfPending() }
        guard pendingDeactivate else { return }
        fallback?.cancel()
        fallback = Task { @MainActor [weak self] in
            // busy가 길어져도 다른 앱 소리가 계속 낮아진 채로 남지 않게 몇 번 더 시도한다.
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, let self, self.pendingDeactivate else { return }
                self.deactivateIfPending()
            }
        }
    }

    private func cancelPendingDeactivate() {
        pendingDeactivate = false
        fallback?.cancel()
        fallback = nil
    }

    /// 미뤄 둔 끄기. 그 사이 새 읽기가 시작됐거나(current) 받아쓰기가 세션을 가져갔으면(분류가 바뀜) 건드리지 않는다.
    private func deactivateIfPending() {
        let session = AVAudioSession.sharedInstance()
        guard Self.shouldDeactivate(pending: pendingDeactivate, reading: current != nil || keepsSession(),
                                    speaking: synthesizer.isSpeaking, category: session.category) else {
            if session.category != .playback { cancelPendingDeactivate() }
            return
        }
        do {
            try session.setActive(false, options: .notifyOthersOnDeactivation)
            cancelPendingDeactivate()
        } catch {
            // 아직 busy: 다음 delegate 알림이나 남은 재시도에 맡긴다.
        }
    }

    /// 미뤄 둔 세션 끄기를 지금 해도 되는지(순수 함수라 단위 테스트한다).
    nonisolated static func shouldDeactivate(pending: Bool, reading: Bool, speaking: Bool,
                                             category: AVAudioSession.Category) -> Bool {
        pending && !reading && !speaking && category == .playback
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange,
                                       utterance: AVSpeechUtterance) {
        Task { @MainActor in if utterance === current { onRange?(range) } }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor in ended(utterance, cancelled: false) }
    }

    /// 전화 등 시스템이 끊은 경우: 끝난 것으로 알려 막대가 사라지게 한다. 우리가 stop()으로 끊은 것은 current가 이미 nil이라
    /// 알리지 않고, 미뤄 둔 세션 끄기만 한다.
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor in ended(utterance, cancelled: true) }
    }

    private func ended(_ utterance: AVSpeechUtterance, cancelled: Bool) {
        if utterance === current {
            current = nil
            deferDeactivate(tryNow: true)
            let interrupted = cancelled ? onInterrupted : nil
            onInterrupted = nil
            if let interrupted { interrupted() } else { onFinish?() }
        } else if current == nil {
            deactivateIfPending()
        }
    }
}

/// 소리 내어 읽기의 서버 소리 재생(AVAudioPlayer). 통화에는 쓰지 않는다: 통화는 엔진 플레이어 노드로 튼다(에코 제거).
/// 세션은 SystemSpeechSynthesizer와 같게(.playback · .spokenAudio · 다른 소리 낮춤) 틀 때 켜고, stop()에서 끈다.
/// 문장 사이에는 끄지 않는다(다음 문장이 바로 이어지게): ServerSpeechSynthesizer가 읽기가 끝나면 stop()을 부른다.
@MainActor
final class SystemServerAudioPlayer: NSObject, ServerAudioPlaying, AVAudioPlayerDelegate {
    private var player: AVAudioPlayer?
    private var onFinish: ((ServerPlayOutcome) -> Void)?
    /// 이 재생이 켠 세션을 아직 쥐고 있다(SystemSpeechSynthesizer.keepsSession에 쓴다).
    private(set) var holdsSession = false
    private var interruptionObserver: NSObjectProtocol?

    override init() {
        super.init()
        // 전화·Siri·알람이 세션을 끊으면 AVAudioPlayer는 멈출 뿐 끝을 알리지 않는다: 직접 받아 읽기를 끝낸다.
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            MainActor.assumeIsolated { self?.interrupted() }
        }
    }

    func play(_ audio: ServerAudio, rate: Float, onFinish: @escaping @MainActor (ServerPlayOutcome) -> Void) {
        player?.stop()
        player = nil
        self.onFinish = nil
        guard let player = try? AVAudioPlayer(data: audio.data, fileTypeHint: Self.fileType(for: audio.contentType)) else {
            Task { @MainActor in onFinish(.unplayable) }
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
        try? session.setActive(true)
        holdsSession = true
        player.delegate = self
        player.enableRate = true
        player.rate = rate
        self.player = player
        self.onFinish = onFinish
        guard player.play() else {
            self.player = nil
            self.onFinish = nil
            Task { @MainActor in onFinish(.unplayable) }
            return
        }
    }

    /// 세션이 끊겼다: 틀던 소리를 멈추고 세션을 놓은 뒤 .interrupted를 알린다(틀던 것이 없으면 세션만 놓는다).
    private func interrupted() {
        guard holdsSession || player != nil else { return }
        let finish = player != nil ? onFinish : nil
        stop()
        finish?(.interrupted)
    }

    func pause() { player?.pause() }
    func resume() { player?.play() }

    func stop() {
        player?.stop()
        player = nil
        onFinish = nil
        guard holdsSession else { return }
        holdsSession = false
        let session = AVAudioSession.sharedInstance()
        // 받아쓰기·통화가 세션을 가져갔으면(분류가 바뀜) 건드리지 않는다. 아이폰 음성이 아직 말하는 중이면 busy로 실패하고 그쪽이 끈다.
        if session.category == .playback { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
    }

    nonisolated static func fileType(for contentType: String?) -> String? {
        switch ServerSpeechDecoder.fileExtension(for: contentType) {
        case "mp3": AVFileType.mp3.rawValue
        case "wav": AVFileType.wav.rawValue
        case "m4a": AVFileType.m4a.rawValue
        case "caf": AVFileType.caf.rawValue
        default: nil
        }
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor in self.ended(player, outcome: flag ? .finished : .unplayable) }
    }

    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: Error?) {
        Task { @MainActor in self.ended(player, outcome: .unplayable) }
    }

    private func ended(_ ended: AVAudioPlayer, outcome: ServerPlayOutcome) {
        guard ended === player else { return }
        player = nil
        let finish = onFinish
        onFinish = nil
        finish?(outcome)
    }
}

/// 설치된 목소리 하나(음성 통화의 목소리 고르기용, M14 D3·D7).
struct SpeechVoiceOption: Equatable, Identifiable, Sendable {
    enum Quality: Int, Comparable, Sendable {
        case standard = 0, enhanced, premium
        static func < (a: Quality, b: Quality) -> Bool { a.rawValue < b.rawValue }
    }

    /// AVSpeechSynthesisVoice.identifier
    let id: String
    let name: String
    let language: String
    let quality: Quality
}

extension SpeechReader {
    /// 설치된 한국어 목소리(품질 높은 순). 설정의 `목소리` 목록과 통화 목소리 고르기에 쓴다.
    static func installedKoreanVoices() -> [SpeechVoiceOption] {
        let all = AVSpeechSynthesisVoice.speechVoices()
            .filter { !$0.voiceTraits.contains(.isNoveltyVoice) }
            .map { voice in
                let quality: SpeechVoiceOption.Quality = switch voice.quality {
                case .premium: .premium
                case .enhanced: .enhanced
                default: .standard
                }
                return SpeechVoiceOption(id: voice.identifier, name: voice.name, language: voice.language, quality: quality)
            }
        return koreanVoices(in: all)
    }

    /// ko-KR 목소리만, 품질 높은 순(premium > enhanced > 기본), 같은 품질은 이름순.
    nonisolated static func koreanVoices(in voices: [SpeechVoiceOption]) -> [SpeechVoiceOption] {
        voices.filter { $0.language.replacingOccurrences(of: "_", with: "-").lowercased() == "ko-kr" }
            .sorted { $0.quality != $1.quality ? $0.quality > $1.quality : $0.name < $1.name }
    }

    /// 통화 목소리: 설정에서 고른 목소리가 아직 설치돼 있으면 그것, 아니면 가장 품질이 좋은 ko-KR 목소리. 없으면 nil(시스템 기본).
    nonisolated static func callVoice(among voices: [SpeechVoiceOption], preferred: String?) -> SpeechVoiceOption? {
        let korean = koreanVoices(in: voices)
        if let preferred, let chosen = korean.first(where: { $0.id == preferred }) { return chosen }
        return korean.first
    }
}

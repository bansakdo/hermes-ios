// 구현 목적: UI 캡처 전용 가짜 통화 엔진(Debug 빌드에만 있다). 마이크·음성 인식·스피커 없이 정해진 말과 소리 크기를 낸다.
// 사용: 런치 인자 `-HermesVoiceCallDemo listening|thinking|speaking|both`. 보내기·답변은 진짜 ChatStore 경로(가짜 서버)를 탄다.
#if DEBUG
import Foundation
import Observation

enum VoiceCallDemo {
    enum Scenario: String {
        case listening, thinking, speaking, both
    }

    static var scenario: Scenario? {
        UserDefaults.standard.string(forKey: "HermesVoiceCallDemo").flatMap(Scenario.init(rawValue:))
    }

    @MainActor static func engine() -> VoiceCallEngine? { scenario.map { VoiceCallDemoEngine(scenario: $0) } }

    /// 시나리오마다 보내는 말. 가짜 서버가 이 말에 맞춰 도구·답변을 보낸다.
    static func utterance(_ scenario: Scenario) -> String {
        switch scenario {
        case .listening, .thinking: "어제 로그에서 9시 정각에 큐가 비어 있었는지 확인해 줘"
        case .speaking, .both: "취소 사유도 알려 줘"
        }
    }
}

@Observable @MainActor
final class VoiceCallDemoEngine: VoiceCallEngine {
    private(set) var isRunning = false
    private(set) var isMuted = false
    private(set) var isSpeaking = false
    private(set) var micLevel: Double = 0
    private(set) var speakLevel: Double = 0
    let levelSampleInterval: TimeInterval = 0.1
    private(set) var transcript = ""
    private(set) var speakingSentence: String?
    var isPlayingSpeech: Bool { isSpeaking }
    /// 가짜 엔진은 문장을 받자마자 소리가 나는 것으로 본다.
    var voicedSentence: String? { speakingSentence }
    var endpointDelay: TimeInterval = AppSettings.defaultVoiceEndpointDelay
    var voiceIdentifier: String?
    var thinkingCue: ThinkingCue?
    var startSound: CallStartSound?
    @ObservationIgnored var onEvent: ((VoiceCallAudioEvent) -> Void)?

    @ObservationIgnored private let scenario: VoiceCallDemo.Scenario
    @ObservationIgnored private var splitter = SpeakableSentenceSplitter()
    @ObservationIgnored private var ticker: Timer?
    @ObservationIgnored private var tick = 0

    init(scenario: VoiceCallDemo.Scenario) { self.scenario = scenario }

    func start() async throws {
        isRunning = true
        ticker = Timer.scheduledTimer(withTimeInterval: levelSampleInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.step() }
        }
        let text = VoiceCallDemo.utterance(scenario)
        Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(600))
            guard let self, self.isRunning else { return }
            self.transcript = text
            guard self.scenario != .listening else { return }
            try? await Task.sleep(for: .milliseconds(900))
            guard self.isRunning else { return }
            self.transcript = ""
            self.onEvent?(.utterance(text))
        }
    }

    func stop() {
        ticker?.invalidate()
        ticker = nil
        isRunning = false
        isSpeaking = false
        micLevel = 0
        speakLevel = 0
        transcript = ""
        speakingSentence = nil
    }

    func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted { micLevel = 0 }
    }

    /// 첫 문장을 읽는 모습에 머문다(캡처용).
    func enqueueSpeech(_ chunk: String) { show(splitter.append(chunk)) }

    /// 캡처 동안 말하는 모습을 유지하려고 끝 알림은 내지 않는다.
    func finishSpeech() { show(splitter.finish()) }

    private func show(_ sentences: [String]) {
        guard speakingSentence == nil, let first = sentences.first else { return }
        speakingSentence = first
        isSpeaking = true
    }

    func stopSpeaking() {
        splitter = SpeakableSentenceSplitter()
        isSpeaking = false
        speakingSentence = nil
    }

    /// 캡처용 엔진은 끼어들기를 내지 않는다.
    func resumeSpeech() -> Bool { false }

    func setThinking(_ thinking: Bool) {}

    /// 10Hz로 크기를 바꾼다: 듣는 쪽은 말하는 듯 오르내리고, 말하는 동안에는 위 막대가 움직인다.
    private func step() {
        tick += 1
        let t = Double(tick) * levelSampleInterval
        let talking = !isMuted && (scenario == .listening || scenario == .both || (!isSpeaking && !transcript.isEmpty))
        micLevel = talking ? 0.55 + 0.35 * sin(t * 4.3) * sin(t * 1.7) : 0
        speakLevel = isSpeaking ? 0.6 + 0.3 * sin(t * 3.7 + 1) : 0
    }
}
#endif

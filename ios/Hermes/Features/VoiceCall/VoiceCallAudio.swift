// 구현 목적: 음성 통화의 오디오 엔진(M14 D1·D2·D3·D4 끼어들기). 계속 받아쓰다가 말 끝 판단 시간만큼 조용하면 `utterance`를 한 번 내고,
//   답변 글을 문장 단위로 받아 읽으며, 마이크·읽기 크기를 0~1로 낸다(막대 높이용, 초당 약 30번).
// 디자인 패턴: 판단(VoiceCallAudio)과 하드웨어(VoiceCallAudioBackend)를 나눈다. 시계도 주입해(VoiceCallClock) 말 끝 타이머·끼어들기·
//   재시작·중복 방지를 가짜 엔진과 가짜 시계로 테스트한다. 인식 결과 → 이벤트 변환(DictationEvent.recognized, makeResultHandler)과
//   발화 이어 붙이기(DictationTranscript)는 받아쓰기(Dictation)의 것을 그대로 쓴다.
// 결정:
//   - 중복 방지(Review Focus 4): 인식 작업마다 번호를 붙이고, 말 끝에서 글을 보낸 뒤에는 인식 작업을 새로 시작한다(엔진·마이크 탭은 그대로).
//     보낸 작업의 늦은 결과(최종 결과·취소 오류)는 번호가 달라 버려진다. 그래서 한 작업의 글은 많아야 한 번 보내진다.
//     인식이 스스로 끝나면(약 1분 제한·isFinal·오류) 받은 글은 굳혀 두고 새 작업으로 이어 받는다 — 보내기 전 글은 이어 붙는다.
//   - 되먹임 막기(Review Focus 1): 읽기는 AVSpeechSynthesizer.write로 받은 소리를 같은 엔진의 플레이어 노드로 튼다. voice processing
//     (에코 제거)은 같은 엔진이 내는 소리만 기준으로 지우기 때문이다. 그 위에 읽는 동안 받아쓴 글은 버리고, 마이크 크기가
//     문턱(-35 dBFS)을 0.25초 넘게 넘고 1초 안에 받아쓴 글이 있을 때만 끼어들기로 본다. 읽기가 끝나거나 끊기면 인식 작업을 새로 시작해
//     읽는 동안 쌓인 인식 맥락을 버린다.
//   - 끼어들기 첫마디(bargein-preroll): 읽는 동안 받아쓴 글은 버리므로, 끼어들기를 알아챈 뒤 새로 시작한 인식 작업만으로는 그 전에 한
//     첫마디(0.25~1초+)가 빠진다. 백엔드가 인식에 넣는 마이크 버퍼를 최근 1.5초만 따로 모아 두고(MicPreroll, 음소거 동안은 모으지 않음),
//     끼어들 때만 목소리가 커지기 0.3초 전부터의 소리를 새 작업에 먼저 넣은 뒤 실시간 소리를 잇는다. 말 끝·읽기 시작/끝·1분 제한·실패·
//     음소거를 푼 뒤의 재시작은 다시 넣지 않는다(다시 넣은 작업이 바로 실패하면 첫 재시도에만 한 번 더). 에코 제거는 그대로다
//     (모은 소리도 voice processing을 거친 입력이다). 시작은 탭 시각으로 재고, 0.5초보다 짧은 쉼은 이어진 말로 본다. 시작이 1.25초보다
//     오래됐으면 소음·울림으로 보고 마지막 0.6초만 넣는다.
//   - 중단·정리(Review Focus 2): 전화·다른 앱 오디오·미디어 서비스 재시작·백그라운드는 통화를 끝낸다(.interrupted). 정리는 한 경로(teardown)다.
//   - 서버 음성(server-tts): tts가 있으면 문장 소리를 먼저 서버(Hermes TTS 설정)에서 받는다(ServerSpeech: 2초 마감·미리 받기 1개·501 멈춤).
//     받은 소리는 백엔드가 엔진 형식 PCM으로 바꿔 같은 플레이어 노드에 예약한다(에코 제거·막대 크기 계산 그대로, 별도 AVAudioPlayer 없음).
//     실패·마감 초과·바꿀 수 없음이면 그 문장만 AVSpeechSynthesizer.write(기존 경로). 끼어들기·멈춤·통화 끝은 기다리는 요청과 미리 받은 소리도 버린다.
//   - 글과 목소리 맞추기(call-sync): 서버 음성은 문장마다 약 2.5초 늦게 온다. 문장의 소리가 플레이어에 들어간 때(백엔드 onStart)에
//     voicedSentence를 그 문장으로 바꾸고, 통화 화면은 이것으로 `말하는 중`과 자막을 정한다(첫 소리 전에는 `확인 중`). 끊긴 문장·
//     아직 소리가 안 난 문장은 자막에 나오지 않는다. 문장 사이 voiceGapHold(3초) 동안은 앞 문장을 그대로 두고, 더 길면 nil로 되돌린다.
//   - 생각 중 소리(call-sync): 통화가 기다리는 동안(setThinking) 소리가 나지 않으면(voicedSentence == nil) 고른 소리를 작게 되풀이한다.
//     첫 소리·끼어들기·음소거·중단·통화 끝에 바로 멈춘다. 같은 엔진의 다른 플레이어 노드로 트므로 에코 제거의 기준 신호에 들어간다.
//     트는 동안은 받아쓴 글을 버리고 끼어들기로만 듣는다(크기는 마이크 탭만 재므로 생각 중 소리는 세지 않는다). 다만 Hermes 목소리가
//     나지 않으니 끼어들기 문턱 대신 보통 말소리 문턱(speechThreshold, 길이 조건 없음)과 받아쓴 글로 본다: 질문에 덧붙이는 말을 크게
//     하지 않아도 소리가 멈추고, 첫마디부터 다시 넣어 보통 말처럼 간다. 트는 동안 새로 시작한 인식 작업도 멈출 때 버린다.
//     Hermes 목소리 막대도 생각 중 소리를 세지 않는다. 사용자가 보내기 전 말을 하는 중이면 틀지 않는다.
//   - 통화 시작 소리(call-sync): 통화가 열려 듣기 시작할 때(start) 한 번만, 생각 중 소리와 같은 플레이어 노드로 튼다(에코 제거 기준 신호).
//     트는 동안 받아쓴 글은 버리고 끼어들기도 보지 않으며, 끝나면 인식 작업을 새로 시작한다(끝자락에 말을 시작했으면 그 첫마디부터
//     다시 넣는다). 음소거하면 바로 멈춘다.
//     경로 변경으로 엔진을 다시 켜거나 끼어든 뒤 이어 읽어도 다시 나지 않는다(새 통화에서만).
import AVFoundation
import Observation
import os
import Speech
import UIKit

/// 통화가 저절로 끝난 까닭.
enum VoiceCallInterruption: Equatable, Sendable {
    /// 전화 수신·다른 앱 오디오 등 오디오 세션 중단.
    case audioSession
    /// 앱이 백그라운드로 감(이번에는 백그라운드 오디오를 하지 않는다).
    case background
    /// 미디어 서비스 재시작.
    case mediaServicesReset
    /// 오디오 경로가 바뀐 뒤 엔진을 다시 켜지 못함.
    case audioEngine
    /// 음성 인식을 쓸 수 없음(인식기 없음, 짧은 실패가 연달아 남).
    case recognition
}

enum VoiceCallAudioEvent: Equatable {
    /// 지금 듣는 말(보내기 전, 이번 말 전체). 자막용.
    case partial(String)
    /// 말 끝 판단 시간만큼 조용해서 보낼 말. 같은 말은 한 번만 온다.
    case utterance(String)
    /// 읽는 중에 사용자가 말해서 읽기를 멈췄다. 이어지는 말은 새로 듣는다.
    case bargeIn
    /// 통화가 저절로 끝났다. 정리는 이미 됐다.
    case interrupted(VoiceCallInterruption)
    /// finishSpeech 뒤 남은 문장을 다 읽었다(읽을 것이 없었어도 한 번 온다).
    case speakingFinished
}

/// 시계 경계: 지금 시각(초)과 미뤄 둔 일. 테스트는 가짜 시계로 시간을 앞당긴다.
@MainActor
protocol VoiceCallClock: AnyObject {
    var now: TimeInterval { get }
    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> VoiceCallTimer
}

@MainActor
final class VoiceCallTimer {
    private var cancelAction: (() -> Void)?
    init(cancel: @escaping () -> Void) { cancelAction = cancel }
    func cancel() {
        cancelAction?()
        cancelAction = nil
    }
}

/// 하드웨어 경계(오디오 세션·엔진·인식·합성). 콜백은 아무 스레드에서나 불러도 된다(speak의 onFinish만 메인).
@MainActor
protocol VoiceCallAudioBackend: AnyObject {
    func requestPermissions() async -> Bool
    /// 오디오 세션(.playAndRecord · .voiceChat · 스피커 · 블루투스 HFP), voice processing 엔진, 마이크·읽기 크기 탭,
    /// 중단·백그라운드 알림을 켠다. 크기는 dBFS.
    func startAudio(onMicLevel: @escaping @Sendable (Float, TimeInterval) -> Void,
                    onSpeakLevel: @escaping @Sendable (Float) -> Void,
                    onInterruption: @escaping @Sendable (VoiceCallInterruption) -> Void) throws
    /// 새 인식 작업을 시작한다(앞 작업은 먼저 닫는다). 켜져 있는 마이크 탭이 새 요청에 소리를 넣는다.
    /// since가 있으면(끼어들기) 백엔드가 모아 둔 최근 마이크 소리(최대 MicPreroll.maxDuration초) 가운데 그 시각(VoiceCallClock 시계)부터를
    /// 새 요청에 먼저 넣고 실시간 소리를 잇는다. 음소거 동안의 소리는 모으지 않는다. stopAudio가 모은 소리를 버린다.
    func startRecognition(replayingSince since: TimeInterval?, onEvent: @escaping @Sendable (DictationEvent) -> Void) throws
    /// 음소거. 음소거 동안의 마이크 소리는 끼어들기용으로 모으지 않고, 그 전에 모은 것도 버린다.
    func setInputMuted(_ muted: Bool)
    /// 문장 하나를 통화 엔진으로 읽는다. 첫 소리를 플레이어에 넣으면 onStart(메인, 한 번), 다 들린 뒤 onFinish(메인).
    /// stopSpeaking으로 끊긴 읽기는 알리지 않는다.
    func speak(_ text: String, voiceIdentifier: String?, rate: Float, onStart: @escaping @MainActor () -> Void,
               onFinish: @escaping @MainActor () -> Void)
    /// 서버 음성 한 문장을 엔진 형식 PCM으로 바꿔 speak와 같은 플레이어 노드에 예약한다(에코 제거의 기준 신호에 들어간다).
    /// 예약하면 onStart(메인, 한 번), 다 들리면 onFinish(true). 바꿀 수 없거나 엔진이 멈춰 있으면 onStart 없이 onFinish(false)(메인).
    /// stopSpeaking으로 끊긴 것은 알리지 않는다.
    func play(_ audio: ServerAudio, onStart: @escaping @MainActor () -> Void, onFinish: @escaping @MainActor (Bool) -> Void)
    func stopSpeaking()
    /// 생각 중 소리를 같은 엔진의 다른 플레이어 노드로 작게 되풀이한다(에코 제거의 기준 신호에 들어간다). 틀고 있으면 그 소리로 바꾼다.
    func startCue(_ cue: ThinkingCue)
    func stopCue()
    /// 통화 시작 소리를 생각 중 소리와 같은 플레이어 노드로 한 번 튼다. 다 들리거나 틀 수 없으면 onFinish(메인).
    /// stopStartSound로 멈춘 것은 알리지 않아도 된다(VoiceCallAudio가 번호로 무시한다).
    func playStartSound(_ sound: CallStartSound, onFinish: @escaping @MainActor () -> Void)
    func stopStartSound()
    /// 인식 취소, 탭 제거, 엔진 정지, voice processing 끔, 알림 해제, 오디오 세션 해제(notifyOthersOnDeactivation).
    func stopAudio()
}

@Observable @MainActor
final class VoiceCallAudio {
    /// 끼어들기 문턱(D4): 마이크 크기가 이 값(dBFS) 이상으로 bargeInDuration 넘게 이어지고, bargeInTextWindow 안에 받아쓴 글이 있다.
    static let bargeInThreshold: Float = -35
    /// 보통 말소리 문턱(dBFS): Hermes 목소리 없이 생각 중 소리만 날 때 사용자 말로 보는 크기(-50 dB가 막대 0).
    static let speechThreshold: Float = -45
    static let bargeInDuration: TimeInterval = 0.25
    static let bargeInTextWindow: TimeInterval = 1.0
    /// 음절 사이의 짧은 쉼(이보다 짧게 문턱 아래로 내려감)은 큰 소리가 이어진 것으로 본다.
    static let bargeInHangover: TimeInterval = 0.09
    /// 끼어들면 목소리가 커지기 시작한 때(loudSince)보다 이만큼 앞의 마이크 소리부터 새 인식 작업에 다시 넣는다.
    /// 끼어들기를 알아채는 0.25~1초 동안의 첫마디가 빠지지 않게 한다. loudSince는 크기 값이 메인에 닿은 시각이라,
    /// 첫 큰 버퍼 길이(약 0.02~0.1초)와 메인 큐 지연을 덮도록 조금 앞에서 시작한다(더 앞이면 읽던 소리의 남은 울림이 섞일 수 있다).
    static let bargeInLeadIn: TimeInterval = 0.3
    /// 다시 넣기의 시작(첫마디)은 끼어들기 판단보다 긴 쉼(이보다 길게 조용함)에만 새로 잡는다: 낱말 사이 0.1~0.3초 쉼에
    /// 판단용 큰 소리 시각(loudSince)은 다시 재지만, 다시 넣을 소리는 쉼 앞의 첫마디부터다.
    static let replayOnsetHangover: TimeInterval = 0.5
    /// 시작이 이보다 오래됐으면(큰 소리가 오래 이어지다 글이 늦게 생김) 말보다는 소음·읽던 소리의 울림으로 보고,
    /// 마지막 staleReplayDuration만 넣는다(1.5초 울림을 사용자 말로 받아쓰지 않게).
    static let staleOnsetAge: TimeInterval = bargeInDuration + bargeInTextWindow
    static let staleReplayDuration: TimeInterval = 0.6
    /// 크기 값을 내는 간격(초당 약 30번).
    static let levelInterval: TimeInterval = 1.0 / 30
    /// 빨리 끝난 인식 작업(글 없이 이 시간 안에 끝남)은 잠시 쉬었다 다시 시작하고, 연달아 maxQuickFailures번이면 통화를 끝낸다.
    static let quickFailureWindow: TimeInterval = 1.0
    static let recognitionRetryDelay: TimeInterval = 0.3
    static let maxQuickFailures = 5
    /// 문장이 끝나고 다음 문장의 소리를 기다리는 동안 앞 문장을 자막·`말하는 중`으로 두는 시간. 더 길면 `확인 중`과 생각 중 소리로 돌아간다.
    static let voiceGapHold: TimeInterval = 3.0
    /// 통화 시작 소리(약 1초)의 끝 알림이 오지 않아도 이 시간 뒤에는 듣기를 연다(받아쓴 글을 계속 버리지 않게).
    static let startSoundMaxDuration: TimeInterval = 3.0

    private(set) var isRunning = false
    private(set) var isMuted = false
    /// 답을 읽는 차례(첫 문장을 읽기 시작해서 finishSpeech 뒤 마지막 문장이 끝날 때까지, 문장 사이 포함).
    private(set) var isSpeaking = false
    /// 0~1. 내 목소리 막대.
    private(set) var micLevel: Double = 0
    /// 0~1. Hermes 목소리 막대. 읽는 차례가 아니면 0.
    private(set) var speakLevel: Double = 0
    /// 마이크 크기 값이 실제로 오는 간격(초, 부드럽게 잰 값). 막대 애니메이션 길이로 쓴다.
    /// 값은 최대 초당 30번 내지만, 실제 간격은 엔진 탭이 버퍼를 주는 간격을 따른다(iOS 입력 탭은 보통 약 0.1초).
    private(set) var levelSampleInterval: TimeInterval = VoiceCallAudio.levelInterval
    /// 지금 듣는 말(보내기 전). 말을 보내면 비운다.
    private(set) var transcript = ""
    /// 지금 읽는 차례의 문장(소리를 받는 중 포함). 자막은 voicedSentence를 쓴다.
    private(set) var speakingSentence: String?
    /// 소리가 실제로 나기 시작한 문장(자막·`말하는 중`). 첫 소리 전·끊긴 뒤는 nil, 문장 사이 voiceGapHold 동안은 앞 문장.
    private(set) var voicedSentence: String?
    /// 생각 중 소리를 트는 중.
    private(set) var isCuePlaying = false
    /// 통화 시작 소리를 트는 중.
    private(set) var isStartSoundPlaying = false
    /// 지금 소리가 나고 있거나 읽을 문장이 쌓여 있다. isSpeaking(읽기 차례가 열림, finishSpeech 전까지 참)과 달리
    /// 받은 문장을 다 읽고 다음 글을 기다리는 동안은 거짓이다(통화의 90초 제한이 멈춘 스트림을 알아본다).
    var isPlayingSpeech: Bool { speakingSentence != nil || !queue.isEmpty }

    /// 말 끝 판단 시간(초). 0.8~3.0초, 0.1초 단위로 맞춘다. 다음 말부터 적용.
    var endpointDelay: TimeInterval {
        get { storedEndpointDelay }
        set { storedEndpointDelay = AppSettings.clampedEndpointDelay(newValue) }
    }
    /// 통화 목소리 identifier(nil = 시스템 ko-KR 기본). SpeechReader.callVoice로 고른다.
    @ObservationIgnored var voiceIdentifier: String?
    /// 1.0 = 시스템 기본 속도(SpeechReader.utteranceRate와 같은 배율).
    @ObservationIgnored var speechRate: Double = 1.0
    @ObservationIgnored var onEvent: ((VoiceCallAudioEvent) -> Void)?
    /// 생각 중 소리(nil = 끔). 통화를 열 때 설정에서 넘긴다.
    @ObservationIgnored var thinkingCue: ThinkingCue? = .default
    /// 통화 시작 소리(nil = 끔, 기본). 통화를 열 때 설정에서 넘긴다(설정의 기본은 올라가는 두 음).
    @ObservationIgnored var startSound: CallStartSound?

    @ObservationIgnored private var storedEndpointDelay: TimeInterval
    @ObservationIgnored private let backend: VoiceCallAudioBackend
    @ObservationIgnored private let clock: VoiceCallClock
    /// 서버 음성(nil = 아이폰 음성만).
    @ObservationIgnored private let server: ServerSpeech?

    /// 오디오 세션 번호: 정리하면 바뀌어 앞 세션의 늦은 콜백(크기·중단)을 버린다.
    @ObservationIgnored private var generation = 0
    /// 인식 작업 번호: 새 작업을 시작하면 바뀌어 앞 작업의 늦은 결과를 버린다.
    @ObservationIgnored private var recognitionID = 0
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var stopRequested = false

    @ObservationIgnored private var heard = DictationTranscript()
    @ObservationIgnored private var endpointTimer: VoiceCallTimer?
    @ObservationIgnored private var endpointToken = 0
    @ObservationIgnored private var retryTimer: VoiceCallTimer?
    @ObservationIgnored private var recognitionStartedAt: TimeInterval = 0
    @ObservationIgnored private var recognitionHeardText = false
    @ObservationIgnored private var quickFailures = 0

    @ObservationIgnored private var splitter = SpeakableSentenceSplitter()
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var speechInputFinished = false
    @ObservationIgnored private var speakingID = 0
    /// 끼어들기로 끊은 읽기(읽던 문장부터 남은 문장·문장 나누기·끝 신호). resumeSpeech가 이어 읽는다.
    /// 다른 읽기 호출(enqueueSpeech·finishSpeech·stopSpeaking)이 오면 버린다.
    @ObservationIgnored private var cutByBargeIn: (sentences: [String], splitter: SpeakableSentenceSplitter, finished: Bool)?
    /// 지금 문장의 소리가 나는 중(onStart ~ onFinish).
    @ObservationIgnored private var isVoicePlaying = false
    /// 문장 사이에서 앞 문장 자막을 거두는 타이머(voiceGapHold).
    @ObservationIgnored private var voiceGapTimer: VoiceCallTimer?
    /// 통화가 기다리는 중이라 생각 중 소리를 틀어도 된다(setThinking). 끼어들면 거짓이 된다.
    @ObservationIgnored private var thinkingRequested = false
    /// 생각 중 소리를 틀기 시작할 때의 인식 작업 번호: 그 작업이 그대로면 멈출 때 새로 시작해 트는 동안 쌓인 인식 맥락을 버린다.
    @ObservationIgnored private var cueRecognitionID: Int?
    /// 통화 시작 소리 번호(멈추거나 정리하면 바뀌어 늦은 끝 알림을 버린다)와 틀기 시작할 때의 인식 작업 번호.
    @ObservationIgnored private var startSoundID = 0
    @ObservationIgnored private var startSoundRecognitionID: Int?
    @ObservationIgnored private var startSoundTimer: VoiceCallTimer?

    /// 끼어들기 판단용 큰 소리(탭 시각). 짧은 쉼(bargeInHangover)이 지나면 다시 잰다.
    @ObservationIgnored private var loudSince: TimeInterval?
    @ObservationIgnored private var lastLoudAt: TimeInterval?
    /// 다시 넣기의 시작(첫마디, 탭 시각). 긴 쉼(replayOnsetHangover)·음소거·읽기 시작/끝에만 다시 잡는다.
    @ObservationIgnored private var voiceOnsetAt: TimeInterval?
    @ObservationIgnored private var lastVoiceAt: TimeInterval?
    /// 보통 말소리(speechThreshold)의 시작과 마지막 시각(탭 시각). 생각 중 소리 위의 말·시작 소리 끝자락의 말을 알아보고 다시 넣는 데 쓴다.
    @ObservationIgnored private var speechOnsetAt: TimeInterval?
    @ObservationIgnored private var lastSpeechAt: TimeInterval?
    /// 지금 인식 작업에 다시 넣은 소리의 시작과, 그 작업이 이미 재시도인지. 다시 넣은 작업이 바로 실패하면 첫 재시도에만 한 번 더 넣는다.
    @ObservationIgnored private var taskReplay: (since: TimeInterval, isRetry: Bool)?
    @ObservationIgnored private var lastMicSampleAt: TimeInterval?
    @ObservationIgnored private var smoothedSampleInterval: TimeInterval = VoiceCallAudio.levelInterval
    @ObservationIgnored private var lastHeardWhileSpeaking: TimeInterval?
    /// 음소거를 푼 시각: 끼어들기로 다시 넣는 소리가 이보다 앞으로 가지 않는다(백엔드도 음소거 동안의 소리를 모으지 않는다).
    @ObservationIgnored private var unmutedAt = -TimeInterval.infinity
    @ObservationIgnored private var lastMicPublish = -TimeInterval.infinity
    @ObservationIgnored private var lastSpeakPublish = -TimeInterval.infinity

    /// tts: 문장 → 서버 소리(POST /tts). nil이면 서버 음성을 쓰지 않는다.
    init(backend: VoiceCallAudioBackend? = nil, clock: VoiceCallClock? = nil,
         endpointDelay: TimeInterval = AppSettings.defaultVoiceEndpointDelay, tts: ServerSpeech.Fetch? = nil, ttsEngine: ServerSpeech.EngineProbe? = nil,
         ttsLastEngine: (@Sendable () -> String?)? = nil) {
        let clock = clock ?? SystemVoiceCallClock()
        self.backend = backend ?? SystemVoiceCallBackend()
        self.clock = clock
        server = tts.map { ServerSpeech(clock: clock, engine: ttsEngine, lastEngine: ttsLastEngine, fetch: $0) }
        storedEndpointDelay = AppSettings.clampedEndpointDelay(endpointDelay)
    }

    // MARK: 시작·끝

    /// 권한 → 오디오 → 듣기. 권한이 없으면 DictationError.permissionDenied, 인식기가 없으면 recognizerUnavailable.
    func start() async throws {
        guard !isRunning, !isStarting else { return }
        isStarting = true
        stopRequested = false
        defer { isStarting = false }

        guard await backend.requestPermissions() else { throw DictationError.permissionDenied }
        // 권한 창이 떠 있는 동안 끝내기가 눌렸으면 시작하지 않는다.
        guard !stopRequested else { return }

        generation += 1
        let session = generation
        server?.reset()   // 통화 한 번이 한 세션: 앞 통화의 501 멈춤은 풀린다
        try backend.startAudio(
            onMicLevel: { [weak self] db, at in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleMicLevel(db, at: at, session: session) } }
            },
            onSpeakLevel: { [weak self] db in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleSpeakLevel(db, session: session) } }
            },
            onInterruption: { [weak self] reason in
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleInterruption(reason, session: session) } }
            })
        isRunning = true
        do {
            try beginRecognition()
        } catch {
            teardown()
            throw error
        }
        playStartSound()
    }

    /// 통화 끝: 마이크·스피커를 바로 멈추고 오디오 세션을 푼다. 이벤트는 내지 않는다.
    func stop() {
        if isStarting { stopRequested = true }
        guard isRunning else { return }
        teardown()
    }

    func setMuted(_ muted: Bool) {
        guard isRunning, muted != isMuted else { return }
        isMuted = muted
        backend.setInputMuted(muted)
        resetLoudness()
        resetVoiceOnset()
        lastHeardWhileSpeaking = nil
        if muted {
            resetHeard()
            micLevel = 0
        } else {
            unmutedAt = clock.now
            // 음소거 동안 쌓인 인식 맥락을 버리고 새로 듣는다.
            restartRecognition()
        }
        if muted { stopStartSound(listenAfresh: false) }
        updateCue()
    }

    func toggleMute() { setMuted(!isMuted) }

    /// 통화가 답을 기다리는 중인지(보내는 중·답을 받거나 읽는 중). 참이면 소리가 나지 않는 동안 생각 중 소리를 튼다.
    func setThinking(_ thinking: Bool) {
        thinkingRequested = thinking
        updateCue()
    }

    // MARK: 읽기

    /// 답변 마크다운 조각을 받는다. 끝난 문장부터 차례로 읽는다(앞 문장을 읽는 동안 다음 문장이 쌓인다).
    func enqueueSpeech(_ chunk: String) {
        guard isRunning else { return }
        cutByBargeIn = nil
        let sentences = splitter.append(chunk)
        guard !sentences.isEmpty else { return }
        queue += Self.sendable(sentences)
        speakNextIfIdle()
        prefetchNext()
    }

    /// 답변 끝: 남은 꼬리까지 읽고 나면 `.speakingFinished`를 한 번 낸다.
    func finishSpeech() {
        guard isRunning else { return }
        cutByBargeIn = nil
        queue += Self.sendable(splitter.finish())
        speechInputFinished = true
        speakNextIfIdle()
        prefetchNext()
    }

    /// 읽기를 바로 멈추고 쌓인 문장을 버린다. 이벤트는 내지 않는다.
    func stopSpeaking() {
        guard isRunning else { return }
        cutSpeech()
    }

    /// 끼어들기로 끊은 읽기를 끊긴 문장부터 다시 읽는다(맞장구만 하고 끝난 끼어들기). 이어 읽을 것이 없으면 false.
    /// 끊을 때 끝 신호(finishSpeech)를 받았었다면 다 읽은 뒤 `.speakingFinished`를 낸다.
    func resumeSpeech() -> Bool {
        guard isRunning, let cut = cutByBargeIn else { return false }
        cutByBargeIn = nil
        queue = cut.sentences + queue
        splitter = cut.splitter
        speechInputFinished = cut.finished
        speakNextIfIdle()
        return true
    }

    // MARK: 크기

    /// dBFS → 0~1 막대 높이: -50 dB 이하 0, -10 dB 이상 1.
    nonisolated static func normalizedLevel(_ decibels: Float) -> Double {
        guard decibels.isFinite else { return 0 }
        return min(max((Double(decibels) + 50) / 40, 0), 1)
    }

    /// 샘플의 RMS 크기(dBFS). 무음이면 -160.
    nonisolated static func rmsDecibels(_ samples: UnsafeBufferPointer<Float>) -> Float {
        guard !samples.isEmpty else { return -160 }
        var sum: Float = 0
        for sample in samples { sum += sample * sample }
        let rms = (sum / Float(samples.count)).squareRoot()
        return rms > 0 ? max(-160, 20 * log10(rms)) : -160
    }

    /// at: 탭이 버퍼를 받은 시각(clock과 같은 시계). 큰 소리 시각은 이것으로 재 메인 큐 지연이 끼지 않는다.
    private func handleMicLevel(_ db: Float, at: TimeInterval, session: Int) {
        guard session == generation, isRunning else { return }
        let now = clock.now
        let level: Float = isMuted ? -160 : db
        if level >= Self.bargeInThreshold {
            if loudSince == nil { loudSince = at }
            lastLoudAt = at
            if voiceOnsetAt == nil { voiceOnsetAt = at }
            lastVoiceAt = at
        } else {
            if let lastLoudAt, at - lastLoudAt > Self.bargeInHangover { resetLoudness() }
            if let lastVoiceAt, at - lastVoiceAt > Self.replayOnsetHangover {
                voiceOnsetAt = nil
                self.lastVoiceAt = nil
            }
        }
        if level >= Self.speechThreshold {
            if speechOnsetAt == nil { speechOnsetAt = at }
            lastSpeechAt = at
        } else if let lastSpeechAt, at - lastSpeechAt > Self.replayOnsetHangover {
            speechOnsetAt = nil
            self.lastSpeechAt = nil
        }
        measureSampleInterval(now: at)
        if now - lastMicPublish >= Self.levelInterval * 0.9 {
            lastMicPublish = now
            micLevel = Self.normalizedLevel(level)
        }
        // 큰 소리 길이는 탭 시각끼리 잰다(메인이 밀려 한꺼번에 받은 값이 길게 보이지 않게).
        checkBargeIn(now: at)
    }

    private func resetLoudness() {
        loudSince = nil
        lastLoudAt = nil
    }

    private func resetVoiceOnset() {
        voiceOnsetAt = nil
        lastVoiceAt = nil
        speechOnsetAt = nil
        lastSpeechAt = nil
    }

    /// 크기 값 간격을 부드럽게 잰다(값이 10% 넘게 바뀔 때만 내보내 화면을 덜 다시 그린다).
    private func measureSampleInterval(now: TimeInterval) {
        defer { lastMicSampleAt = now }
        guard let last = lastMicSampleAt else { return }
        let gap = min(max(now - last, 1.0 / 60), 0.5)
        smoothedSampleInterval = smoothedSampleInterval * 0.8 + gap * 0.2
        if abs(smoothedSampleInterval - levelSampleInterval) > levelSampleInterval * 0.1 {
            levelSampleInterval = smoothedSampleInterval
        }
    }

    private func handleSpeakLevel(_ db: Float, session: Int) {
        guard session == generation, isRunning else { return }
        // 생각 중 소리도 같은 믹서를 지나므로 그동안은 세지 않는다.
        guard isSpeaking, !isCuePlaying else {
            if speakLevel != 0 { speakLevel = 0 }
            return
        }
        let now = clock.now
        guard now - lastSpeakPublish >= Self.levelInterval * 0.9 else { return }
        lastSpeakPublish = now
        speakLevel = Self.normalizedLevel(db)
    }

    private func handleInterruption(_ reason: VoiceCallInterruption, session: Int) {
        guard session == generation else { return }
        interrupt(reason)
    }

    // MARK: 받아쓰기

    /// replayingSince: 끼어들기에서만 준다. 그 시각부터 백엔드가 모아 둔 마이크 소리를 새 작업 앞에 넣는다.
    private func beginRecognition(replayingSince since: TimeInterval? = nil, isRetry: Bool = false) throws {
        retryTimer?.cancel()
        retryTimer = nil
        taskReplay = since.map { ($0, isRetry) }
        recognitionID += 1
        let id = recognitionID
        // 생각 중 소리·시작 소리를 트는 동안 시작한 작업도 그 글을 버리는 작업이다: 멈출 때 새로 시작하도록 번호를 따라간다.
        if isCuePlaying { cueRecognitionID = id }
        if isStartSoundPlaying { startSoundRecognitionID = id }
        recognitionStartedAt = clock.now
        recognitionHeardText = false
        // 이벤트는 받은 순서대로 메인 큐에 넣는다(받아쓰기와 같은 이유: 발화 끝·중간 결과 순서가 바뀌면 글이 겹친다).
        try backend.startRecognition(replayingSince: since) { [weak self] event in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.handleRecognition(event, id: id) } }
        }
    }

    private func restartRecognition(replayingSince since: TimeInterval? = nil, isRetry: Bool = false) {
        guard isRunning else { return }
        do {
            try beginRecognition(replayingSince: since, isRetry: isRetry)
        } catch {
            interrupt(.recognition)
        }
    }

    private func handleRecognition(_ event: DictationEvent, id: Int) {
        guard id == recognitionID, isRunning else { return }
        switch event {
        case .partial(let text, let span):
            receive(text) { $0.partial(text, span: span) }
        case .utteranceEnded(let text, let span):
            receive(text) { $0.endUtterance(text, span: span) }
        case .final(let text, let span):
            receive(text) { $0.endUtterance(text, span: span) }
            recognitionEnded()
        case .failed:
            // 지금 발화를 굳혀, 새 작업의 첫 결과가 그것을 덮어쓰지 않게 한다.
            if !isSpeaking, !isMuted { heard.endUtterance("") }
            recognitionEnded()
        }
    }

    /// 인식 결과 하나. 음소거 중이면 버린다. 읽는 중·생각 중 소리를 트는 중이면 글은 버리고 끼어들기 판단에만 쓴다(되먹임 막기).
    private func receive(_ text: String, update: (inout DictationTranscript) -> Void) {
        let hasText = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if hasText {
            recognitionHeardText = true
            quickFailures = 0
        }
        guard !isMuted else { return }
        // 통화 시작 소리가 나는 동안의 글은 끼어들기로도 보지 않는다(짧고, 끝나면 새로 듣는다).
        if isStartSoundPlaying { return }
        if isSpeaking || isCuePlaying {
            guard hasText else { return }
            let now = clock.now
            lastHeardWhileSpeaking = now
            checkBargeIn(now: now)
            return
        }
        let before = heard.text
        update(&heard)
        let after = heard.text
        guard after != before else { return }
        transcript = after
        onEvent?(.partial(after))
        armEndpoint()
    }

    /// 인식 작업이 스스로 끝남(약 1분 제한·isFinal·오류): 새 작업으로 이어 받는다. 받은 글은 그대로 두고 말 끝 타이머도 그대로 간다.
    private func recognitionEnded() {
        let quick = !recognitionHeardText && clock.now - recognitionStartedAt < Self.quickFailureWindow
        quickFailures = quick ? quickFailures + 1 : 0
        if quickFailures >= Self.maxQuickFailures {
            interrupt(.recognition)
            return
        }
        guard quick else {
            restartRecognition()
            return
        }
        // 이 작업의 남은 결과는 버리고, 잠시 쉬었다 다시 시작한다(인식기가 바로 실패하는 동안 헛돌지 않게).
        // 끼어들기로 소리를 다시 넣은 작업이었으면 첫 재시도에만 같은 소리를 한 번 더 넣는다(첫마디를 잃지 않게).
        let replay = taskReplay.flatMap { $0.isRetry ? nil : $0.since }
        recognitionID += 1
        retryTimer?.cancel()
        retryTimer = clock.schedule(after: Self.recognitionRetryDelay) { [weak self] in
            guard let self else { return }
            let since = replay.flatMap { self.isMuted ? nil : max($0, self.clock.now - MicPreroll.maxDuration, self.unmutedAt) }
            self.restartRecognition(replayingSince: since, isRetry: since != nil)
        }
    }

    /// 말 끝 타이머: 글이 바뀔 때마다 다시 잰다.
    private func armEndpoint() {
        endpointTimer?.cancel()
        endpointToken += 1
        let token = endpointToken
        endpointTimer = clock.schedule(after: endpointDelay) { [weak self] in self?.endpointReached(token) }
    }

    private func endpointReached(_ token: Int) {
        guard token == endpointToken, isRunning, !isSpeaking, !isMuted else { return }
        let text = heard.text.trimmingCharacters(in: .whitespacesAndNewlines)
        resetHeard()
        guard !text.isEmpty else { return }
        // 보낸 작업은 닫는다: 늦게 오는 그 작업의 결과(같은 말의 최종 결과 등)는 번호가 달라 버려진다.
        restartRecognition()
        guard isRunning else { return }
        onEvent?(.utterance(text))
        // 보낼 말을 기다리느라 미뤄 둔 읽기가 있으면 이제 시작한다.
        speakNextIfIdle()
        updateCue()
    }

    private func resetHeard() {
        heard = DictationTranscript()
        transcript = ""
        endpointTimer?.cancel()
        endpointTimer = nil
        endpointToken += 1
    }

    // MARK: 읽기 큐

    private func speakNextIfIdle() {
        guard isRunning, speakingSentence == nil else { return }
        if !queue.isEmpty {
            // 생각하는 동안 사용자가 한 말이 아직 보내지지 않았으면(말 끝 판단 대기 중) 읽기를 미룬다.
            // 말 끝에서 그 말을 보낸 뒤(endpointReached) 읽기 시작한다. 기다림은 말 끝 판단 시간(최대 3초)을 넘지 않는다.
            if !isSpeaking, hasPendingSpeech { return }
            if !isSpeaking {
                beginSpeakingTurn()
                guard isRunning else { return }   // 인식을 다시 못 켜 통화가 끝났다
            }
            let sentence = queue.removeFirst()
            speakingSentence = sentence
            speakingID += 1
            let id = speakingID
            speak(sentence, id: id)
            if id == speakingID { prefetchNext() }
        } else if speechInputFinished {
            endSpeakingTurn()
        }
    }

    /// 서버 소리가 있으면 그것을, 없으면(실패·2초 초과·501·바꿀 수 없음) 이 문장만 기본 음성으로.
    private func speak(_ sentence: String, id: Int) {
        guard let server else {
            speakWithDeviceVoice(sentence, id: id)
            return
        }
        server.audio(for: sentence) { [weak self] audio in
            guard let self, id == self.speakingID, self.isRunning else { return }
            guard let audio else {
                self.speakWithDeviceVoice(sentence, id: id)
                return
            }
            self.backend.play(audio, onStart: { [weak self] in self?.voiceStarted(sentence, id: id) }) { [weak self] played in
                guard let self, id == self.speakingID, self.isRunning else { return }
                if played {
                    self.sentenceFinished(id)
                } else {
                    self.speakWithDeviceVoice(sentence, id: id)
                }
            }
        }
    }

    private func speakWithDeviceVoice(_ sentence: String, id: Int) {
        backend.speak(sentence, voiceIdentifier: voiceIdentifier, rate: SpeechReader.utteranceRate(factor: speechRate),
                      onStart: { [weak self] in self?.voiceStarted(sentence, id: id) },
                      onFinish: { [weak self] in self?.sentenceFinished(id) })
    }

    /// 다음에 읽을 문장 하나의 서버 소리를 미리 받는다: 읽는 동안이면 다음 문장, 내 말을 보낼 때까지 읽기를 미루는 동안이면 첫 문장.
    private func prefetchNext() {
        guard isRunning else { return }
        server?.prefetch(queue.first)
    }

    /// 서버 한도(1000자)를 넘는 문장은 미리 더 쪼갠다(기본 음성에도 같은 조각으로 읽는다).
    private static func sendable(_ sentences: [String]) -> [String] {
        sentences.flatMap { sentence in
            let pieces = ServerSpeech.pieces(sentence)
            return pieces.isEmpty ? [sentence] : pieces
        }
    }

    /// 문장의 소리가 나기 시작했다: 이제 그 문장을 자막으로 보이고 생각 중 소리를 멈춘다.
    private func voiceStarted(_ sentence: String, id: Int) {
        guard id == speakingID, isRunning else { return }
        voiceGapTimer?.cancel()
        voiceGapTimer = nil
        isVoicePlaying = true
        voicedSentence = sentence
        updateCue()
    }

    private func sentenceFinished(_ id: Int) {
        guard id == speakingID, isRunning else { return }
        isVoicePlaying = false
        speakingSentence = nil
        speakNextIfIdle()
        holdVoicedSentence()
    }

    /// 다음 문장의 소리를 기다리는 동안 앞 문장 자막을 voiceGapHold만 둔다. 그 뒤에도 조용하면 `확인 중`으로 돌아간다.
    private func holdVoicedSentence() {
        guard isRunning, !isVoicePlaying, voicedSentence != nil, voiceGapTimer == nil else { return }
        voiceGapTimer = clock.schedule(after: Self.voiceGapHold) { [weak self] in
            guard let self else { return }
            self.voiceGapTimer = nil
            guard self.isRunning, !self.isVoicePlaying else { return }
            self.voicedSentence = nil
            self.updateCue()
        }
    }

    /// 보내기 전 말이 있다(말 끝 판단을 기다리는 중).
    private var hasPendingSpeech: Bool {
        !isMuted && !heard.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// 읽기 시작: 인식 작업을 새로 시작하고 큰 소리 시각도 비운다. 그래서 끼어들기의 두 조건(글·큰 소리)은
    /// 읽기 시작 뒤에 들어온 소리로만 채워진다(읽기 전 말이 끼어들기로 잘못 잡히지 않는다).
    private func beginSpeakingTurn() {
        isSpeaking = true
        resetHeard()
        resetLoudness()
        resetVoiceOnset()
        lastHeardWhileSpeaking = nil
        restartRecognition()
    }

    private func endSpeakingTurn() {
        let spoke = isSpeaking
        clearSpeech()
        if spoke {
            resetHeard()
            restartRecognition()
        }
        guard isRunning else { return }
        onEvent?(.speakingFinished)
    }

    /// replayingSince: 끼어들기로 끊을 때만 준다(새 인식 작업이 끼어든 말의 첫마디부터 듣는다). 앱이 멈춘 읽기는 그냥 새로 듣는다.
    private func cutSpeech(replayingSince since: TimeInterval? = nil) {
        speakingID += 1
        server?.cancelAll()
        backend.stopSpeaking()
        let spoke = isSpeaking
        clearSpeech()
        if spoke {
            resetHeard()
            restartRecognition(replayingSince: since)
        }
    }

    private func clearSpeech() {
        isSpeaking = false
        queue = []
        speakingSentence = nil
        voicedSentence = nil
        isVoicePlaying = false
        voiceGapTimer?.cancel()
        voiceGapTimer = nil
        speechInputFinished = false
        splitter = SpeakableSentenceSplitter()
        speakLevel = 0
        lastHeardWhileSpeaking = nil
        cutByBargeIn = nil
        resetVoiceOnset()
    }

    /// 읽는 중이나 생각 중 소리를 트는 중에 사용자가 말했다. 생각 중 소리는 멈추고, 통화가 다시 기다림에 들어갈 때(setThinking)까지 틀지 않는다.
    /// 생각 중 소리를 트는 중(Hermes 목소리는 나지 않음)이면 보통 말소리 문턱으로, 아니면 끼어들기 문턱·길이로 본다.
    private func checkBargeIn(now: TimeInterval) {
        guard isSpeaking || isCuePlaying, !isMuted,
              let heardAt = lastHeardWhileSpeaking, now - heardAt <= Self.bargeInTextWindow else { return }
        let replay: TimeInterval
        if isCuePlaying {
            guard let onset = speechOnsetAt, let lastSpeechAt, now - lastSpeechAt <= Self.bargeInTextWindow else { return }
            replay = replayStart(onset: onset)
        } else {
            guard let loudSince, now - loudSince >= Self.bargeInDuration else { return }
            replay = replayStart(loudSince: loudSince)
        }
        thinkingRequested = false
        if isSpeaking {
            let cut = (sentences: [speakingSentence].compactMap { $0 } + queue, splitter: splitter, finished: speechInputFinished)
            cutSpeech(replayingSince: replay)
            guard isRunning else { return }
            updateCue(afterBargeIn: true)
            cutByBargeIn = cut
        } else {
            // 읽을 것 없이 생각 중 소리만 트는 중이었다: 소리를 멈추고 끼어든 말의 첫마디부터 새로 듣는다.
            updateCue(afterBargeIn: true)
            resetHeard()
            lastHeardWhileSpeaking = nil
            restartRecognition(replayingSince: replay)
            guard isRunning else { return }
        }
        onEvent?(.bargeIn)
    }

    // MARK: 생각 중 소리

    private var shouldPlayCue: Bool {
        isRunning && thinkingRequested && thinkingCue != nil && !isMuted && voicedSentence == nil && !hasPendingSpeech
            && !isStartSoundPlaying
    }

    // MARK: 통화 시작 소리

    private func playStartSound() {
        guard isRunning, !isMuted, let sound = startSound else { return }
        startSoundID += 1
        let id = startSoundID
        isStartSoundPlaying = true
        startSoundRecognitionID = recognitionID
        let ended: @MainActor () -> Void = { [weak self] in
            guard let self, id == self.startSoundID else { return }
            self.stopStartSound(listenAfresh: true)
        }
        startSoundTimer = clock.schedule(after: Self.startSoundMaxDuration, ended)
        backend.playStartSound(sound, onFinish: ended)
    }

    /// 통화 시작 소리를 멈춘다(다 들림·음소거). 다 들렸으면 그동안의 인식 작업을 새로 시작해 받아쓴 글(시작 소리)을 버린다.
    private func stopStartSound(listenAfresh: Bool) {
        guard isStartSoundPlaying else { return }
        startSoundID += 1
        isStartSoundPlaying = false
        startSoundTimer?.cancel()
        startSoundTimer = nil
        backend.stopStartSound()
        let gatedTask = startSoundRecognitionID == recognitionID
        startSoundRecognitionID = nil
        // 끝자락에 말을 시작했으면(보통 말소리가 아직 이어짐) 그 첫마디부터 새 작업에 다시 넣는다.
        let replay = speechOnsetAt.map { replayStart(onset: $0) }
        resetLoudness()
        resetVoiceOnset()
        if listenAfresh, gatedTask, isRunning, !isMuted {
            resetHeard()
            restartRecognition(replayingSince: replay)
        }
        updateCue()
    }

    /// 지금 틀어야 하는지 다시 보고 틀거나 멈춘다.
    /// 틀기 시작하면(읽는 차례 밖) 끼어들기의 큰 소리·첫마디 시각을 비워, 그 뒤에 들어온 소리로만 끼어들기를 판단한다.
    /// 멈출 때 트는 동안의 인식 작업이 그대로면 새로 시작한다(버린 글이 다음 자막에 붙지 않게). 끼어들기는 스스로 새로 시작한다.
    private func updateCue(afterBargeIn: Bool = false) {
        let play = shouldPlayCue
        guard play != isCuePlaying else { return }
        isCuePlaying = play
        if play, let cue = thinkingCue {
            backend.startCue(cue)
            cueRecognitionID = recognitionID
            // 보통 말소리 문턱은 트는 동안의 소리로만 판단한다(앞서 Hermes가 읽던 소리의 울림을 세지 않게).
            speechOnsetAt = nil
            lastSpeechAt = nil
            if !isSpeaking {
                resetLoudness()
                resetVoiceOnset()
                lastHeardWhileSpeaking = nil
            }
            return
        }
        backend.stopCue()
        let gatedTask = cueRecognitionID == recognitionID
        cueRecognitionID = nil
        if gatedTask, !afterBargeIn, !isSpeaking, !isMuted, isRunning {
            resetHeard()
            lastHeardWhileSpeaking = nil
            restartRecognition()
        }
    }

    /// 끼어들기를 알아채기까지 들은 말(첫마디)은 읽는 중의 인식 작업에서 버려졌다: 첫마디가 시작되기 조금 전부터의 소리를
    /// 새 작업에 다시 넣어, 첫마디부터 보통 말처럼 자막·말 끝 판단으로 가게 한다. 시작이 오래됐으면(소음·울림) 마지막 조금만 넣는다.
    /// 모아 둔 길이·음소거를 푼 때보다 앞으로는 가지 않는다.
    private func replayStart(loudSince: TimeInterval) -> TimeInterval {
        replayStart(onset: min(voiceOnsetAt ?? loudSince, loudSince))
    }

    private func replayStart(onset: TimeInterval) -> TimeInterval {
        let now = clock.now
        let start = now - onset > Self.staleOnsetAge ? now - Self.staleReplayDuration : onset - Self.bargeInLeadIn
        return max(start, now - MicPreroll.maxDuration, unmutedAt)
    }

    // MARK: 정리

    private func interrupt(_ reason: VoiceCallInterruption) {
        guard isRunning else { return }
        teardown()
        onEvent?(.interrupted(reason))
    }

    private func teardown() {
        generation += 1
        recognitionID += 1
        speakingID += 1
        retryTimer?.cancel()
        retryTimer = nil
        if isCuePlaying { backend.stopCue() }
        isCuePlaying = false
        thinkingRequested = false
        cueRecognitionID = nil
        if isStartSoundPlaying { backend.stopStartSound() }
        isStartSoundPlaying = false
        startSoundID += 1
        startSoundRecognitionID = nil
        startSoundTimer?.cancel()
        startSoundTimer = nil
        server?.cancelAll()
        backend.stopSpeaking()
        backend.stopAudio()
        resetHeard()
        clearSpeech()
        isRunning = false
        isMuted = false
        micLevel = 0
        quickFailures = 0
        resetLoudness()
        resetVoiceOnset()
        taskReplay = nil
        unmutedAt = -.infinity
        lastMicSampleAt = nil
        smoothedSampleInterval = Self.levelInterval
        levelSampleInterval = Self.levelInterval
        lastMicPublish = -.infinity
        lastSpeakPublish = -.infinity
    }
}

// MARK: - 실제 시계

@MainActor
final class SystemVoiceCallClock: VoiceCallClock {
    /// 마이크 탭(오디오 스레드)도 같은 시계로 버퍼 시각을 단다.
    nonisolated static var uptime: TimeInterval { ProcessInfo.processInfo.systemUptime }
    var now: TimeInterval { Self.uptime }

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> VoiceCallTimer {
        let task = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            action()
        }
        return VoiceCallTimer { task.cancel() }
    }
}

// MARK: - 실제 오디오(기기에서만 확인할 수 있는 얇은 층)

/// 인식 요청이 받는 마이크 소리(SFSpeechAudioBufferRecognitionRequest). 테스트는 가짜로 순서를 본다.
protocol MicAudioSink: AnyObject {
    func append(_ buffer: AVAudioPCMBuffer)
    func endAudio()
}

extension SFSpeechAudioBufferRecognitionRequest: MicAudioSink {}

/// 끼어들기용 마이크 앞 소리: 최근 maxDuration초 동안 탭이 준 버퍼의 사본(끝 시각과 함께). 길이와 개수 둘 다 묶어 메모리가 정해진다.
/// 잠금은 쓰는 쪽(RecognitionFeed)이 한다.
struct MicPreroll {
    /// 모아 두는 길이(초). 끼어들기로 다시 넣는 소리도 이보다 앞으로 가지 않는다.
    static let maxDuration: TimeInterval = 1.5
    /// 아주 짧은 버퍼가 와도 개수로 묶는다(실기기 탭은 약 0.02~0.1초 버퍼라 1.5초에 15~75개).
    static let maxChunks = 128

    private var chunks: [(end: TimeInterval, length: TimeInterval, format: AVAudioFormat, buffer: AVAudioPCMBuffer)] = []
    private(set) var duration: TimeInterval = 0
    var count: Int { chunks.count }

    /// 탭 버퍼를 복사해 넣는다(탭이 버퍼를 다시 쓸 수 있다). 오래된 것부터 버려 maxDuration·maxChunks를 넘지 않게 한다.
    mutating func add(_ buffer: AVAudioPCMBuffer, endingAt end: TimeInterval) {
        guard buffer.frameLength > 0, buffer.format.sampleRate > 0, let copy = Self.copy(buffer) else { return }
        let length = Double(buffer.frameLength) / buffer.format.sampleRate
        chunks.append((end, length, buffer.format, copy))
        duration += length
        while chunks.count > Self.maxChunks || (chunks.count > 1 && duration > Self.maxDuration + 1e-6) {
            duration -= chunks.removeFirst().length
        }
        if chunks.isEmpty { duration = 0 }
    }

    /// since 시각이 든 버퍼부터 끝까지(오래된 순). 마지막 버퍼와 형식이 다른 것(경로 변경 전)은 넣지 않는다.
    func buffers(since: TimeInterval) -> [AVAudioPCMBuffer] {
        guard let format = chunks.last?.format else { return [] }
        return chunks.filter { $0.end > since && $0.format == format }.map(\.buffer)
    }

    mutating func removeAll() {
        chunks.removeAll()
        duration = 0
    }

    private static func copy(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return nil }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        guard source.count == target.count else { return nil }
        for (from, to) in zip(source, target) {
            guard let fromData = from.mData, let toData = to.mData else { return nil }
            memcpy(toData, fromData, Int(min(from.mDataByteSize, to.mDataByteSize)))
        }
        return copy
    }
}

/// 마이크 탭(오디오 스레드)이 지금 인식 요청에 소리를 넣고, 끼어들기용 앞 소리(MicPreroll)를 모은다. 인식 작업을 바꿔도 탭은 그대로 둔다.
/// 요청 바꾸기와 앞 소리 넣기는 한 잠금 안에서 한다: 탭은 버퍼를 모으면서 같은 잠금 안에서 넣을 요청을 고르므로,
/// 버퍼 하나는 새 요청에 (다시 넣기로든 실시간으로든) 많아야 한 번, 시각 순서대로 들어간다.
final class RecognitionFeed: @unchecked Sendable {
    private let lock = NSLock()
    private var request: MicAudioSink?
    private var preroll = MicPreroll()
    private var muted = false

    /// 새 요청으로 바꾸고 앞 요청을 돌려준다(앞 요청은 부르는 쪽이 닫는다). since가 있으면 그 시각부터 모아 둔 소리를 새 요청에 먼저 넣는다.
    @discardableResult
    func replace(with new: MicAudioSink?, replayingSince since: TimeInterval? = nil) -> MicAudioSink? {
        lock.withLock {
            let old = request
            request = new
            if let new, let since {
                for buffer in preroll.buffers(since: since) { new.append(buffer) }
            }
            return old
        }
    }

    /// 탭 스레드. end = 버퍼가 들어온 시각(VoiceCallClock과 같은 시계).
    func append(_ buffer: AVAudioPCMBuffer, endingAt end: TimeInterval) {
        let target = lock.withLock { () -> MicAudioSink? in
            if !muted { preroll.add(buffer, endingAt: end) }
            return request
        }
        target?.append(buffer)
    }

    /// 음소거 동안의 소리는 모으지 않고, 음소거 전에 모은 것도 버린다(음소거를 푼 뒤 그 앞 소리가 다시 들어가지 않게).
    func setMuted(_ muted: Bool) {
        lock.withLock {
            self.muted = muted
            preroll.removeAll()
        }
    }

    /// 모아 둔 앞 소리를 버린다(통화 끝·탭 형식이 바뀜). 음소거 상태는 그대로 둔다.
    func clear() {
        lock.withLock { preroll.removeAll() }
    }

    var prerollDuration: TimeInterval { lock.withLock { preroll.duration } }
}

/// 문장 하나의 재생. 합성기가 준 버퍼를 플레이어 노드에 넣고, 끝 표시(길이 0 버퍼)를 받은 뒤 모두 들리면 onFinish를 한 번 부른다.
/// 합성기가 끝 표시를 주지 않는 경우에 대비해, 재생이 따라잡은 뒤 새 버퍼가 한동안 없으면 끝난 것으로 본다(감시 타이머).
/// 플레이어 호출(scheduleBuffer)과 끊기(cancel → player.stop)는 모두 메인에서 한다: 끊은 뒤에 앞 문장 버퍼가 들어가 다음 문장 앞에서
/// 들리는 일이 없고, 플레이어 호출이 한 스레드로 모인다(AVAudioPlayerNode.h 권고). 형식 바꾸기만 합성기 스레드에서 한다.
private final class SpeechPlayback: @unchecked Sendable {
    private static let startTimeout: TimeInterval = 4
    /// 끝 표시가 정상 경로라, 이 시간은 끝 표시가 빠진 드문 경우의 빈틈일 뿐이다. 느린 고품질 목소리가 문장 중간에 잠깐 멈춰도 자르지 않게 넉넉히 둔다.
    private static let idleTimeout: TimeInterval = 2.5

    private let lock = NSLock()
    private let player: AVAudioPlayerNode
    private let format: AVAudioFormat
    private let onStart: @Sendable () -> Void
    private let onFinish: @Sendable () -> Void
    private var started = false
    /// 합성기 스레드에서만 쓴다(콜백은 차례대로 온다).
    private var converter: AVAudioConverter?
    private var scheduled = 0
    private var played = 0
    private var ended = false
    private var done = false
    private var activity = 0

    /// armsStartWatchdog: 합성기 경로는 첫 버퍼가 안 오는 경우에 대비해 켠다. 서버 음성은 바꾸기가 끝나면 예약과 끝 표시를 한 번에 하므로
    /// 켜지 않는다(긴 조각의 바꾸기가 4초를 넘어도 문장을 건너뛰지 않게).
    /// onStart: 첫 버퍼를 플레이어에 넣은 때 한 번(메인). 플레이어는 이미 돌고 있어 곧바로 들린다(자막을 이때 보인다).
    init(player: AVAudioPlayerNode, format: AVAudioFormat, armsStartWatchdog: Bool = true,
         onStart: @escaping @Sendable () -> Void = {}, onFinish: @escaping @Sendable () -> Void) {
        self.player = player
        self.format = format
        self.onStart = onStart
        self.onFinish = onFinish
        if armsStartWatchdog { armWatchdog(after: Self.startTimeout) }
    }

    /// 합성기 콜백(합성기 스레드, 차례대로). 바꾼 버퍼와 끝 표시는 받은 순서대로 메인 큐에 넣는다.
    func receive(_ buffer: AVAudioBuffer) {
        guard let pcm = buffer as? AVAudioPCMBuffer, !isDone else { return }
        if pcm.frameLength == 0 {
            // 표본 빈도를 바꾸는 중이면 변환기에 남은 꼬리를 마저 꺼낸다.
            if let tail = flushConverter() { DispatchQueue.main.async { self.schedule(tail) } }
            DispatchQueue.main.async { self.markEnded() }
            return
        }
        guard let output = convert(pcm) else { return }
        DispatchQueue.main.async { self.schedule(output) }
    }

    /// 서버 음성: 받은 소리를 플레이어 형식 PCM으로 바꿔(작업 스레드) 메인에서 예약하고 끝 표시를 한다.
    /// 바꿀 수 없으면 이 재생을 닫고(감시 타이머가 끝을 알리지 않게) onFailure를 부른다(아무 스레드).
    func receive(serverAudio audio: ServerAudio, onFailure: @escaping @Sendable () -> Void) {
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            guard !isDone else { return }
            do {
                let pcm = try ServerSpeechDecoder.pcm(from: audio, format: format)
                DispatchQueue.main.async {
                    self.schedule(pcm)
                    self.markEnded()
                }
            } catch {
                let failed = lock.withLock { () -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if failed { onFailure() }
            }
        }
    }

    /// 메인에서 부른다. 이후 메인 큐에 남은 버퍼는 넣지 않는다.
    func cancel() {
        lock.withLock { done = true }
    }

    private var isDone: Bool { lock.withLock { done } }

    /// 메인. 끊겼으면 넣지 않는다(끊기도 메인이라 사이에 끼어들 틈이 없다).
    private func schedule(_ output: AVAudioPCMBuffer) {
        let (proceed, first) = lock.withLock { () -> (Bool, Bool) in
            guard !done else { return (false, false) }
            scheduled += 1
            activity += 1
            defer { started = true }
            return (true, !started)
        }
        guard proceed else { return }
        player.scheduleBuffer(output, completionCallbackType: .dataPlayedBack) { [self] _ in
            let caughtUp = lock.withLock { () -> Bool in
                played += 1
                return played >= scheduled && !ended
            }
            if caughtUp { armWatchdog(after: Self.idleTimeout) }
            finishIfDone()
        }
        if first { onStart() }
    }

    private func markEnded() {
        lock.withLock { ended = true }
        finishIfDone()
    }

    private func armWatchdog(after delay: TimeInterval) {
        let mark = lock.withLock { activity }
        DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            let stalled = self.lock.withLock { () -> Bool in
                guard !self.done, !self.ended, self.activity == mark, self.played >= self.scheduled else { return false }
                self.ended = true
                return true
            }
            guard stalled else { return }
            #if DEBUG
            voiceCallLog.debug("speech watchdog ended a sentence without the end buffer (scheduled=\(mark))")
            #endif
            self.finishIfDone()
        }
    }

    private func finishIfDone() {
        let fire = lock.withLock { () -> Bool in
            guard !done, ended, played >= scheduled else { return false }
            done = true
            return true
        }
        if fire { onFinish() }
    }

    /// 합성기 버퍼(Int16일 수 있음)를 플레이어 형식(Float32)으로 바꾼다. 상태를 이어 가며 바꾼다(.noDataNow).
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format == format { return buffer }
        if converter?.inputFormat != buffer.format { converter = AVAudioConverter(from: buffer.format, to: format) }
        guard let converter else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        return status == .error || output.frameLength == 0 ? nil : output
    }

    /// 문장 끝: 변환기(표본 빈도 변환)가 붙들고 있는 마지막 몇 ms를 .endOfStream으로 꺼낸다.
    private func flushConverter() -> AVAudioPCMBuffer? {
        guard let converter, converter.inputFormat.sampleRate != format.sampleRate,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096) else { return nil }
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            inputStatus.pointee = .endOfStream
            return nil
        }
        converter.reset()
        return status == .error || output.frameLength == 0 ? nil : output
    }
}

@MainActor
final class SystemVoiceCallBackend: VoiceCallAudioBackend {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private let synthesizer = AVSpeechSynthesizer()
    private let feed = RecognitionFeed()
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private var playerFormat: AVAudioFormat?
    private var task: SFSpeechRecognitionTask?
    private var playback: SpeechPlayback?
    /// 생각 중 소리·통화 시작 소리 플레이어(읽기 플레이어와 같은 엔진·같은 믹서). 지금 트는 생각 중 소리와 읽어 둔 소리 파일.
    private var cuePlayer: AVAudioPlayerNode?
    private var playingCue: ThinkingCue?
    private var soundBuffers: [URL: AVAudioPCMBuffer] = [:]
    /// 생각 중 소리 크기(0~1). 소리 파일 자체도 작게(최고 약 -16 dBFS) 만들어져 있어 읽기보다 확실히 작다.
    private static let cueVolume: Float = 0.6
    /// 생각 중 소리 플레이어가 믹서에 이어진 형식. 처음은 소리 파일 형식(44.1kHz 모노)이고, 다른 형식의 파일이면 틀기 전에 다시 잇는다.
    private var cueFormat = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 1)!
    private var observers: [NSObjectProtocol] = []
    private var onMicLevel: (@Sendable (Float, TimeInterval) -> Void)?
    private var onSpeakLevel: (@Sendable (Float) -> Void)?
    private var deactivateRetry: Task<Void, Never>?
    /// 엔진이 (경로 변경으로) 잠시 멈춘 동안 미뤄 둔 문장 읽기.
    private var pendingSpeak: Task<Void, Never>?
    /// 엔진이 다시 켜지기를 기다리는 시간: retryInterval × maxSpeakRetries.
    private static let speakRetryInterval: Duration = .milliseconds(200)
    private static let maxSpeakRetries = 10

    init() {
        // 합성 소리는 write로 받아 우리 엔진에서 튼다. 합성기가 세션을 따로 건드리지 않게 한다.
        synthesizer.usesApplicationAudioSession = true
        synthesizer.mixToTelephonyUplink = false
    }

    func requestPermissions() async -> Bool { await SystemSpeechBackend.requestSpeechAndMicPermissions() }

    func startAudio(onMicLevel: @escaping @Sendable (Float, TimeInterval) -> Void,
                    onSpeakLevel: @escaping @Sendable (Float) -> Void,
                    onInterruption: @escaping @Sendable (VoiceCallInterruption) -> Void) throws {
        guard let recognizer, recognizer.isAvailable else { throw DictationError.recognizerUnavailable }
        deactivateRetry?.cancel()
        deactivateRetry = nil
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.defaultToSpeaker, .allowBluetoothHFP])
        try session.setActive(true)

        let engine = AVAudioEngine()
        self.engine = engine
        self.onMicLevel = onMicLevel
        self.onSpeakLevel = onSpeakLevel
        do {
            // 에코 제거: 입력 노드에 켜면 같은 엔진의 출력이 기준 신호가 된다(D1).
            try engine.inputNode.setVoiceProcessingEnabled(true)
            try installMicTap(on: engine)

            let player = AVAudioPlayerNode()
            engine.attach(player)
            let format = Self.speechFormat(for: AVSpeechSynthesisVoice(language: "ko-KR"))
            engine.connect(player, to: engine.mainMixerNode, format: format)
            self.player = player
            playerFormat = format
            let cuePlayer = AVAudioPlayerNode()
            engine.attach(cuePlayer)
            engine.connect(cuePlayer, to: engine.mainMixerNode, format: cueFormat)
            cuePlayer.volume = Self.cueVolume
            self.cuePlayer = cuePlayer
            installLevelTap(on: engine)
            engine.prepare()
            try engine.start()
            player.play()
        } catch {
            stopAudio()
            throw error
        }
        observe(engine: engine, onInterruption: onInterruption)
    }

    func startRecognition(replayingSince since: TimeInterval?, onEvent: @escaping @Sendable (DictationEvent) -> Void) throws {
        guard let recognizer, recognizer.isAvailable else { throw DictationError.recognizerUnavailable }
        endRecognition()   // 앞 요청을 먼저 닫는다: 모아 둔 소리가 두 요청에 들어가지 않는다
        let request = SystemSpeechBackend.makeRequest(for: recognizer)
        // 작업을 먼저 만든 뒤 소리를 넣는다(다시 넣는 소리가 작업이 생기기 전 요청에 쌓이지 않게).
        task = recognizer.recognitionTask(with: request, resultHandler: SystemSpeechBackend.makeResultHandler(onEvent))
        feed.replace(with: request, replayingSince: since)
    }

    func setInputMuted(_ muted: Bool) {
        feed.setMuted(muted)
        engine?.inputNode.isVoiceProcessingInputMuted = muted
    }

    func speak(_ text: String, voiceIdentifier: String?, rate: Float, onStart: @escaping @MainActor () -> Void,
               onFinish: @escaping @MainActor () -> Void) {
        pendingSpeak?.cancel()
        pendingSpeak = nil
        speak(text, voiceIdentifier: voiceIdentifier, rate: rate, attempt: 0, onStart: onStart, onFinish: onFinish)
    }

    private func speak(_ text: String, voiceIdentifier: String?, rate: Float, attempt: Int,
                       onStart: @escaping @MainActor () -> Void, onFinish: @escaping @MainActor () -> Void) {
        let finish: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { onFinish() } }
        }
        let start: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { onStart() } }
        }
        guard let engine, let player else {
            finish()  // 통화가 끝났다: VoiceCallAudio가 번호로 무시한다
            return
        }
        guard engine.isRunning else {
            // 경로 변경으로 엔진이 다시 켜지는 중일 수 있다: 이 문장을 건너뛰지 말고 잠시 뒤 다시 시도한다.
            // 끝내 안 켜지면 경로 변경 처리가 통화를 끝낸다(.audioEngine). 그래도 남아 있으면 이 문장만 건너뛴다.
            guard attempt < Self.maxSpeakRetries else {
                finish()
                return
            }
            pendingSpeak = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.speakRetryInterval)
                guard !Task.isCancelled, let self else { return }
                self.speak(text, voiceIdentifier: voiceIdentifier, rate: rate, attempt: attempt + 1,
                           onStart: onStart, onFinish: onFinish)
            }
            return
        }
        let voice = voiceIdentifier.flatMap(AVSpeechSynthesisVoice.init(identifier:))
            ?? AVSpeechSynthesisVoice(language: "ko-KR")
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        utterance.rate = rate
        let format = Self.speechFormat(for: voice)
        if format != playerFormat {
            // 목소리마다 표본 빈도가 다르다. 문장 사이(플레이어가 쉬는 동안)에만 다시 잇는다.
            player.stop()
            engine.connect(player, to: engine.mainMixerNode, format: format)
            playerFormat = format
        }
        if !player.isPlaying {
            // 끊긴 뒤라면 플레이어에 남은 것이 없게 비우고 시작한다.
            player.reset()
            player.play()
        }
        let playback = SpeechPlayback(player: player, format: format, onStart: start, onFinish: finish)
        self.playback = playback
        synthesizer.write(utterance, toBufferCallback: Self.makeBufferCallback(playback))
    }

    func play(_ audio: ServerAudio, onStart: @escaping @MainActor () -> Void, onFinish: @escaping @MainActor (Bool) -> Void) {
        pendingSpeak?.cancel()
        pendingSpeak = nil
        play(audio, attempt: 0, onStart: onStart, onFinish: onFinish)
    }

    private func play(_ audio: ServerAudio, attempt: Int, onStart: @escaping @MainActor () -> Void,
                      onFinish: @escaping @MainActor (Bool) -> Void) {
        let finish: @Sendable (Bool) -> Void = { played in
            DispatchQueue.main.async { MainActor.assumeIsolated { onFinish(played) } }
        }
        let start: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { onStart() } }
        }
        guard let engine, let player, let format = playerFormat else {
            finish(false)  // 통화가 끝났다: VoiceCallAudio가 번호로 무시한다
            return
        }
        guard engine.isRunning else {
            // 경로 변경(이어폰·블루투스)으로 엔진이 다시 켜지는 중: 받은 소리를 버리지 않고 speak와 같은 간격으로 기다렸다 튼다.
            // 끝내 안 켜지면 그 문장은 기본 음성으로(false). 그 사이 끊기면(stopSpeaking) 기다림도 취소된다.
            guard attempt < Self.maxSpeakRetries else {
                finish(false)
                return
            }
            pendingSpeak = Task { @MainActor [weak self] in
                try? await Task.sleep(for: Self.speakRetryInterval)
                guard !Task.isCancelled, let self else { return }
                self.play(audio, attempt: attempt + 1, onStart: onStart, onFinish: onFinish)
            }
            return
        }
        if !player.isPlaying {
            player.reset()
            player.play()
        }
        // 지금 플레이어 연결 형식으로 바꿔 넣는다(다시 잇지 않는다): 합성 소리와 같은 노드·같은 형식이라 에코 제거가 그대로 지운다.
        let playback = SpeechPlayback(player: player, format: format, armsStartWatchdog: false, onStart: start,
                                      onFinish: { finish(true) })
        self.playback = playback
        playback.receive(serverAudio: audio, onFailure: { finish(false) })
    }

    func stopSpeaking() {
        pendingSpeak?.cancel()
        pendingSpeak = nil
        playback?.cancel()
        playback = nil
        synthesizer.stopSpeaking(at: .immediate)
        player?.stop()
    }

    func startCue(_ cue: ThinkingCue) {
        // 엔진이 경로 변경으로 잠시 멈춰 있으면 기억만 해 두고, 다시 켜질 때(recoverEngine) 튼다.
        playingCue = cue
        guard let engine, let cuePlayer, engine.isRunning, let buffer = soundBuffer(cue.url()) else { return }
        prepareCuePlayer(cuePlayer, for: buffer, on: engine)
        cuePlayer.scheduleBuffer(buffer, at: nil, options: .loops)
        cuePlayer.play()
    }

    func stopCue() {
        playingCue = nil
        cuePlayer?.stop()
    }

    func playStartSound(_ sound: CallStartSound, onFinish: @escaping @MainActor () -> Void) {
        let finish: @Sendable () -> Void = {
            DispatchQueue.main.async { MainActor.assumeIsolated { onFinish() } }
        }
        guard let engine, let cuePlayer, engine.isRunning, let buffer = soundBuffer(sound.url()) else {
            finish()
            return
        }
        playingCue = nil
        prepareCuePlayer(cuePlayer, for: buffer, on: engine)
        cuePlayer.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { _ in finish() }
        cuePlayer.play()
    }

    /// 생각 중 소리를 트는 중이면 건드리지 않는다.
    func stopStartSound() {
        guard playingCue == nil else { return }
        cuePlayer?.stop()
    }

    /// 앞 소리를 비우고, 소리 파일 형식이 연결 형식과 다르면 다시 잇는다(플레이어가 멈춘 동안).
    private func prepareCuePlayer(_ cuePlayer: AVAudioPlayerNode, for buffer: AVAudioPCMBuffer, on engine: AVAudioEngine) {
        cuePlayer.stop()
        if buffer.format != cueFormat {
            engine.connect(cuePlayer, to: engine.mainMixerNode, format: buffer.format)
            cueFormat = buffer.format
        }
    }

    /// 소리 파일을 한 번만 읽어 둔다(파일 처리 형식 그대로).
    private func soundBuffer(_ url: URL?) -> AVAudioPCMBuffer? {
        guard let url else { return nil }
        if let cached = soundBuffers[url] { return cached }
        guard let file = try? AVAudioFile(forReading: url), file.length > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)),
              (try? file.read(into: buffer)) != nil, buffer.frameLength > 0 else { return nil }
        soundBuffers[url] = buffer
        return buffer
    }

    func stopAudio() {
        stopSpeaking()
        stopCue()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers = []
        endRecognition()
        feed.setMuted(false)   // 모아 둔 앞 소리도 버린다
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.mainMixerNode.removeTap(onBus: 0)
            if engine.isRunning { engine.stop() }
            try? engine.inputNode.setVoiceProcessingEnabled(false)
            if let player { engine.detach(player) }
            if let cuePlayer { engine.detach(cuePlayer) }
        }
        engine = nil
        player = nil
        cuePlayer = nil
        playerFormat = nil
        onMicLevel = nil
        onSpeakLevel = nil
        deactivateSession()
    }

    // MARK: 도우미

    private func endRecognition() {
        feed.replace(with: nil)?.endAudio()
        task?.cancel()
        task = nil
    }

    private func installMicTap(on engine: AVAudioEngine) throws {
        guard let onMicLevel else { return }
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else { throw DictationError.recognizerUnavailable }
        input.removeTap(onBus: 0)
        feed.clear()   // 형식이 바뀌었을 수 있다: 앞 형식의 소리를 새 요청에 넣지 않는다
        input.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.makeMicTap(feed: feed, onLevel: onMicLevel))
    }

    /// 믹서에는 플레이어(읽기)와 생각 중 소리만 들어온다: 믹서 출력의 크기 = Hermes 목소리 크기(생각 중 소리를 트는 동안은 VoiceCallAudio가 세지 않는다). 형식은 지금 믹서 출력을 따른다(경로 변경 뒤 다시 단다).
    private func installLevelTap(on engine: AVAudioEngine) {
        guard let onSpeakLevel else { return }
        let mixer = engine.mainMixerNode
        mixer.removeTap(onBus: 0)
        mixer.installTap(onBus: 0, bufferSize: 1024, format: nil, block: Self.makeLevelTap(onSpeakLevel))
    }

    /// 경로 변경(이어폰·블루투스 HFP 등) 뒤: 마이크 탭·읽기 크기 탭·플레이어 연결을 새 형식에 맞춰 다시 하고 엔진을 다시 켠다.
    private func recoverEngine(_ engine: AVAudioEngine) throws {
        try installMicTap(on: engine)
        installLevelTap(on: engine)
        if let player, let playerFormat {
            player.stop()
            engine.connect(player, to: engine.mainMixerNode, format: playerFormat)
        }
        if let cuePlayer {
            cuePlayer.stop()
            engine.connect(cuePlayer, to: engine.mainMixerNode, format: cueFormat)
        }
        engine.prepare()
        try engine.start()
        player?.play()
        // 트던 생각 중 소리는 새 연결에서 다시 튼다.
        if let playingCue { startCue(playingCue) }
    }

    /// 세션을 풀어 다른 앱 소리를 되돌린다. 아직 busy면 잠시 뒤 몇 번 더 시도한다(그 사이 새 통화가 시작됐으면 그만둔다).
    private func deactivateSession() {
        let session = AVAudioSession.sharedInstance()
        if (try? session.setActive(false, options: .notifyOthersOnDeactivation)) != nil { return }
        deactivateRetry?.cancel()
        deactivateRetry = Task { @MainActor [weak self] in
            for _ in 0..<3 {
                try? await Task.sleep(for: .milliseconds(300))
                // 그 사이 받아쓰기·소리 내어 읽기가 세션을 가져갔으면(분류·모드가 바뀜) 건드리지 않는다.
                guard !Task.isCancelled, let self, self.engine == nil,
                      session.category == .playAndRecord, session.mode == .voiceChat else { return }
                if (try? session.setActive(false, options: .notifyOthersOnDeactivation)) != nil { return }
            }
        }
    }

    private func observe(engine: AVAudioEngine, onInterruption: @escaping @Sendable (VoiceCallInterruption) -> Void) {
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVAudioSession.interruptionNotification,
                               object: AVAudioSession.sharedInstance(), queue: .main) { note in
                guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                      AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
                onInterruption(.audioSession)
            },
            center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification,
                               object: nil, queue: .main) { _ in onInterruption(.mediaServicesReset) },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: .main) { _ in onInterruption(.background) },
            // 경로가 바뀌면(이어폰·블루투스) 엔진이 멈춘다: 탭·연결을 새 형식으로 다시 하고 다시 켠다. 안 되면 통화를 끝낸다.
            center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let engine = self.engine, !engine.isRunning else { return }
                    do {
                        try self.recoverEngine(engine)
                    } catch {
                        onInterruption(.audioEngine)
                    }
                }
            },
        ]
    }

    /// 목소리가 내는 표본 빈도의 Float32 모노 형식(write 버퍼를 이 형식으로 바꿔 튼다).
    private static func speechFormat(for voice: AVSpeechSynthesisVoice?) -> AVAudioFormat {
        let rate = (voice?.audioFileSettings[AVSampleRateKey] as? NSNumber)?.doubleValue ?? 0
        return AVAudioFormat(standardFormatWithSampleRate: rate > 0 ? rate : 22050, channels: 1)!
    }

    // 아래 클로저들은 오디오·합성기 스레드에서 불리므로 MainActor 격리 밖에서 만든다.
    private nonisolated static func makeMicTap(feed: RecognitionFeed, onLevel: @escaping @Sendable (Float, TimeInterval) -> Void)
        -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, _ in
            // 들어온 시각을 SystemVoiceCallClock과 같은 시계로 단다: 모은 소리와 크기 값이 같은 시각을 쓰고,
            // 크기의 시각에는 메인 큐 지연이 끼지 않는다(끼어들기 시작 시각과 비교한다).
            let arrived = SystemVoiceCallClock.uptime
            feed.append(buffer, endingAt: arrived)
            onLevel(decibels(buffer), arrived)
        }
    }

    private nonisolated static func makeLevelTap(_ onLevel: @escaping @Sendable (Float) -> Void)
        -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, _ in onLevel(decibels(buffer)) }
    }

    private nonisolated static func makeBufferCallback(_ playback: SpeechPlayback) -> @Sendable (AVAudioBuffer) -> Void {
        { buffer in playback.receive(buffer) }
    }

    private nonisolated static func decibels(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0 else { return -160 }
        return VoiceCallAudio.rmsDecibels(UnsafeBufferPointer(start: channels[0], count: Int(buffer.frameLength)))
    }
}

#if DEBUG
private let voiceCallLog = Logger(subsystem: "com.bansakdo.hermes", category: "VoiceCall")
#endif

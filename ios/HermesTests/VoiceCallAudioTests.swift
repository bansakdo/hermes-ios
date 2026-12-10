import AVFoundation
import XCTest
@testable import Hermes

@MainActor
private final class FakeClock: VoiceCallClock {
    var now: TimeInterval = 0
    private var entries: [(id: Int, at: TimeInterval, action: @MainActor () -> Void)] = []
    private var nextID = 0

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> VoiceCallTimer {
        nextID += 1
        let id = nextID
        entries.append((id, now + delay, action))
        return VoiceCallTimer { [weak self] in self?.entries.removeAll { $0.id == id } }
    }

    /// 시간을 앞당기며 그 사이에 걸린 일을 차례로 한다.
    func advance(by seconds: TimeInterval) {
        let target = now + seconds
        while let next = entries.filter({ $0.at <= target + 1e-9 }).min(by: { $0.at < $1.at }) {
            entries.removeAll { $0.id == next.id }
            now = max(now, next.at)
            next.action()
        }
        now = target
    }
}

@MainActor
private final class FakeCallBackend: VoiceCallAudioBackend {
    var permissionGranted = true
    var recognitionThrows = false
    private(set) var startAudioCount = 0
    private(set) var stopAudioCount = 0
    private(set) var stopSpeakingCount = 0
    private(set) var recognitionHandlers: [@Sendable (DictationEvent) -> Void] = []
    /// 인식 작업마다 앞에 다시 넣으라고 한 마이크 소리의 시작 시각(nil = 다시 넣지 않음).
    private(set) var replays: [TimeInterval?] = []
    private(set) var spoken: [String] = []
    private(set) var muteCalls: [Bool] = []
    private var finishers: [@MainActor () -> Void] = []
    /// 마이크 크기(dBFS)와 탭이 그 버퍼를 받은 시각.
    var micLevel: (@Sendable (Float, TimeInterval) -> Void)?
    var speakLevel: (@Sendable (Float) -> Void)?
    var interruption: (@Sendable (VoiceCallInterruption) -> Void)?

    func requestPermissions() async -> Bool { permissionGranted }

    func startAudio(onMicLevel: @escaping @Sendable (Float, TimeInterval) -> Void,
                    onSpeakLevel: @escaping @Sendable (Float) -> Void,
                    onInterruption: @escaping @Sendable (VoiceCallInterruption) -> Void) throws {
        startAudioCount += 1
        micLevel = onMicLevel
        speakLevel = onSpeakLevel
        interruption = onInterruption
    }

    func startRecognition(replayingSince since: TimeInterval?,
                          onEvent: @escaping @Sendable (DictationEvent) -> Void) throws {
        if recognitionThrows { throw DictationError.recognizerUnavailable }
        recognitionHandlers.append(onEvent)
        replays.append(since)
    }

    func setInputMuted(_ muted: Bool) { muteCalls.append(muted) }

    /// true(기본)면 문장을 받자마자 소리가 나기 시작한다. false면 startVoice()를 부를 때 시작한다(서버 음성·합성 지연 흉내).
    var startsImmediately = true
    private var starters: [@MainActor () -> Void] = []

    func speak(_ text: String, voiceIdentifier: String?, rate: Float, onStart: @escaping @MainActor () -> Void,
               onFinish: @escaping @MainActor () -> Void) {
        spoken.append(text)
        finishers.append(onFinish)
        if startsImmediately { onStart() } else { starters.append(onStart) }
    }

    func stopSpeaking() {
        stopSpeakingCount += 1
        finishers = []
        playFinishers = []
        starters = []
    }

    /// 기다리던 문장(읽기·서버 소리)의 첫 소리가 플레이어에 들어갔다.
    func startVoice() {
        guard !starters.isEmpty else { return }
        starters.removeFirst()()
    }

    /// 생각 중 소리: 튼 소리 차례와 멈춘 횟수.
    private(set) var cueStarts: [ThinkingCue] = []
    private(set) var cueStops = 0
    private(set) var isCuePlaying = false

    func startCue(_ cue: ThinkingCue) {
        cueStarts.append(cue)
        isCuePlaying = true
    }

    func stopCue() {
        cueStops += 1
        isCuePlaying = false
    }

    /// 통화 시작 소리: 튼 소리 차례와 지금 트는 중인지. finishStartSound()로 다 들린다.
    private(set) var startSounds: [CallStartSound] = []
    private(set) var isStartSoundPlaying = false
    private var startSoundFinisher: (@MainActor () -> Void)?

    func playStartSound(_ sound: CallStartSound, onFinish: @escaping @MainActor () -> Void) {
        startSounds.append(sound)
        isStartSoundPlaying = true
        startSoundFinisher = onFinish
    }

    func stopStartSound() { isStartSoundPlaying = false }

    func finishStartSound() {
        isStartSoundPlaying = false
        startSoundFinisher?()
        startSoundFinisher = nil
    }

    func stopAudio() { stopAudioCount += 1 }

    /// 서버 소리: 통화 엔진의 플레이어 노드에 예약된 것(실제 백엔드는 PCM으로 바꿔 같은 노드에 넣는다).
    private(set) var played: [ServerAudio] = []
    private var playFinishers: [@MainActor (Bool) -> Void] = []
    /// false면 바꿀 수 없는 소리처럼 바로 onFinish(false).
    var playable = true

    func play(_ audio: ServerAudio, onStart: @escaping @MainActor () -> Void, onFinish: @escaping @MainActor (Bool) -> Void) {
        played.append(audio)
        guard playable else { onFinish(false); return }
        playFinishers.append(onFinish)
        if startsImmediately { onStart() } else { starters.append(onStart) }
    }

    var playedTexts: [String] { played.map { String(decoding: $0.data, as: UTF8.self) } }

    /// 지금 트는 서버 소리가 다 들렸다.
    func finishPlaying() {
        guard !playFinishers.isEmpty else { return }
        playFinishers.removeFirst()(true)
    }

    /// 지금 읽는 문장이 다 들렸다.
    func finishSentence() {
        guard !finishers.isEmpty else { return }
        finishers.removeFirst()()
    }

    /// 마지막(지금) 인식 작업에서 결과가 온다. task를 주면 그 번째 작업(0부터)에서 온다.
    func recognize(_ event: DictationEvent, task: Int? = nil) {
        let handler = task.map { recognitionHandlers[$0] } ?? recognitionHandlers.last!
        handler(event)
    }

    var recognitionCount: Int { recognitionHandlers.count }
}

@MainActor
final class VoiceCallAudioTests: XCTestCase {
    private var clock: FakeClock!
    private var backend: FakeCallBackend!
    private var audio: VoiceCallAudio!
    private var events: [VoiceCallAudioEvent] = []

    private var utterances: [String] {
        events.compactMap { if case .utterance(let text) = $0 { text } else { nil } }
    }

    override func setUp() async throws {
        clock = FakeClock()
        backend = FakeCallBackend()
        audio = VoiceCallAudio(backend: backend, clock: clock)
        events = []
        audio.onEvent = { [unowned self] in self.events.append($0) }
    }

    private func settle() async { for _ in 0..<5 { await Task.yield() } }

    private func say(_ text: String, task: Int? = nil) async {
        backend.recognize(.partial(text), task: task)
        await settle()
    }

    /// at: 탭이 버퍼를 받은 시각(기본 = 지금). 메인 큐가 늦게 받은 크기 값을 흉내 낼 때 앞 시각을 준다.
    private func mic(_ db: Float, at: TimeInterval? = nil) async {
        backend.micLevel?(db, at ?? clock.now)
        await settle()
    }

    // MARK: 시작

    func testStartOpensAudioThenListens() async throws {
        try await audio.start()
        XCTAssertTrue(audio.isRunning)
        XCTAssertEqual(backend.startAudioCount, 1)
        XCTAssertEqual(backend.recognitionCount, 1)
    }

    func testPermissionDeniedThrowsWithoutAudio() async {
        backend.permissionGranted = false
        do {
            try await audio.start()
            XCTFail("권한이 없으면 던진다")
        } catch {
            XCTAssertEqual(error as? DictationError, .permissionDenied)
        }
        XCTAssertEqual(backend.startAudioCount, 0)
        XCTAssertFalse(audio.isRunning)
    }

    func testRecognizerUnavailableAtStartCleansUp() async {
        backend.recognitionThrows = true
        do {
            try await audio.start()
            XCTFail("인식기가 없으면 던진다")
        } catch {}
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(backend.stopAudioCount, 1)
    }

    // MARK: 말 끝 판단

    func testDefaultEndpointIsOnePointFiveSeconds() async throws {
        try await audio.start()
        await say("안녕하세요")
        XCTAssertEqual(events, [.partial("안녕하세요")])
        XCTAssertEqual(audio.transcript, "안녕하세요")
        clock.advance(by: 1.4)
        XCTAssertEqual(utterances, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(utterances, ["안녕하세요"])
        XCTAssertEqual(audio.transcript, "")
        clock.advance(by: 10)
        XCTAssertEqual(utterances, ["안녕하세요"], "한 번만 보낸다")
    }

    func testCustomEndpointDelayAndClamp() async throws {
        audio.endpointDelay = 2.5
        try await audio.start()
        await say("천천히 말해요")
        clock.advance(by: 2.4)
        XCTAssertEqual(utterances, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(utterances, ["천천히 말해요"])

        audio.endpointDelay = 9
        XCTAssertEqual(audio.endpointDelay, 3.0)
        audio.endpointDelay = 0.2
        XCTAssertEqual(audio.endpointDelay, 0.8)
        XCTAssertEqual(VoiceCallAudio(backend: FakeCallBackend(), clock: FakeClock(), endpointDelay: 1.26).endpointDelay, 1.3)
    }

    func testPartialUpdatesRestartTheTimer() async throws {
        try await audio.start()
        await say("오늘")
        clock.advance(by: 1.0)
        await say("오늘 날씨")
        clock.advance(by: 1.0)
        await say("오늘 날씨 어때")
        clock.advance(by: 1.4)
        XCTAssertEqual(utterances, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(utterances, ["오늘 날씨 어때"])
    }

    func testSameTextAgainDoesNotDelaySending() async throws {
        try await audio.start()
        await say("안녕")
        clock.advance(by: 1.0)
        await say("안녕")
        clock.advance(by: 0.5)
        XCTAssertEqual(utterances, ["안녕"], "글이 그대로면 타이머를 다시 재지 않는다")
    }

    // MARK: 중복 방지·재시작

    func testLateResultsOfSentTaskAreDropped() async throws {
        try await audio.start()
        await say("날씨 알려줘")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["날씨 알려줘"])
        XCTAssertEqual(backend.recognitionCount, 2, "보낸 뒤 새 인식 작업으로 듣는다")
        // 보낸 작업의 늦은 최종 결과와 취소 오류
        backend.recognize(.final("날씨 알려줘"), task: 0)
        backend.recognize(.failed, task: 0)
        await settle()
        clock.advance(by: 10)
        XCTAssertEqual(utterances, ["날씨 알려줘"])
        XCTAssertEqual(audio.transcript, "")
        XCTAssertEqual(backend.recognitionCount, 2, "늦은 결과로 다시 시작하지 않는다")
        // 새 작업의 말은 따로 보낸다
        await say("고마워")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["날씨 알려줘", "고마워"])
    }

    func testFinalBeforeEndpointSendsOnce() async throws {
        try await audio.start()
        await say("안녕")
        backend.recognize(.final("안녕"))
        await settle()
        XCTAssertEqual(backend.recognitionCount, 2, "최종 결과면 이어 받을 새 작업을 연다")
        await say("안녕", task: 1)  // 새 작업이 방금 굳힌 말을 다시 보냄
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["안녕"])
        clock.advance(by: 5)
        XCTAssertEqual(utterances, ["안녕"])
    }

    func testRecognitionRestartContinuesTheSameUtterance() async throws {
        try await audio.start()
        await say("오늘 서울")
        clock.advance(by: 0.5)
        // 인식 작업 시간 제한(약 1분)으로 끝남 → 새 작업으로 이어 받는다
        backend.recognize(.final("오늘 서울 날씨"))
        await settle()
        XCTAssertEqual(backend.recognitionCount, 2)
        clock.advance(by: 0.5)
        await say("어때", task: 1)
        clock.advance(by: 1.4)
        XCTAssertEqual(utterances, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(utterances, ["오늘 서울 날씨 어때"])
    }

    func testFailureKeepsHeardTextAndRestarts() async throws {
        try await audio.start()
        clock.advance(by: 2)
        await say("회의 일정")
        backend.recognize(.failed)
        await settle()
        XCTAssertEqual(backend.recognitionCount, 2, "글을 들은 작업의 실패는 바로 다시 시작한다")
        await say("알려줘", task: 1)
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["회의 일정 알려줘"])
    }

    func testQuickFailuresBackOffThenEndCall() async throws {
        try await audio.start()
        for attempt in 1...4 {
            backend.recognize(.failed)
            await settle()
            XCTAssertEqual(backend.recognitionCount, attempt, "바로 실패하면 잠시 쉰다")
            clock.advance(by: VoiceCallAudio.recognitionRetryDelay)
            XCTAssertEqual(backend.recognitionCount, attempt + 1)
        }
        backend.recognize(.failed)
        await settle()
        XCTAssertEqual(events.last, .interrupted(.recognition))
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(backend.stopAudioCount, 1)
    }

    // MARK: 읽기

    func testSpeechQueueReadsSentencesInOrderAndFinishesOnce() async throws {
        try await audio.start()
        audio.enqueueSpeech("첫 문장")
        XCTAssertEqual(backend.spoken, [])
        XCTAssertFalse(audio.isSpeaking)
        audio.enqueueSpeech("이에요. 둘째")
        XCTAssertEqual(backend.spoken, ["첫 문장이에요."])
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertEqual(audio.speakingSentence, "첫 문장이에요.")
        audio.enqueueSpeech(" **문장**이에요. 셋째")
        XCTAssertEqual(backend.spoken, ["첫 문장이에요."], "앞 문장을 읽는 동안 쌓인다")
        backend.finishSentence()
        XCTAssertEqual(backend.spoken, ["첫 문장이에요.", "둘째 문장이에요."])
        backend.finishSentence()
        XCTAssertNil(audio.speakingSentence)
        XCTAssertTrue(audio.isSpeaking, "답이 끝나기 전에는 문장 사이도 읽는 차례다")
        audio.finishSpeech()
        XCTAssertEqual(backend.spoken.last, "셋째")
        XCTAssertEqual(events, [])
        backend.finishSentence()
        XCTAssertEqual(events, [.speakingFinished])
        XCTAssertFalse(audio.isSpeaking)
        XCTAssertEqual(backend.recognitionCount, 3, "읽기 시작과 읽은 뒤에 각각 새 인식 작업으로 듣는다")
    }

    func testFinishWithNothingToReadStillReportsFinished() async throws {
        try await audio.start()
        audio.enqueueSpeech("```\nprint(1)")
        audio.finishSpeech()
        XCTAssertEqual(backend.spoken, ["코드는 화면에서 확인"])
        backend.finishSentence()
        XCTAssertEqual(events, [.speakingFinished])

        events = []
        audio.finishSpeech()
        XCTAssertEqual(events, [.speakingFinished], "읽을 것이 없는 답도 한 번 알린다")
    }

    func testPlayingSpeechIsFalseWhileWaitingForMoreText() async throws {
        try await audio.start()
        XCTAssertFalse(audio.isPlayingSpeech)
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        XCTAssertTrue(audio.isPlayingSpeech)
        backend.finishSentence()
        XCTAssertTrue(audio.isPlayingSpeech, "다음 문장이 남았다")
        backend.finishSentence()
        XCTAssertTrue(audio.isSpeaking, "답이 끝나기 전에는 읽기 차례가 열려 있다")
        XCTAssertFalse(audio.isPlayingSpeech, "받은 문장을 다 읽고 다음 글을 기다리는 중")
    }

    func testStopSpeakingDropsQueueWithoutEvent() async throws {
        try await audio.start()
        audio.enqueueSpeech("하나예요. 둘이에요. 셋")
        audio.stopSpeaking()
        XCTAssertEqual(backend.stopSpeakingCount, 1)
        XCTAssertFalse(audio.isSpeaking)
        audio.finishSpeech()
        XCTAssertEqual(backend.spoken, ["하나예요."], "버린 문장과 꼬리는 읽지 않는다")
        XCTAssertEqual(events, [.speakingFinished])
    }

    // MARK: 되먹임 막기·끼어들기

    func testTextWhileSpeakingIsIgnoredWithoutBargeIn() async throws {
        try await audio.start()
        audio.enqueueSpeech("오늘은 맑아요. ")
        await say("오늘은 맑아요")  // 스피커 소리가 다시 들어온 것
        await mic(-50)
        clock.advance(by: 5)
        XCTAssertEqual(events, [])
        XCTAssertEqual(audio.transcript, "")
        XCTAssertTrue(audio.isSpeaking)

        backend.finishSentence()
        audio.finishSpeech()
        XCTAssertEqual(events, [.speakingFinished])
        // 읽는 동안의 인식 작업(1번)은 닫혔다: 그 작업의 늦은 결과는 버린다
        await say("오늘은 맑아요 정말", task: 1)
        clock.advance(by: 5)
        XCTAssertEqual(utterances, [])
        await say("고마워")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["고마워"])
    }

    func testBargeInNeedsLoudnessForQuarterSecondAndText() async throws {
        try await audio.start()
        audio.enqueueSpeech("긴 답의 첫 문장이에요. 둘째 문장이에요. ")
        await say("긴 답")          // 글만 있음
        XCTAssertEqual(events, [])
        await mic(-20)
        clock.advance(by: 0.2)
        await mic(-20)              // 0.2초: 아직 짧다
        XCTAssertEqual(events, [])
        clock.advance(by: 0.1)
        await mic(-20)              // 0.3초 + 1초 안의 글
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertFalse(audio.isSpeaking)
        XCTAssertEqual(backend.stopSpeakingCount, 1)
        XCTAssertEqual(backend.recognitionCount, 3, "끼어든 뒤 새 인식 작업으로 듣는다")
        XCTAssertEqual(backend.spoken, ["긴 답의 첫 문장이에요."], "쌓인 문장은 버린다")
        await say("잠깐 멈춰")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["잠깐 멈춰"])
    }

    func testResumeAfterBargeInRereadsCutSentenceThenTheRest() async throws {
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. 셋째")
        await say("응")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(backend.spoken, ["첫 문장이에요."])
        XCTAssertTrue(audio.resumeSpeech())
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertEqual(backend.spoken, ["첫 문장이에요.", "첫 문장이에요."], "끊긴 문장부터 다시 읽는다")
        backend.finishSentence()
        XCTAssertEqual(backend.spoken.last, "둘째 문장이에요.")
        audio.enqueueSpeech(" 문장이에요.")
        audio.finishSpeech()
        backend.finishSentence()
        XCTAssertEqual(backend.spoken.last, "셋째 문장이에요.", "끊기 전에 받은 꼬리에 이어 붙는다")
        backend.finishSentence()
        XCTAssertEqual(events, [.bargeIn, .speakingFinished])
        XCTAssertFalse(audio.resumeSpeech(), "한 번만 이어 읽는다")
    }

    func testNewSpeechDiscardsTheCutReading() async throws {
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        audio.enqueueSpeech("새 답이에요. ")
        XCTAssertFalse(audio.resumeSpeech(), "새 답이 오면 끊긴 읽기는 버린다")
        XCTAssertEqual(backend.spoken, ["첫 문장이에요.", "새 답이에요."])
    }

    func testLoudnessWithoutTextIsNotBargeIn() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        await mic(-20)
        clock.advance(by: 0.5)
        await mic(-20)              // 기침·소음: 글이 없다
        XCTAssertEqual(events, [])
        await say("저기요")          // 큰 소리가 이어지는 중에 글이 생김
        XCTAssertEqual(events, [.bargeIn])
    }

    func testQuietTextOrStaleTextIsNotBargeIn() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        await mic(-50)
        await say("에코")
        clock.advance(by: 0.5)
        await mic(-50)
        XCTAssertEqual(events, [], "문턱 아래")
        clock.advance(by: 1.0)
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [], "글이 1초보다 오래전이다")
    }

    // MARK: 끼어들기 앞 소리 다시 넣기

    func testBargeInReplaysMicAudioFromJustBeforeTheVoice() async throws {
        try await audio.start()
        audio.enqueueSpeech("긴 답의 첫 문장이에요. 둘째 문장이에요. ")
        clock.advance(by: 2)
        await say("잠깐만")          // 읽는 중이라 글은 버리고 끼어들기 판단에만 쓴다
        await mic(-20)              // 목소리 시작: 2.0초
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(backend.replays.count, 3)
        XCTAssertNil(backend.replays[0], "통화 시작")
        XCTAssertNil(backend.replays[1], "읽기 시작")
        XCTAssertEqual(VoiceCallAudio.bargeInLeadIn, 0.3)
        XCTAssertEqual(try XCTUnwrap(backend.replays[2]), 2.0 - VoiceCallAudio.bargeInLeadIn, accuracy: 1e-9,
                       "목소리가 커지기 조금 전부터의 소리를 새 인식 작업 앞에 넣는다")

        // 다시 넣은 소리의 글(첫마디 포함)은 보통 말처럼 자막·말 끝 판단으로 간다
        await say("잠깐만 그거 말고")
        XCTAssertEqual(audio.transcript, "잠깐만 그거 말고")
        XCTAssertEqual(events.last, .partial("잠깐만 그거 말고"))
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["잠깐만 그거 말고"])
        XCTAssertEqual(backend.replays.count, 4)
        XCTAssertNil(backend.replays[3], "말을 보낸 뒤의 새 작업에는 다시 넣지 않는다")
    }

    func testOrdinaryRestartsNeverReplay() async throws {
        try await audio.start()                       // 통화 시작
        await say("안녕")
        clock.advance(by: 1.5)                        // 말 끝
        await say("오늘")
        backend.recognize(.final("오늘"))              // 약 1분 제한으로 끝남
        await settle()
        await say("일정", task: 2)
        backend.recognize(.failed)                    // 글을 들은 작업의 실패
        await settle()
        clock.advance(by: 1.5)
        backend.recognize(.failed)                    // 바로 실패 → 잠시 쉬었다 다시
        await settle()
        clock.advance(by: VoiceCallAudio.recognitionRetryDelay)
        audio.enqueueSpeech("첫 문장이에요. ")          // 읽기 시작
        await mic(-20)
        backend.recognize(.final("에코"))              // 읽는 중 약 1분 제한
        await settle()
        backend.finishSentence()
        audio.finishSpeech()                          // 읽기 끝
        audio.enqueueSpeech("둘째 문장이에요. ")
        audio.stopSpeaking()                          // 앱이 읽기를 멈춤(끼어들기 아님)
        audio.setMuted(true)
        audio.setMuted(false)                         // 음소거 풂
        XCTAssertFalse(events.contains(.bargeIn))
        XCTAssertGreaterThanOrEqual(backend.replays.count, 10)
        XCTAssertTrue(backend.replays.allSatisfy { $0 == nil }, "끼어들기가 아닌 재시작은 소리를 다시 넣지 않는다: \(backend.replays)")
    }

    func testReplayIsCappedToThePrerollLength() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 1)
        await mic(-20)              // 1.0초부터 큰 소리
        clock.advance(by: 1.1)
        await mic(-20)
        clock.advance(by: 0.12)
        await say("저기요")          // 2.22초: 시작이 1.22초 전 → 1.0 − 0.3 = 0.7초는 1.5초 앞을 넘는다
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(MicPreroll.maxDuration, 1.5)
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 2.22 - MicPreroll.maxDuration, accuracy: 1e-9,
                       "모아 두는 길이(1.5초)보다 앞은 넣지 않는다")
    }

    func testStaleOnsetReplaysOnlyTheLastMoment() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 1)
        await mic(-20)              // 1.0초부터 큰 소리(소음·울림)가 이어진다
        clock.advance(by: 2.4)
        await mic(-20)
        clock.advance(by: 0.1)
        await say("저기요")          // 3.5초: 시작이 2.5초 전(끼어들기 0.25초 + 글 1초보다 오래) → 소음으로 본다
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(VoiceCallAudio.staleOnsetAge, VoiceCallAudio.bargeInDuration + VoiceCallAudio.bargeInTextWindow)
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 3.5 - VoiceCallAudio.staleReplayDuration, accuracy: 1e-9,
                       "오래된 시작은 울림일 수 있다: 마지막 0.6초만 넣는다")
        XCTAssertEqual(VoiceCallAudio.staleReplayDuration, 0.6)
    }

    func testShortDipKeepsTheFirstOnsetForReplay() async throws {
        try await audio.start()
        audio.enqueueSpeech("긴 답의 첫 문장이에요. 둘째 문장이에요. ")
        clock.advance(by: 2)
        for _ in 0..<4 {            // 2.0~2.3초: 첫마디(글은 아직 없다)
            await mic(-20)
            clock.advance(by: 0.1)
        }
        clock.advance(by: 0.05)
        await mic(-50)              // 2.45초: 0.15초 쉼(끼어들기 판단의 큰 소리는 다시 잰다)
        for index in 0..<4 {        // 2.45~2.75초: 이어지는 말
            if index > 0 { clock.advance(by: 0.1) }
            await mic(-20)
        }
        XCTAssertEqual(events, [])
        await say("잠깐만 그거")       // 2.75초
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 2.0 - VoiceCallAudio.bargeInLeadIn, accuracy: 1e-9,
                       "짧은 쉼 앞의 첫마디부터 넣는다")
    }

    func testLongSilenceStartsANewOnset() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 2)
        await mic(-20)              // 2.0초: 기침
        clock.advance(by: 0.1)
        await mic(-50)
        clock.advance(by: 0.6)
        await mic(-50)              // 2.7초: 0.6초 조용함(0.5초 넘음)
        clock.advance(by: 0.1)
        await mic(-20)              // 2.8초: 말 시작
        clock.advance(by: 0.3)
        await mic(-20)
        await say("저기요")
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(VoiceCallAudio.replayOnsetHangover, 0.5)
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 2.8 - VoiceCallAudio.bargeInLeadIn, accuracy: 1e-9)
    }

    func testLoudnessUsesTheTapTimeNotTheMainQueueTime() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 2)
        await mic(-20, at: 1.8)     // 1.8초에 받은 버퍼가 메인에 2.0초에 닿았다
        clock.advance(by: 0.3)
        await mic(-20)
        await say("저기요")
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 1.8 - VoiceCallAudio.bargeInLeadIn, accuracy: 1e-9)
    }

    func testFirstQuickRetryAfterAFailedReplayReplaysOnceMore() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 2)
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        await say("저기요")
        XCTAssertEqual(events, [.bargeIn])
        let since = try XCTUnwrap(backend.replays.last ?? nil)
        XCTAssertEqual(since, 1.7, accuracy: 1e-9)
        backend.recognize(.failed)              // 다시 넣은 작업이 바로 실패
        await settle()
        clock.advance(by: VoiceCallAudio.recognitionRetryDelay)
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), since, accuracy: 1e-9, "첫 재시도는 같은 소리를 한 번 더 넣는다")
        backend.recognize(.failed)
        await settle()
        clock.advance(by: VoiceCallAudio.recognitionRetryDelay)
        XCTAssertNil(backend.replays.last ?? nil, "두 번째 재시도부터는 넣지 않는다")
        XCTAssertEqual(backend.replays.count, 5)
    }

    func testRetryReplayIsStillCappedToThePrerollLength() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        clock.advance(by: 2)
        await mic(-20)
        clock.advance(by: 1.1)
        await mic(-20)
        clock.advance(by: 0.12)
        await say("저기요")              // 3.22초: 3.22 − 1.5 = 1.72초부터
        backend.recognize(.failed)
        await settle()
        clock.advance(by: VoiceCallAudio.recognitionRetryDelay)
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 3.52 - MicPreroll.maxDuration, accuracy: 1e-9)
    }

    func testMutedAudioIsNeverReplayed() async throws {
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        clock.advance(by: 1)
        audio.setMuted(true)
        await say("보내지 마")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        await say("보내지 마 정말")
        XCTAssertEqual(events, [], "음소거 중에는 끼어들지 않는다")
        clock.advance(by: 1)
        audio.setMuted(false)       // 2.3초
        XCTAssertNil(backend.replays.last ?? nil)
        clock.advance(by: 0.1)
        await mic(-20)              // 2.4초부터 목소리: 0.3초 앞(2.1초)은 음소거 중이다
        clock.advance(by: 0.3)
        await mic(-20)
        await say("이제 말해요")
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(try XCTUnwrap(backend.replays.last ?? nil), 2.3, accuracy: 1e-9,
                       "음소거를 푼 때보다 앞 소리는 넣지 않는다")
        XCTAssertTrue(backend.replays.dropLast().allSatisfy { $0 == nil })
    }

    func testSpeechWaitsForPendingUtteranceInsteadOfDroppingIt() async throws {
        try await audio.start()
        await say("아 그리고 내일도")      // 생각하는 중에 덧붙인 말
        await mic(-20)
        clock.advance(by: 0.5)
        audio.enqueueSpeech("첫 답이에요. ") // 1.5초가 되기 전에 답이 옴
        XCTAssertEqual(backend.spoken, [], "보내기 전 말이 있으면 읽기를 미룬다")
        XCTAssertFalse(audio.isSpeaking)
        await mic(-20)
        clock.advance(by: 0.9)
        XCTAssertEqual(utterances, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(utterances, ["아 그리고 내일도"], "버리지 않고 보낸다")
        XCTAssertEqual(backend.spoken, ["첫 답이에요."], "보낸 뒤 읽기 시작")
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertEqual(backend.recognitionCount, 3, "말 끝과 읽기 시작에서 각각 새 작업")

        // 읽기 전 작업의 늦은 결과와 이어지는 큰 소리는 끼어들기가 되지 않는다
        await say("아 그리고 내일도 알려줘", task: 1)
        await mic(-20)
        clock.advance(by: 0.2)
        await mic(-20)
        XCTAssertFalse(events.contains(.bargeIn))
        XCTAssertTrue(audio.isSpeaking)
    }

    func testPendingSpeechKeepsHoldingWhileUserTalks() async throws {
        try await audio.start()
        await say("그리고")
        audio.enqueueSpeech("답이에요. ")
        clock.advance(by: 1.0)
        await say("그리고 모레도")
        clock.advance(by: 1.0)
        XCTAssertEqual(backend.spoken, [])
        clock.advance(by: 0.5)
        XCTAssertEqual(utterances, ["그리고 모레도"])
        XCTAssertEqual(backend.spoken, ["답이에요."])
    }

    func testHangoverKeepsLoudnessThroughShortDips() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.05)
        await mic(-50)              // 음절 사이 50ms 쉼
        clock.advance(by: 0.05)
        await mic(-20)
        clock.advance(by: 0.1)
        await mic(-20)
        XCTAssertEqual(events, [])
        clock.advance(by: 0.06)
        await mic(-20)              // 0.26초
        XCTAssertEqual(events, [.bargeIn])
    }

    func testLongDipResetsLoudness() async throws {
        try await audio.start()
        audio.enqueueSpeech("문장이에요. ")
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.15)
        await mic(-50)              // 150ms 조용함: 끊긴 것
        clock.advance(by: 0.05)
        await mic(-20)
        clock.advance(by: 0.15)
        await mic(-20)              // 다시 시작한 지 0.15초
        XCTAssertEqual(events, [])
    }

    func testLevelSampleIntervalFollowsDelivery() async throws {
        try await audio.start()
        XCTAssertEqual(audio.levelSampleInterval, VoiceCallAudio.levelInterval, accuracy: 0.0001)
        for _ in 0..<30 {
            await mic(-30)
            clock.advance(by: 0.1)
        }
        XCTAssertEqual(audio.levelSampleInterval, 0.1, accuracy: 0.015, "입력 탭이 0.1초마다 주면 0.1초")
        audio.stop()
        XCTAssertEqual(audio.levelSampleInterval, VoiceCallAudio.levelInterval, accuracy: 0.0001)
    }

    // MARK: 크기

    func testLevelsAreNormalizedAndThrottled() async throws {
        try await audio.start()
        await mic(-10)
        XCTAssertEqual(audio.micLevel, 1, accuracy: 0.001)
        await mic(-50)
        XCTAssertEqual(audio.micLevel, 1, accuracy: 0.001, "1/30초 안의 값은 건너뛴다")
        clock.advance(by: VoiceCallAudio.levelInterval)
        await mic(-30)
        XCTAssertEqual(audio.micLevel, 0.5, accuracy: 0.001)

        backend.speakLevel?(-20)
        await settle()
        XCTAssertEqual(audio.speakLevel, 0, "읽는 차례가 아니면 0")
        audio.enqueueSpeech("읽어요. ")
        backend.speakLevel?(-30)
        await settle()
        XCTAssertEqual(audio.speakLevel, 0.5, accuracy: 0.001)
        audio.stopSpeaking()
        XCTAssertEqual(audio.speakLevel, 0)
    }

    func testRmsDecibels() {
        func db(_ samples: [Float]) -> Float { samples.withUnsafeBufferPointer(VoiceCallAudio.rmsDecibels) }
        XCTAssertEqual(db([1, -1, 1, -1]), 0, accuracy: 0.01)
        XCTAssertEqual(db([0.1, -0.1]), -20, accuracy: 0.01)
        XCTAssertEqual(db([0, 0]), -160)
        XCTAssertEqual(db([]), -160)
        XCTAssertEqual(VoiceCallAudio.normalizedLevel(-80), 0)
        XCTAssertEqual(VoiceCallAudio.normalizedLevel(0), 1)
    }

    // MARK: 음소거

    func testMuteIgnoresSpeechAndUnmuteListensAfresh() async throws {
        try await audio.start()
        await say("보내지 마")
        audio.toggleMute()
        XCTAssertTrue(audio.isMuted)
        XCTAssertEqual(backend.muteCalls, [true])
        XCTAssertEqual(audio.transcript, "")
        await say("보내지 마 이것도")
        await mic(-10)
        XCTAssertEqual(audio.micLevel, 0)
        clock.advance(by: 5)
        XCTAssertEqual(utterances, [])
        audio.toggleMute()
        XCTAssertEqual(backend.muteCalls, [true, false])
        XCTAssertEqual(backend.recognitionCount, 2)
        await say("이제 들려요")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["이제 들려요"])
    }

    // MARK: 중단·정리

    func testStopTearsDownAndResetsState() async throws {
        try await audio.start()
        await say("말하는 중")
        audio.enqueueSpeech("읽는 중이에요. ")   // 보내기 전 말이 있어 미뤄진다
        XCTAssertEqual(backend.spoken, [])
        audio.setMuted(true)
        audio.stop()
        XCTAssertFalse(audio.isRunning)
        XCTAssertFalse(audio.isMuted)
        XCTAssertFalse(audio.isSpeaking)
        XCTAssertEqual(audio.micLevel, 0)
        XCTAssertEqual(audio.speakLevel, 0)
        XCTAssertEqual(audio.transcript, "")
        XCTAssertNil(audio.speakingSentence)
        XCTAssertEqual(backend.stopAudioCount, 1)
        XCTAssertGreaterThanOrEqual(backend.stopSpeakingCount, 1)

        // 앞 세션의 늦은 콜백은 아무것도 하지 않는다
        events = []
        await say("늦은 결과")
        backend.micLevel?(-10, clock.now)
        backend.interruption?(.audioSession)
        await settle()
        backend.finishSentence()
        clock.advance(by: 5)
        XCTAssertEqual(events, [])
        XCTAssertEqual(audio.micLevel, 0)
        audio.enqueueSpeech("끝난 뒤. ")
        XCTAssertEqual(backend.spoken, [], "미뤄 둔 문장도 정리로 버려진다")

        // 다시 시작할 수 있다
        try await audio.start()
        XCTAssertEqual(backend.startAudioCount, 2)
        await say("다시")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["다시"])
    }

    func testInterruptionEndsCallWithReason() async throws {
        try await audio.start()
        audio.enqueueSpeech("읽는 중이에요. ")
        backend.interruption?(.audioSession)
        await settle()
        XCTAssertEqual(events, [.interrupted(.audioSession)])
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(backend.stopAudioCount, 1)
        backend.interruption?(.background)
        await settle()
        XCTAssertEqual(events, [.interrupted(.audioSession)], "한 번만 끝낸다")
    }

    func testBackgroundEndsCall() async throws {
        try await audio.start()
        backend.interruption?(.background)
        await settle()
        XCTAssertEqual(events, [.interrupted(.background)])
        XCTAssertFalse(audio.isRunning)
    }

    // MARK: 서버 음성

    private func makeServerAudio() -> (VoiceCallAudio, FakeTTS) {
        let tts = FakeTTS()
        let audio = VoiceCallAudio(backend: backend, clock: clock, tts: tts.fetch)
        audio.onEvent = { [unowned self] in self.events.append($0) }
        return (audio, tts)
    }

    func testServerAudioPlaysOnTheCallEngineAndPrefetchesOne() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. 셋째 문장이에요. ")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요."], "지금 문장과 다음 문장 하나만")
        XCTAssertEqual(audio.speakingSentence, "첫 문장이에요.")
        tts.respond("첫 문장이에요.")
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요."], "같은 엔진의 플레이어 노드로 튼다")
        XCTAssertEqual(backend.spoken, [], "기본 음성은 쓰지 않는다")
        tts.respond("둘째 문장이에요.")
        await settleTasks()
        backend.finishPlaying()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요.", "둘째 문장이에요."], "미리 받은 소리를 바로 튼다")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요.", "셋째 문장이에요."])
        tts.respond("셋째 문장이에요.")
        audio.finishSpeech()
        await settleTasks()
        backend.finishPlaying()
        backend.finishPlaying()
        XCTAssertEqual(events, [.speakingFinished])
        XCTAssertEqual(tts.requested.count, 3, "문장마다 한 번")
    }

    func testPrefetchStartsWhenTheNextSentenceArrivesLater() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. ")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요."])
        audio.enqueueSpeech("둘째 문장이에요. 셋째 문장이에요. ")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요."], "읽는 동안 온 다음 문장 하나를 미리 받는다")
    }

    func testFirstSentenceIsPrefetchedWhileReadingIsHeldForMySpeech() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        await say("그리고")                       // 아직 보내지 않은 내 말(말 끝 판단 대기)
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        await settleTasks()
        XCTAssertNil(audio.speakingSentence, "내 말을 보낼 때까지 읽기는 미룬다")
        XCTAssertEqual(tts.requested, ["첫 문장이에요."], "그동안 첫 문장을 미리 받는다(하나만)")
        tts.respond("첫 문장이에요.")
        await settleTasks()
        clock.advance(by: 1.5)                   // 말 끝 → 보낸 뒤 읽기 시작
        XCTAssertEqual(utterances, ["그리고"])
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요."], "미리 받은 소리를 바로 튼다")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요."])
    }

    func testSlowServerSentenceUsesDeviceVoiceAfterTwoSeconds() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("느린 문장이에요. 다음 문장이에요. ")
        await settleTasks()
        clock.advance(by: 1.9)
        XCTAssertEqual(backend.spoken, [])
        clock.advance(by: 0.1)
        XCTAssertEqual(backend.spoken, ["느린 문장이에요."], "2초 안에 안 오면 그 문장은 기본 음성")
        await settleTasks()
        XCTAssertTrue(tts.cancelled.contains("느린 문장이에요."))
        tts.respond("다음 문장이에요.")
        await settleTasks()
        backend.finishSentence()
        XCTAssertEqual(backend.playedTexts, ["다음 문장이에요."], "다음 문장은 서버 소리")
    }

    func testServerFailureUsesDeviceVoiceForThatSentenceOnly() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("하나예요. 둘이에요. ")
        await settleTasks()
        tts.respond("하나예요.", .failure(APIError.server(503)))
        await settleTasks()
        XCTAssertEqual(backend.spoken, ["하나예요."])
        tts.respond("둘이에요.")
        await settleTasks()
        backend.finishSentence()
        XCTAssertEqual(backend.playedTexts, ["둘이에요."])
    }

    func testUndecodableServerAudioUsesDeviceVoice() async throws {
        let (audio, tts) = makeServerAudio()
        backend.playable = false
        try await audio.start()
        audio.enqueueSpeech("하나예요. ")
        await settleTasks()
        tts.respond("하나예요.")
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["하나예요."])
        XCTAssertEqual(backend.spoken, ["하나예요."], "바꿀 수 없으면 같은 문장을 기본 음성으로")
        audio.finishSpeech()
        backend.finishSentence()
        XCTAssertEqual(events, [.speakingFinished])
    }

    func testUnavailableServerIsNotAskedForTheRestOfTheCall() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("하나예요. 둘이에요. ")
        await settleTasks()
        tts.respond("하나예요.", .failure(APIError.server(501)))
        await settleTasks()
        XCTAssertEqual(backend.spoken, ["하나예요."])
        backend.finishSentence()
        audio.enqueueSpeech("셋이에요. ")
        backend.finishSentence()
        await settleTasks()
        XCTAssertEqual(backend.spoken, ["하나예요.", "둘이에요.", "셋이에요."])
        XCTAssertEqual(tts.requested, ["하나예요.", "둘이에요."], "501 뒤로는 묻지 않는다")

        audio.stop()
        try await audio.start()
        audio.enqueueSpeech("새 통화예요. ")
        await settleTasks()
        XCTAssertEqual(tts.requested.last, "새 통화예요.", "다음 통화는 다시 묻는다")
    }

    func testBargeInCancelsPlaybackRequestAndPrefetchedAudio() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. 셋째 문장이에요. ")
        await settleTasks()
        tts.respond("첫 문장이에요.")
        tts.respond("둘째 문장이에요.")   // 미리 받아 둔 소리
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요."])
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertEqual(backend.stopSpeakingCount, 1, "재생을 끊는다")
        backend.finishPlaying()
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요."], "미리 받은 소리는 버렸다")
        XCTAssertEqual(backend.spoken, [])

        XCTAssertTrue(audio.resumeSpeech())
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요.", "첫 문장이에요.", "둘째 문장이에요."],
                       "이어 읽기는 끊긴 문장부터 다시 받는다(서버 캐시가 받는다)")
    }

    func testBargeInWhileWaitingForAudioDropsTheRequests() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        await settleTasks()
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        await settleTasks()
        XCTAssertEqual(Set(tts.cancelled), ["첫 문장이에요.", "둘째 문장이에요."], "기다리던 요청과 미리 받기를 버린다")
        clock.advance(by: 3)
        XCTAssertEqual(backend.playedTexts, [])
        XCTAssertEqual(backend.spoken, [], "마감이 지나도 기본 음성으로 읽지 않는다")
    }

    func testLongSentenceIsSplitBeforeSending() async throws {
        let (audio, tts) = makeServerAudio()
        try await audio.start()
        let long = (0..<300).map { "단어\($0)" }.joined(separator: " ")
        audio.enqueueSpeech(long)
        audio.finishSpeech()
        await settleTasks()
        XCTAssertGreaterThan(long.unicodeScalars.count, 1000)
        XCTAssertEqual(tts.requested.count, 2)
        XCTAssertTrue(tts.requested.allSatisfy { $0.unicodeScalars.count <= ServerSpeech.maxCharacters })
        XCTAssertEqual(tts.requested.joined(separator: " "), long)
    }

    // MARK: 글과 목소리 맞추기(call-sync)

    func testCaptionWaitsForTheDeviceVoiceToStart() async throws {
        backend.startsImmediately = false
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertEqual(audio.speakingSentence, "첫 문장이에요.")
        XCTAssertNil(audio.voicedSentence, "합성 소리가 나기 전에는 자막이 없다")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "첫 문장이에요.", "소리가 나는 순간 그 문장")
        backend.finishSentence()
        XCTAssertEqual(audio.speakingSentence, "둘째 문장이에요.")
        XCTAssertEqual(audio.voicedSentence, "첫 문장이에요.", "다음 소리를 기다리는 짧은 틈에는 앞 문장을 둔다")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "둘째 문장이에요.")
        audio.finishSpeech()
        backend.finishSentence()
        XCTAssertNil(audio.voicedSentence, "다 읽으면 비운다")
        XCTAssertEqual(events, [.speakingFinished])
    }

    func testCaptionWaitsForServerAudioAndFollowsEachSentence() async throws {
        let (audio, tts) = makeServerAudio()
        backend.startsImmediately = false
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        await settleTasks()
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertNil(audio.voicedSentence, "서버 소리를 받는 동안은 자막이 없다")
        tts.respond("첫 문장이에요.")
        tts.respond("둘째 문장이에요.")
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요."])
        XCTAssertNil(audio.voicedSentence, "플레이어에 들어가기 전(바꾸는 중)에도 아직")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "첫 문장이에요.")
        backend.finishPlaying()
        await settleTasks()
        XCTAssertEqual(backend.playedTexts, ["첫 문장이에요.", "둘째 문장이에요."])
        XCTAssertEqual(audio.voicedSentence, "첫 문장이에요.")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "둘째 문장이에요.", "문장마다 소리와 함께 바뀐다")
    }

    func testFallbackDeviceVoiceAlsoRevealsAtItsStart() async throws {
        let (audio, tts) = makeServerAudio()
        backend.startsImmediately = false
        try await audio.start()
        audio.enqueueSpeech("하나예요. ")
        await settleTasks()
        tts.respond("하나예요.", .failure(APIError.server(503)))
        await settleTasks()
        XCTAssertEqual(backend.spoken, ["하나예요."])
        XCTAssertNil(audio.voicedSentence, "기본 음성으로 바꿔 읽어도 소리가 나기 전에는 없다")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "하나예요.")
    }

    func testLongGapBetweenSentencesReturnsToThinking() async throws {
        try await audio.start()
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts, [.pulse])
        audio.enqueueSpeech("먼저 찾아볼게요. ")
        XCTAssertEqual(audio.voicedSentence, "먼저 찾아볼게요.")
        XCTAssertFalse(backend.isCuePlaying, "소리가 나면 생각 중 소리는 멈춘다")
        backend.finishSentence()
        XCTAssertTrue(audio.isSpeaking, "답이 끝나지 않았다(도구가 도는 중)")
        XCTAssertEqual(VoiceCallAudio.voiceGapHold, 3, "느린 다음 문장에 생각 중 소리·보낸 말이 번쩍이지 않게 3초")
        clock.advance(by: VoiceCallAudio.voiceGapHold - 0.1)
        XCTAssertEqual(audio.voicedSentence, "먼저 찾아볼게요.")
        XCTAssertEqual(backend.cueStarts.count, 1, "짧은 틈에는 생각 중 소리를 다시 틀지 않는다")
        clock.advance(by: 0.1)
        XCTAssertNil(audio.voicedSentence, "3초 넘게 조용하면 확인 중으로 돌아간다")
        XCTAssertEqual(backend.cueStarts, [.pulse, .pulse])
        backend.speakLevel?(-20)
        await settle()
        XCTAssertEqual(audio.speakLevel, 0, "생각 중 소리는 Hermes 목소리 막대에 세지 않는다")
        audio.enqueueSpeech("찾았어요. ")
        XCTAssertEqual(audio.voicedSentence, "찾았어요.")
        XCTAssertFalse(backend.isCuePlaying)
    }

    func testCutSentencesAreNeverCaptioned() async throws {
        backend.startsImmediately = false
        try await audio.start()
        audio.enqueueSpeech("첫 문장이에요. 둘째 문장이에요. ")
        backend.startVoice()
        backend.finishSentence()
        XCTAssertEqual(audio.speakingSentence, "둘째 문장이에요.")
        await say("잠깐")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events, [.bargeIn])
        XCTAssertNil(audio.voicedSentence, "끊긴 뒤에는 자막이 없다(둘째 문장은 소리가 나지 않았다)")
        backend.startVoice()   // 끊긴 문장의 늦은 시작은 버린다
        XCTAssertNil(audio.voicedSentence)
        XCTAssertTrue(audio.resumeSpeech())
        XCTAssertEqual(backend.spoken.last, "둘째 문장이에요.")
        XCTAssertNil(audio.voicedSentence, "이어 읽어도 소리가 나야 보인다")
        backend.startVoice()
        XCTAssertEqual(audio.voicedSentence, "둘째 문장이에요.")
        audio.stopSpeaking()
        XCTAssertNil(audio.voicedSentence)
    }

    // MARK: 생각 중 소리(call-sync)

    /// 말을 보내고(말 끝) 세션처럼 기다림을 알린다.
    private func sendUtterance(_ text: String = "질문이에요") async {
        await say(text)
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances.last, text)
        audio.setThinking(true)
    }

    func testCueStartsAfterTheUtteranceAndStopsAtTheFirstAudio() async throws {
        backend.startsImmediately = false
        try await audio.start()
        XCTAssertEqual(backend.cueStarts, [])
        await sendUtterance()
        XCTAssertEqual(backend.cueStarts, [.pulse], "기본은 울림")
        XCTAssertTrue(audio.isCuePlaying)
        audio.enqueueSpeech("답이에요. ")
        XCTAssertTrue(audio.isSpeaking)
        XCTAssertTrue(backend.isCuePlaying, "소리를 받는 동안에는 계속 난다")
        backend.startVoice()
        XCTAssertFalse(backend.isCuePlaying, "첫 소리에 바로 멈춘다")
        XCTAssertFalse(audio.isCuePlaying)
        XCTAssertEqual(backend.cueStops, 1)
        backend.finishSentence()
        audio.finishSpeech()
        XCTAssertEqual(events.last, .speakingFinished)
        audio.setThinking(false)
        XCTAssertEqual(backend.cueStarts.count, 1, "답이 끝나면 틀지 않는다")
    }

    func testCueFollowsTheChosenSoundAndOff() async throws {
        audio.thinkingCue = .hum
        try await audio.start()
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts, [.hum])
        audio.setThinking(false)
        audio.thinkingCue = nil
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts, [.hum], "끔이면 틀지 않는다")
        XCTAssertFalse(audio.isCuePlaying)
    }

    func testTextAndLoudnessDuringTheCueAreNeverTranscribedOrBargeIn() async throws {
        try await audio.start()
        await sendUtterance()
        let partials = events.filter { if case .partial = $0 { true } else { false } }.count
        await say("띵 띵")              // 에코 제거가 놓친 생각 중 소리
        await mic(-50)
        clock.advance(by: 5)
        XCTAssertEqual(audio.transcript, "")
        XCTAssertEqual(utterances, ["질문이에요"], "트는 동안 받아쓴 글은 보내지 않는다")
        XCTAssertEqual(events.filter { if case .partial = $0 { true } else { false } }.count, partials)
        await mic(-20)
        clock.advance(by: 0.5)
        await mic(-20)                  // 큰 소리만(글 없음)
        XCTAssertFalse(events.contains(.bargeIn))
        XCTAssertTrue(backend.isCuePlaying)
    }

    func testBargeInDuringTheCueStopsItAndHearsTheFirstWord() async throws {
        try await audio.start()
        await sendUtterance()
        let tasks = backend.recognitionCount
        clock.advance(by: 1)
        await say("잠깐만")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events.last, .bargeIn)
        XCTAssertFalse(backend.isCuePlaying)
        XCTAssertEqual(backend.recognitionCount, tasks + 1, "새 인식 작업으로 듣는다")
        XCTAssertNotNil(backend.replays.last ?? nil, "끼어든 말의 첫마디부터 다시 넣는다")
        await say("잠깐만 다른 거")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances.last, "잠깐만 다른 거")
        XCTAssertEqual(backend.cueStarts.count, 1, "끼어든 뒤에는 다시 기다림을 알릴 때까지 틀지 않는다")
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts.count, 2)
    }

    func testCueStopsOnMuteAndComesBackOnUnmute() async throws {
        try await audio.start()
        await sendUtterance()
        audio.setMuted(true)
        XCTAssertFalse(backend.isCuePlaying, "음소거면 멈춘다")
        audio.setMuted(false)
        XCTAssertTrue(backend.isCuePlaying, "아직 기다리는 중이면 다시 난다")
        XCTAssertEqual(backend.cueStarts.count, 2)
    }

    func testCueStopsOnInterruptionAndCallEnd() async throws {
        try await audio.start()
        await sendUtterance()
        backend.interruption?(.audioSession)
        await settle()
        XCTAssertFalse(backend.isCuePlaying)
        XCTAssertFalse(audio.isCuePlaying)

        try await audio.start()
        XCTAssertFalse(backend.isCuePlaying, "새 통화는 기다림을 다시 알려야 튼다")
        audio.setThinking(true)
        XCTAssertTrue(backend.isCuePlaying)
        audio.stop()
        XCTAssertFalse(backend.isCuePlaying)
        XCTAssertFalse(audio.isCuePlaying)
    }

    func testCueWaitsWhileTheUserIsStillTalking() async throws {
        try await audio.start()
        await say("그리고")             // 아직 보내지 않은 말
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts, [], "보내기 전 말이 있으면 틀지 않는다")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["그리고"])
        XCTAssertEqual(backend.cueStarts, [.pulse], "그 말을 보낸 뒤 튼다")
    }

    func testStoppingTheCueListensAfresh() async throws {
        try await audio.start()
        await sendUtterance()
        let task = backend.recognitionCount - 1
        await say("띵")
        audio.setThinking(false)
        XCTAssertFalse(backend.isCuePlaying)
        XCTAssertEqual(backend.recognitionCount, task + 2, "트는 동안의 인식 맥락을 버린다")
        await say("띵 고마워", task: task)  // 트는 동안의 작업이 늦게 낸 결과
        clock.advance(by: 2)
        XCTAssertEqual(utterances, ["질문이에요"])
        await say("고마워")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["질문이에요", "고마워"])
    }

    // MARK: 통화 시작 소리(call-sync)

    func testStartSoundPlaysOnceWhenTheCallConnectsAndIsNeverTranscribed() async throws {
        audio.startSound = .chime
        try await audio.start()
        XCTAssertEqual(backend.startSounds, [.chime], "듣기 시작할 때 한 번")
        XCTAssertTrue(audio.isStartSoundPlaying)
        await say("띵 동")               // 에코 제거가 놓친 시작 소리
        await mic(-20)
        clock.advance(by: 0.5)
        await mic(-20)
        XCTAssertEqual(events, [], "트는 동안의 글은 자막·보내기·끼어들기 어디에도 쓰지 않는다")
        XCTAssertEqual(audio.transcript, "")
        backend.finishStartSound()
        XCTAssertFalse(audio.isStartSoundPlaying)
        XCTAssertEqual(backend.recognitionCount, 2, "끝나면 새 인식 작업으로 듣는다")
        await say("띵 동 안녕", task: 0)  // 트는 동안의 작업이 늦게 낸 결과
        clock.advance(by: 2)
        XCTAssertEqual(utterances, [])
        await say("안녕")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["안녕"])

        // 같은 통화 안에서는 다시 나지 않는다(음소거·끼어들기 뒤 이어 읽기·인식 재시작).
        audio.setMuted(true)
        audio.setMuted(false)
        audio.enqueueSpeech("첫 문장이에요. ")
        await say("응")
        await mic(-20)
        clock.advance(by: 0.3)
        await mic(-20)
        XCTAssertEqual(events.last, .bargeIn)
        XCTAssertTrue(audio.resumeSpeech())
        backend.finishSentence()
        XCTAssertEqual(backend.startSounds, [.chime])

        audio.stop()
        try await audio.start()
        XCTAssertEqual(backend.startSounds, [.chime, .chime], "새 통화에서만 다시")
    }

    func testStartSoundOffMuteAndMissingEnd() async throws {
        try await audio.start()
        XCTAssertEqual(backend.startSounds, [], "끔(nil)이면 틀지 않는다")
        audio.stop()

        audio.startSound = .bell
        try await audio.start()
        audio.setMuted(true)
        XCTAssertFalse(backend.isStartSoundPlaying, "음소거하면 바로 멈춘다")
        XCTAssertFalse(audio.isStartSoundPlaying)
        audio.setMuted(false)
        XCTAssertEqual(backend.startSounds, [.bell], "음소거를 풀어도 다시 나지 않는다")
        audio.stop()

        try await audio.start()
        let tasks = backend.recognitionCount
        clock.advance(by: VoiceCallAudio.startSoundMaxDuration)
        XCTAssertFalse(audio.isStartSoundPlaying, "끝 알림이 없어도 듣기를 연다")
        XCTAssertEqual(backend.recognitionCount, tasks + 1)
        backend.finishStartSound()        // 늦은 끝 알림은 버린다
        XCTAssertEqual(backend.recognitionCount, tasks + 1)
    }

    func testThinkingCueWaitsForTheStartSound() async throws {
        audio.startSound = .chime
        try await audio.start()
        audio.setThinking(true)
        XCTAssertEqual(backend.cueStarts, [], "시작 소리가 끝난 뒤에")
        backend.finishStartSound()
        XCTAssertEqual(backend.cueStarts, [.pulse])
    }

    // MARK: 검토 고침(call-sync)

    func testRecognitionRestartDuringTheCueStillListensAfreshAfterIt() async throws {
        try await audio.start()
        await sendUtterance()
        await say("띵")
        backend.recognize(.final("띵", span: nil))    // 트는 동안 인식 작업이 스스로 끝남(1분 제한 등)
        await settle()
        let gated = backend.recognitionCount - 1      // 트는 동안 새로 시작된 작업
        await say("띵 띵", task: gated)
        audio.setThinking(false)
        XCTAssertEqual(backend.recognitionCount, gated + 2, "트는 동안 시작된 작업도 버리고 새로 듣는다")
        await say("띵 띵 고마워", task: gated)
        clock.advance(by: 2)
        XCTAssertEqual(utterances, ["질문이에요"], "트는 동안의 글이 내 말로 나오지 않는다")
        await say("고마워")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["질문이에요", "고마워"])
    }

    func testRecognitionRestartDuringTheStartSoundStillListensAfreshAfterIt() async throws {
        audio.startSound = .chime
        try await audio.start()
        await say("띵")
        backend.recognize(.final("띵", span: nil))
        await settle()
        let gated = backend.recognitionCount - 1
        XCTAssertEqual(gated, 1)
        backend.finishStartSound()
        XCTAssertEqual(backend.recognitionCount, gated + 2)
        await say("띵 안녕", task: gated)
        clock.advance(by: 2)
        XCTAssertEqual(utterances, [])
    }

    func testQuietAddOnDuringTheCueStopsItAndKeepsTheFirstWords() async throws {
        try await audio.start()
        await sendUtterance()
        let tasks = backend.recognitionCount
        clock.advance(by: 1)
        let onset = clock.now
        await mic(-42)                   // 끼어들기 문턱(-35)보다 작은 보통 말소리
        await say("그리고 내일 것도")
        XCTAssertFalse(backend.isCuePlaying, "생각 중 소리만 날 때는 보통 말소리로 멈춘다")
        XCTAssertEqual(backend.recognitionCount, tasks + 1)
        XCTAssertEqual(backend.replays.last ?? nil, onset - VoiceCallAudio.bargeInLeadIn, "첫마디부터 다시 넣는다")
        await say("그리고 내일 것도")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances.last, "그리고 내일 것도", "덧붙인 말은 보통 말처럼 간다")
    }

    func testQuietVoiceDuringHermesSpeechIsNotBargeIn() async throws {
        try await audio.start()
        audio.setThinking(true)
        audio.enqueueSpeech("답의 첫 문장이에요. ")
        XCTAssertNotNil(audio.voicedSentence)
        await mic(-42)
        await say("답의 첫")
        clock.advance(by: 0.3)
        await mic(-42)
        clock.advance(by: 0.3)
        await mic(-42)
        XCTAssertFalse(events.contains(.bargeIn), "읽는 중에는 끼어들기 문턱을 그대로 쓴다")
        XCTAssertTrue(audio.isSpeaking)
    }

    func testSpeechInTheStartSoundTailIsReplayed() async throws {
        audio.startSound = .chime
        try await audio.start()
        clock.advance(by: 0.6)
        let onset = clock.now
        await mic(-40)
        await say("안녕")                 // 시작 소리 끝자락의 첫마디(트는 동안이라 버려진다)
        clock.advance(by: 0.2)
        await mic(-40)
        backend.finishStartSound()
        XCTAssertEqual(backend.replays.last ?? nil, onset - VoiceCallAudio.bargeInLeadIn, "첫마디부터 새 작업에 다시 넣는다")
        await say("안녕 하세요")
        clock.advance(by: 1.5)
        XCTAssertEqual(utterances, ["안녕 하세요"])
    }

    func testStartSoundEndWithoutSpeechDoesNotReplay() async throws {
        audio.startSound = .chime
        try await audio.start()
        clock.advance(by: 0.8)
        backend.finishStartSound()
        XCTAssertEqual(backend.replays.count, 2)
        XCTAssertNil(backend.replays.last ?? nil, "말이 없었으면 다시 넣지 않는다")
    }

    func testStopWhileAskingPermissionPreventsStart() async throws {
        let gate = GatedBackend()
        let audio = VoiceCallAudio(backend: gate, clock: clock)
        let starting = Task { try await audio.start() }
        await settle()
        audio.stop()
        gate.release()
        try await starting.value
        XCTAssertFalse(audio.isRunning)
        XCTAssertEqual(gate.startAudioCount, 0)
    }
}

@MainActor
private final class GatedBackend: VoiceCallAudioBackend {
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var startAudioCount = 0

    func requestPermissions() async -> Bool {
        if !released { await withCheckedContinuation { gate = $0 } }
        return true
    }
    func release() {
        released = true
        gate?.resume()
        gate = nil
    }
    func startAudio(onMicLevel: @escaping @Sendable (Float, TimeInterval) -> Void, onSpeakLevel: @escaping @Sendable (Float) -> Void,
                    onInterruption: @escaping @Sendable (VoiceCallInterruption) -> Void) throws { startAudioCount += 1 }
    func startRecognition(replayingSince since: TimeInterval?,
                          onEvent: @escaping @Sendable (DictationEvent) -> Void) throws {}
    func setInputMuted(_ muted: Bool) {}
    func speak(_ text: String, voiceIdentifier: String?, rate: Float, onStart: @escaping @MainActor () -> Void,
               onFinish: @escaping @MainActor () -> Void) {}
    func play(_ audio: ServerAudio, onStart: @escaping @MainActor () -> Void, onFinish: @escaping @MainActor (Bool) -> Void) {}
    func stopSpeaking() {}
    func startCue(_ cue: ThinkingCue) {}
    func stopCue() {}
    func playStartSound(_ sound: CallStartSound, onFinish: @escaping @MainActor () -> Void) {}
    func stopStartSound() {}
    func stopAudio() {}
}

final class VoiceCallSettingsTests: XCTestCase {
    func testEndpointDelayClampsToRangeAndTenths() {
        XCTAssertEqual(AppSettings.clampedEndpointDelay(1.5), 1.5)
        XCTAssertEqual(AppSettings.clampedEndpointDelay(0.3), 0.8)
        XCTAssertEqual(AppSettings.clampedEndpointDelay(4), 3.0)
        XCTAssertEqual(AppSettings.clampedEndpointDelay(1.23), 1.2)
        XCTAssertEqual(AppSettings.clampedEndpointDelay(.nan), 1.5)
    }

    func testSettingsStoreEndpointDelayAndVoice() {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        let settings = AppSettings(defaults: defaults, keychain: keychain)
        XCTAssertEqual(settings.voiceEndpointDelay, 1.5)
        XCTAssertNil(settings.voiceCallVoiceID)
        settings.voiceEndpointDelay = 2.2
        settings.voiceCallVoiceID = "com.apple.voice.premium.ko-KR.Yuna"
        let reloaded = AppSettings(defaults: defaults, keychain: keychain)
        XCTAssertEqual(reloaded.voiceEndpointDelay, 2.2)
        XCTAssertEqual(reloaded.voiceCallVoiceID, "com.apple.voice.premium.ko-KR.Yuna")
        defaults.set(9.0, forKey: "voiceCall.endpointDelay")
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).voiceEndpointDelay, 3.0)
        defaults.removePersistentDomain(forName: suite)
    }

    func testThinkingCueSettingPersistsWithPulseByDefault() {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).thinkingCue, .pulse, "기본은 울림")
        let settings = AppSettings(defaults: defaults, keychain: keychain)
        VoiceCallSettingsView.setThinkingCue(.hum, on: settings)
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).thinkingCue, .hum)
        VoiceCallSettingsView.setThinkingCue(nil, on: settings)
        XCTAssertNil(AppSettings(defaults: defaults, keychain: keychain).thinkingCue, "끔도 저장된다")
        defaults.set("gone", forKey: "voiceCall.thinkingCue")
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).thinkingCue, .pulse, "모르는 값은 기본")
        defaults.removePersistentDomain(forName: suite)
    }

    func testThinkingCueOptionsAreNounLabelsAndBundled() {
        XCTAssertEqual(VoiceCallSettingsView.cueOptions.map(\.title),
                       ["똑딱", "울림", "두 음", "점 세 개", "물방울", "음…", "키보드", "허밍", "끔"])
        XCTAssertEqual(VoiceCallSettingsView.cueOptions.last?.value, ThinkingCue.offValue)
        let app = Bundle(for: AppSettings.self)
        for cue in ThinkingCue.allCases {
            let url = cue.url(in: app)
            XCTAssertNotNil(url, "\(cue.fileName).wav가 앱에 있다")
            if let url { XCTAssertNoThrow(try AVAudioFile(forReading: url)) }
        }
    }

    func testCallStartSoundSettingPersistsWithChimeByDefault() {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).callStartSound, .chime, "기본은 올라가는 두 음")
        let settings = AppSettings(defaults: defaults, keychain: keychain)
        VoiceCallSettingsView.setStartSound(.swell, on: settings)
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).callStartSound, .swell)
        VoiceCallSettingsView.setStartSound(nil, on: settings)
        XCTAssertNil(AppSettings(defaults: defaults, keychain: keychain).callStartSound, "끔도 저장된다")
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).thinkingCue, .pulse, "생각 중 소리와 따로 저장")
        defaults.removePersistentDomain(forName: suite)
    }

    func testCallStartSoundOptionsAreNounLabelsAndBundled() {
        XCTAssertEqual(VoiceCallSettingsView.startSoundOptions.map(\.title),
                       ["올라가는 두 음", "도미솔", "뿝삡", "종소리", "차오르는 울림", "끔"])
        let app = Bundle(for: AppSettings.self)
        for sound in CallStartSound.allCases {
            let url = sound.url(in: app)
            XCTAssertNotNil(url, "\(sound.fileName).wav가 앱에 있다")
            if let url { XCTAssertNoThrow(try AVAudioFile(forReading: url)) }
        }
    }

    @MainActor
    func testSoundPreviewUsesPlaybackThenGivesTheSessionBack() throws {
        final class FakeSession: SoundPreviewSession {
            var calls: [String] = []
            func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                             options: AVAudioSession.CategoryOptions) throws {
                calls.append("category:\(category.rawValue):\(options.contains(.mixWithOthers) ? "mix" : "-")")
            }
            func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
                calls.append(active ? "active" : (options.contains(.notifyOthersOnDeactivation) ? "inactive:notify" : "inactive"))
            }
        }
        let session = FakeSession()
        let preview = SoundPreview(session: session)
        let url = try XCTUnwrap(ThinkingCue.pulse.url(in: Bundle(for: AppSettings.self)))
        preview.play(url)
        XCTAssertEqual(session.calls, ["category:\(AVAudioSession.Category.playback.rawValue):mix", "active"],
                       "남은 세션 종류(.record·.playAndRecord)와 상관없이 .playback으로 튼다")
        XCTAssertTrue(preview.isPlaying)
        preview.finished()               // 다 들림
        XCTAssertEqual(session.calls.last, "inactive:notify", "다른 앱 소리를 돌려준다")
        XCTAssertFalse(preview.isPlaying)
        let count = session.calls.count
        preview.play(nil)                // 끔
        XCTAssertEqual(session.calls.count, count, "끔이면 세션을 건드리지 않는다")
        preview.play(url)
        preview.stop()
        XCTAssertEqual(session.calls.suffix(3), ["category:\(AVAudioSession.Category.playback.rawValue):mix", "active", "inactive:notify"])
    }

    func testCallVoicePrefersBestKoreanVoice() {
        let voices = [
            SpeechVoiceOption(id: "en", name: "Samantha", language: "en-US", quality: .premium),
            SpeechVoiceOption(id: "yuna", name: "Yuna", language: "ko-KR", quality: .standard),
            SpeechVoiceOption(id: "yuna-e", name: "Yuna", language: "ko-KR", quality: .enhanced),
            SpeechVoiceOption(id: "minsu-p", name: "Minsu", language: "ko_KR", quality: .premium),
        ]
        XCTAssertEqual(SpeechReader.koreanVoices(in: voices).map(\.id), ["minsu-p", "yuna-e", "yuna"])
        XCTAssertEqual(SpeechReader.callVoice(among: voices, preferred: nil)?.id, "minsu-p")
        XCTAssertEqual(SpeechReader.callVoice(among: voices, preferred: "yuna")?.id, "yuna", "고른 목소리")
        XCTAssertEqual(SpeechReader.callVoice(among: voices, preferred: "gone")?.id, "minsu-p", "지워진 목소리면 가장 좋은 것")
        XCTAssertEqual(SpeechReader.callVoice(among: voices, preferred: "en")?.id, "minsu-p", "한국어만")
        XCTAssertNil(SpeechReader.callVoice(among: [voices[0]], preferred: nil))
    }
}

// MARK: - 마이크 앞 소리(실제 백엔드 층)

private func makeBuffer(_ seconds: TimeInterval, value: Float, rate: Double = 16_000) -> AVAudioPCMBuffer {
    let format = AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)!
    let frames = AVAudioFrameCount((seconds * rate).rounded())
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
    buffer.frameLength = frames
    for index in 0..<Int(frames) { buffer.floatChannelData![0][index] = value }
    return buffer
}

private func firstSample(_ buffer: AVAudioPCMBuffer) -> Float { buffer.floatChannelData![0][0] }

final class MicPrerollTests: XCTestCase {
    func testKeepsOnlyTheLastPrerollLength() {
        var preroll = MicPreroll()
        for index in 1...30 { preroll.add(makeBuffer(0.1, value: Float(index)), endingAt: Double(index) * 0.1) }
        XCTAssertEqual(preroll.duration, MicPreroll.maxDuration, accuracy: 1e-6)
        XCTAssertEqual(preroll.count, 15)
        XCTAssertEqual(preroll.buffers(since: -.infinity).map(firstSample), (16...30).map(Float.init))
    }

    func testBuffersSinceIncludeTheBufferHoldingThatMoment() {
        var preroll = MicPreroll()
        for index in 1...10 { preroll.add(makeBuffer(0.1, value: Float(index)), endingAt: Double(index) * 0.1) }
        XCTAssertEqual(preroll.buffers(since: 0.55).map(firstSample), [6, 7, 8, 9, 10], "0.5~0.6초 버퍼부터")
        XCTAssertEqual(preroll.buffers(since: 1.0), [])
        XCTAssertEqual(preroll.buffers(since: 5), [])
    }

    func testChunkCountIsBoundedForTinyBuffers() {
        var preroll = MicPreroll()
        for index in 1...1000 { preroll.add(makeBuffer(0.001, value: Float(index)), endingAt: Double(index) * 0.001) }
        XCTAssertLessThanOrEqual(preroll.count, MicPreroll.maxChunks)
        XCTAssertEqual(preroll.buffers(since: -.infinity).last.map(firstSample), 1000)
    }

    func testReplaysOnlyBuffersInTheLatestFormat() {
        var preroll = MicPreroll()
        preroll.add(makeBuffer(0.1, value: 1, rate: 16_000), endingAt: 0.1)
        preroll.add(makeBuffer(0.1, value: 2, rate: 16_000), endingAt: 0.2)
        preroll.add(makeBuffer(0.1, value: 3, rate: 48_000), endingAt: 0.3)   // 경로가 바뀌어 형식이 바뀜
        preroll.add(makeBuffer(0.1, value: 4, rate: 48_000), endingAt: 0.4)
        XCTAssertEqual(preroll.buffers(since: -.infinity).map(firstSample), [3, 4], "앞 형식의 소리는 넣지 않는다")
        XCTAssertTrue(preroll.buffers(since: -.infinity).allSatisfy { $0.format.sampleRate == 48_000 })
    }

    func testStoresCopiesAndSkipsEmptyBuffers() {
        var preroll = MicPreroll()
        let buffer = makeBuffer(0.1, value: 1)
        preroll.add(buffer, endingAt: 0.1)
        buffer.floatChannelData![0][0] = 9    // 탭이 버퍼를 다시 써도
        XCTAssertEqual(preroll.buffers(since: 0).map(firstSample), [1], "모아 둔 소리는 그대로다")
        preroll.add(makeBuffer(0, value: 2), endingAt: 0.2)
        XCTAssertEqual(preroll.count, 1)
        preroll.removeAll()
        XCTAssertEqual(preroll.count, 0)
        XCTAssertEqual(preroll.duration, 0)
    }
}

private final class FakeSink: MicAudioSink, @unchecked Sendable {
    private(set) var values: [Float] = []
    private(set) var ended = false
    func append(_ buffer: AVAudioPCMBuffer) { values.append(firstSample(buffer)) }
    func endAudio() { ended = true }
}

final class RecognitionFeedTests: XCTestCase {
    private func feedTen(_ feed: RecognitionFeed) {
        for index in 1...10 { feed.append(makeBuffer(0.1, value: Float(index)), endingAt: Double(index) * 0.1) }
    }

    func testReplayGoesFirstThenLiveAudio() {
        let feed = RecognitionFeed()
        let first = FakeSink()
        feed.replace(with: first)
        feedTen(feed)
        XCTAssertEqual(first.values, (1...10).map(Float.init))
        let second = FakeSink()
        XCTAssertTrue(feed.replace(with: second, replayingSince: 0.75) === first)
        XCTAssertEqual(second.values, [8, 9, 10])
        feed.append(makeBuffer(0.1, value: 11), endingAt: 1.1)
        XCTAssertEqual(second.values, [8, 9, 10, 11])
        XCTAssertEqual(first.values.count, 10, "앞 요청에는 더 넣지 않는다")
    }

    func testOrdinaryReplaceDoesNotReplay() {
        let feed = RecognitionFeed()
        feed.replace(with: FakeSink())
        feedTen(feed)
        let next = FakeSink()
        feed.replace(with: next)
        XCTAssertEqual(next.values, [])
        XCTAssertEqual(feed.prerollDuration, 1.0, accuracy: 1e-6, "모아 둔 소리는 다음 끼어들기를 위해 남는다")
    }

    func testMutedAudioIsNeverKept() {
        let feed = RecognitionFeed()
        feed.replace(with: FakeSink())
        feedTen(feed)
        feed.setMuted(true)
        XCTAssertEqual(feed.prerollDuration, 0, "음소거하면 모아 둔 소리를 버린다")
        feed.append(makeBuffer(0.1, value: 11), endingAt: 1.1)
        feed.setMuted(false)
        feed.append(makeBuffer(0.1, value: 12), endingAt: 1.2)
        let next = FakeSink()
        feed.replace(with: next, replayingSince: -.infinity)
        XCTAssertEqual(next.values, [12])
    }

    func testClearFreesThePreroll() {
        let feed = RecognitionFeed()
        feedTen(feed)
        XCTAssertGreaterThan(feed.prerollDuration, 0)
        feed.clear()
        XCTAssertEqual(feed.prerollDuration, 0)
        let next = FakeSink()
        feed.replace(with: next, replayingSince: -.infinity)
        XCTAssertEqual(next.values, [])
    }

    /// 탭 스레드가 소리를 넣는 동안 메인이 요청을 바꿔도 요청마다 소리가 빠짐·겹침 없이 차례대로 들어간다.
    func testTapThreadAndReplaceKeepEachRequestInOrder() {
        let feed = RecognitionFeed()
        var sinks = [FakeSink()]
        feed.replace(with: sinks[0])
        let tapDone = DispatchSemaphore(value: 0)
        let total = 3000
        DispatchQueue.global(qos: .userInteractive).async {
            for index in 1...total {
                feed.append(makeBuffer(0.01, value: Float(index)), endingAt: Double(index) * 0.01)
            }
            tapDone.signal()
        }
        for _ in 0..<200 {
            let sink = FakeSink()
            sinks.append(sink)
            feed.replace(with: sink, replayingSince: -.infinity)
        }
        tapDone.wait()
        for sink in sinks {
            XCTAssertEqual(sink.values, sink.values.sorted(), "차례가 바뀌었다")
            XCTAssertEqual(Set(sink.values).count, sink.values.count, "같은 소리가 두 번 들어갔다")
        }
        XCTAssertEqual(sinks.last?.values.last, Float(total))
    }
}

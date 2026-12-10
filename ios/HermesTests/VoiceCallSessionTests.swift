import XCTest
@testable import Hermes

@MainActor
private final class SessionClock: VoiceCallClock {
    var now: TimeInterval = 0
    private var entries: [(id: Int, at: TimeInterval, action: @MainActor () -> Void)] = []
    private var nextID = 0

    func schedule(after delay: TimeInterval, _ action: @escaping @MainActor () -> Void) -> VoiceCallTimer {
        nextID += 1
        let id = nextID
        entries.append((id, now + delay, action))
        return VoiceCallTimer { [weak self] in self?.entries.removeAll { $0.id == id } }
    }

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

/// 가짜 통화 엔진: 받은 읽기 조각·호출 횟수를 기록하고, 테스트가 엔진 이벤트를 낸다.
@MainActor
final class FakeVoiceEngine: VoiceCallEngine {
    var isRunning = false
    var isMuted = false
    var isSpeaking = false
    var micLevel: Double = 0
    var speakLevel: Double = 0
    var levelSampleInterval: TimeInterval = 0.1
    var transcript = ""
    var speakingSentence: String?
    /// 소리가 나기 시작한 문장. voicesImmediately면 읽을 글을 받자마자 그 글로 정해진다.
    var voicedSentence: String?
    /// false면 테스트가 voicedSentence를 정할 때까지 소리가 나지 않는다(서버 음성을 기다리는 중).
    var voicesImmediately = true
    var thinkingCue: ThinkingCue?
    var startSound: CallStartSound?
    /// 세션이 알린 기다림(setThinking) 차례와 지금 값. 실제 엔진처럼 끼어들면 꺼진다(다시 알려야 켜진다).
    private(set) var thinkingCalls: [Bool] = []
    private(set) var isThinking = false
    /// 테스트가 정한다: 받은 문장을 아직 읽는 중인지.
    var isPlayingSpeech = false
    var endpointDelay: TimeInterval = 1.5
    var voiceIdentifier: String?
    var onEvent: ((VoiceCallAudioEvent) -> Void)?

    var startError: Error?
    /// start가 던지지 않고 돌아오지만 열리지 않은 경우(M7).
    var startLeavesStopped = false
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var enqueued: [String] = []
    private(set) var finishCount = 0
    private(set) var stopSpeakingCount = 0
    private(set) var muteCalls: [Bool] = []
    private(set) var resumeCount = 0
    /// 끼어들기로 끊은 읽기가 남아 있다(실제 엔진처럼 다른 읽기 호출이 오면 버린다).
    private(set) var hasCutSpeech = false

    var spoken: String { enqueued.joined() }

    func start() async throws {
        startCount += 1
        if let startError { throw startError }
        if !startLeavesStopped { isRunning = true }
    }

    func stop() {
        stopCount += 1
        isRunning = false
        isSpeaking = false
        isPlayingSpeech = false
        voicedSentence = nil
    }

    func setThinking(_ thinking: Bool) {
        thinkingCalls.append(thinking)
        isThinking = thinking
    }

    func setMuted(_ muted: Bool) {
        muteCalls.append(muted)
        isMuted = muted
    }

    func enqueueSpeech(_ chunk: String) {
        hasCutSpeech = false
        enqueued.append(chunk)
        let text = chunk.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty {
            isSpeaking = true
            isPlayingSpeech = true
            if voicesImmediately { voicedSentence = text }
        }
    }

    func finishSpeech() {
        hasCutSpeech = false
        finishCount += 1
    }

    func stopSpeaking() {
        hasCutSpeech = false
        stopSpeakingCount += 1
        isSpeaking = false
        isPlayingSpeech = false
        voicedSentence = nil
    }

    func resumeSpeech() -> Bool {
        resumeCount += 1
        guard hasCutSpeech else { return false }
        hasCutSpeech = false
        isSpeaking = true
        isPlayingSpeech = true
        if voicesImmediately { voicedSentence = "이어 읽는 문장" }
        return true
    }

    /// 엔진이 끼어들기로 읽기를 끊었다(끊은 읽기는 이어 읽을 수 있게 남는다).
    func bargeIn() {
        isSpeaking = false
        isPlayingSpeech = false
        voicedSentence = nil
        isThinking = false
        hasCutSpeech = true
        emit(.bargeIn)
    }

    func emit(_ event: VoiceCallAudioEvent) { onEvent?(event) }

    /// 큐의 문장을 다 읽었다.
    func finishPlaying() {
        isSpeaking = false
        isPlayingSpeech = false
        voicedSentence = nil
        emit(.speakingFinished)
    }
}

/// 보내기 차례 세기(보내기 문은 아무 스레드에서나 불린다).
private final class SendCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int { lock.withLock { value } }
    func next() -> Int { lock.withLock { value += 1; return value } }
}

@MainActor
final class VoiceCallSessionTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!
    private var engine: FakeVoiceEngine!
    private var clock: SessionClock!

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        // n번째로 보낸 말은 09:0n:00에 서버에 닿는다. 그 턴의 답은 같은 분 안에 온다.
        api.sentAt = { n in String(format: "2026-11-14T09:%02d:00.000000+09:00", n) }
        store = ChatStore(api: api)
        await store.refresh()
        engine = FakeVoiceEngine()
        clock = SessionClock()
    }

    private func makeSession(chatId: String? = "c_1", profile: String? = nil,
                             denied: VoiceCallStartFailure = .microphoneDenied) -> VoiceCallSession {
        VoiceCallSession(request: VoiceCallStart(chatId: chatId, profile: profile), store: store, engine: engine,
                         clock: clock, callId: "call1", deniedPermission: { denied })
    }

    /// 보내기·표시 요청(가짜 API 호출)이 끝날 때까지 메인 큐를 돌린다.
    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
        for _ in 0..<30 { await Task.yield() }
    }

    /// 첫 턴(09:01) 안의 시각. minute를 주면 그 턴.
    private func at(_ second: Int, minute: Int = 1) -> String {
        String(format: "2026-11-14T09:%02d:%02d.000000+09:00", minute, second)
    }

    private func assistant(_ id: String, _ content: String, status: Status = .streaming, second: Int = 1,
                           minute: Int = 1, chat: String = "c_1") -> ChatMessage {
        var m = msg(id, chat: chat, role: .assistant, content: content, status: status, at: at(second, minute: minute))
        // 글이 길수록, 끝난 답일수록 더 새 갱신(updated_at 비교로 늦은 갱신이 덮어쓰지 않는 규칙에 맞춘다).
        m.updatedAt = at(second, minute: minute) + String(format: "%04d%d", content.count, status == .streaming ? 0 : 1)
        return m
    }

    private func tool(_ id: String, name: String, status: String, second: Int = 1) -> ChatMessage {
        var m = msg(id, role: .tool, content: name, status: .final, at: at(second))
        m.updatedAt = at(second) + (status == "running" ? "1" : "2")  // 끝난 상태가 더 새 갱신
        m.tool = ToolCall(name: name, status: status)
        return m
    }

    /// 듣는 중인 통화에서 한마디 하고 보내기가 끝난 상태로 만든다.
    private func startAndSay(_ session: VoiceCallSession, _ text: String = "로그 봐 줘") async {
        await session.begin()
        engine.emit(.utterance(text))
        await settle()
    }

    // MARK: 상태 전이

    func testFullTurnListeningSendingThinkingSpeakingListening() async {
        let session = makeSession()
        XCTAssertEqual(session.phase, .idle)
        await session.begin()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(engine.startCount, 1)

        engine.transcript = "로그 봐"
        XCTAssertEqual(session.caption, "로그 봐", "듣는 중 자막은 내 말")
        engine.emit(.utterance("로그 봐 줘"))
        engine.transcript = ""
        XCTAssertEqual(session.phase, .sending)
        await settle()
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(session.caption, "“로그 봐 줘”", "확인 중 자막은 보낸 말")
        XCTAssertEqual(api.sendCalls.map(\.chatId), ["c_1"])
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘"])
        XCTAssertEqual(api.sendVias, ["voice"], "기존 보내기 경로에 via: voice")
        XCTAssertEqual(store.messages["c_1"]?.first { $0.role == .user }?.isVoice, true)

        store.apply(.messageCreated(assistant("a1", "첫 문장입니다. 두")))
        XCTAssertEqual(engine.enqueued, ["첫 문장입니다. 두"])
        engine.voicedSentence = "첫 문장입니다."
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(session.caption, "첫 문장입니다.", "말하는 중 자막은 읽는 문장")

        store.apply(.messageUpdated(assistant("a1", "첫 문장입니다. 두 번째 문장", status: .final)))
        XCTAssertEqual(engine.enqueued, ["첫 문장입니다. 두", " 번째 문장", "\n"], "새 글만 넘기고 끝난 답은 줄을 끝내 꼬리를 읽는다")
        XCTAssertEqual(engine.finishCount, 0, "턴 끝은 잠깐 기다려 본다")
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(session.stage, .finishing)
        XCTAssertEqual(session.phase, .speaking, "남은 문장을 읽는 동안은 말하는 중")
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)

        // 다음 턴도 같은 대화로 간다. finishSpeech는 답마다 한 번.
        engine.emit(.utterance("고마워"))
        await settle()
        store.apply(.messageCreated(assistant("a2", "네.", status: .final, second: 5, minute: 2)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 2)
        XCTAssertEqual(engine.enqueued.suffix(2), ["네.", "\n"])
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(api.sendCalls.map(\.chatId), ["c_1", "c_1"])
    }

    func testPhaseStaysThinkingUntilTheVoiceStarts() async {
        engine.voicesImmediately = false
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "첫 문장입니다. 두")))
        XCTAssertEqual(engine.enqueued, ["첫 문장입니다. 두"])
        XCTAssertTrue(engine.isSpeaking, "엔진은 읽을 차례지만 아직 소리가 없다(서버 음성을 받는 중)")
        XCTAssertEqual(session.phase, .thinking)
        XCTAssertEqual(session.caption, "“로그 봐 줘”", "소리가 나기 전에는 답 글을 자막에 보이지 않는다")
        engine.voicedSentence = "첫 문장입니다."
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(session.caption, "첫 문장입니다.", "소리가 나는 순간 그 문장")
        engine.voicedSentence = nil   // 끊김·긴 틈
        XCTAssertEqual(session.phase, .thinking)
    }

    func testThinkingIsRequestedFromSendUntilTheAnswerIsRead() async {
        let session = makeSession()
        await session.begin()
        XCTAssertFalse(engine.isThinking, "듣는 중에는 기다리지 않는다")
        engine.emit(.utterance("로그 봐 줘"))
        XCTAssertEqual(session.stage, .sending)
        XCTAssertTrue(engine.isThinking, "보내자마자 생각 중")
        await settle()
        XCTAssertEqual(session.stage, .answering)
        XCTAssertTrue(engine.isThinking)
        store.apply(.messageCreated(assistant("a1", "길게 설명하면, ")))
        engine.bargeIn()
        XCTAssertFalse(engine.isThinking, "끼어들면 듣는다")
        clock.advance(by: engine.endpointDelay + VoiceCallSession.bargeInResumeGrace)
        XCTAssertEqual(session.stage, .answering)
        XCTAssertTrue(engine.isThinking, "이어 읽으면 다시 기다림(소리가 없으면 생각 중 소리)")
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 끝.", status: .final)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(session.stage, .finishing)
        XCTAssertTrue(engine.isThinking)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertFalse(engine.isThinking)
        engine.emit(.utterance("고마워"))
        XCTAssertTrue(engine.isThinking)
        session.end()
        XCTAssertFalse(engine.isThinking, "통화 끝")
    }

    func testToolActivityShowsOneLineAndOnlyAnswerTextIsSpoken() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(tool("t1", name: "search_files", status: "ok")))
        store.apply(.messageCreated(tool("t2", name: "terminal", status: "running", second: 2)))
        XCTAssertEqual(session.toolLine?.text, "명령 실행 · 도구 2개", "도구 이름은 한국어")
        XCTAssertEqual(session.toolLine?.icon, ToolCallPresentation.icon(for: "terminal"))
        XCTAssertEqual(session.phase, .thinking)
        var answer = assistant("a1", "결과입니다.", status: .final, second: 3)
        answer.reasoning = "생각 과정은 읽지 않는다"
        store.apply(.messageCreated(answer))
        clock.advance(by: 5)
        XCTAssertEqual(engine.finishCount, 0, "도는 도구가 있으면 턴이 끝나지 않았다")
        store.apply(.messageUpdated(tool("t2", name: "terminal", status: "ok", second: 2)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.spoken, "결과입니다.\n", "도구 이름·생각 과정은 읽지 않는다")
    }

    func testIntermediateAnswerThenToolKeepsTurnOpen() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "먼저 찾아볼게요.", status: .final)))
        clock.advance(by: 1)
        store.apply(.messageCreated(tool("t1", name: "search_files", status: "running", second: 2)))
        clock.advance(by: 5)
        XCTAssertEqual(engine.finishCount, 0, "중간 답 뒤 도구가 시작되면 턴은 이어진다")
        store.apply(.messageUpdated(tool("t1", name: "search_files", status: "ok", second: 2)))
        store.apply(.messageCreated(assistant("a2", "찾았어요.", status: .final, second: 3)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.spoken, "먼저 찾아볼게요.\n찾았어요.\n")
        XCTAssertEqual(session.stage, .finishing)
    }

    func testBargeInThenRealUtteranceStopsAndSendsWithoutResuming() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "길게 설명하면, ")))
        XCTAssertEqual(session.phase, .speaking)
        engine.bargeIn()
        XCTAssertEqual(session.phase, .listening)
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 나머지 내용입니다.", status: .final)))
        clock.advance(by: 1)
        XCTAssertEqual(engine.enqueued, ["길게 설명하면, "], "끊긴 동안의 답은 넘기지 않는다(화면에는 남는다)")
        engine.emit(.utterance("짧게 말해 줘"))
        await settle()
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:짧게 말해 줘"])
        clock.advance(by: 10)
        XCTAssertEqual(engine.resumeCount, 0, "말이 왔으면 이어 읽지 않는다")
        XCTAssertEqual(engine.enqueued, ["길게 설명하면, "])
        XCTAssertEqual(engine.finishCount, 0)
        XCTAssertEqual(store.messages["c_1"]?.first { $0.id == "a1" }?.content, "길게 설명하면, 나머지 내용입니다.")
    }

    func testBargeInWithoutUtteranceResumesAfterTheWindow() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "길게 설명하면, ")))
        engine.bargeIn()
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 나머지 내용입니다.")))
        let window = engine.endpointDelay + VoiceCallSession.bargeInResumeGrace
        clock.advance(by: window - 0.1)
        XCTAssertEqual(engine.resumeCount, 0, "말 끝 판단 시간 + 1초까지는 기다린다")
        XCTAssertEqual(session.phase, .listening)
        clock.advance(by: 0.1)
        XCTAssertEqual(engine.resumeCount, 1, "말이 없으면 끊긴 문장부터 이어 읽는다")
        XCTAssertEqual(session.stage, .answering)
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(engine.enqueued, ["길게 설명하면, ", "나머지 내용입니다."])
        XCTAssertEqual(api.stopCalls, [])
        XCTAssertEqual(api.sendCalls.count, 1)
        // 턴은 그대로 이어진다: 끝 신호와 90초 제한도 그대로.
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 나머지 내용입니다.", status: .final)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
    }

    func testBargeInWaitsWhileStillTalkingThenResumesWhenSilent() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        engine.bargeIn()
        engine.transcript = "음 그러니까"  // 아직 말하는 중(말 끝 전)
        clock.advance(by: engine.endpointDelay + VoiceCallSession.bargeInResumeGrace)
        XCTAssertEqual(engine.resumeCount, 0, "말하는 중이면 더 기다린다")
        engine.transcript = ""
        clock.advance(by: engine.endpointDelay + VoiceCallSession.bargeInResumeGrace)
        XCTAssertEqual(engine.resumeCount, 1)
        XCTAssertEqual(session.stage, .answering)
    }

    func testPausedAnswerTimesOutLikeAnyAnswerAfterResuming() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분만. ")))
        engine.bargeIn()
        clock.advance(by: engine.endpointDelay + VoiceCallSession.bargeInResumeGrace)
        XCTAssertEqual(session.stage, .answering)
        engine.isPlayingSpeech = false  // 이어 읽은 문장을 다 읽었고 스트림은 멈췄다
        clock.advance(by: VoiceCallSession.answerTimeout)
        XCTAssertEqual(session.stage, .notice)
        XCTAssertEqual(engine.enqueued.last, VoiceCallSession.noAnswerPhrase)
    }

    func testUtteranceDuringAnswerStopsSpeechAndSendsTheNewOne() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "첫 답의 앞부분. ")))
        engine.emit(.utterance("아니 다른 거"))
        XCTAssertEqual(engine.stopSpeakingCount, 1)
        XCTAssertEqual(session.phase, .sending)
        await settle()
        // 첫 답의 나머지는 읽지 않는다.
        store.apply(.messageUpdated(assistant("a1", "첫 답의 앞부분. 뒷부분.", status: .final)))
        XCTAssertEqual(engine.enqueued, ["첫 답의 앞부분. "])
        // 새 말의 답은 읽는다.
        store.apply(.messageCreated(assistant("a2", "다른 답입니다.", status: .final, second: 9, minute: 2)))
        XCTAssertEqual(engine.enqueued, ["첫 답의 앞부분. ", "다른 답입니다.", "\n"])
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
    }

    func testUtteranceWhileSendingIsHeldThenSentAfterTheFirst() async {
        let session = makeSession(chatId: nil)
        api.sendGate = { try await Task.sleep(for: .milliseconds(50)) }
        await session.begin()
        engine.emit(.utterance("첫 말"))
        engine.emit(.utterance("덧붙임"))
        try? await Task.sleep(for: .milliseconds(200))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.chatId), [nil, "c_new"], "새 대화가 두 번 생기지 않는다")
        XCTAssertEqual(api.sendCalls.map(\.text), ["첫 말", "덧붙임"])
        XCTAssertEqual(session.phase, .thinking)
    }

    func testHeldUtteranceAfterABargeInWhileSendingRequestsTheCueAgain() async {
        let session = makeSession(chatId: nil)
        // 첫 보내기는 금방, 덧붙인 말의 보내기는 오래 걸린다(그동안 생각 중 소리가 나야 한다).
        let sends = SendCounter()
        api.sendGate = { try await Task.sleep(for: .milliseconds(sends.next() == 1 ? 50 : 2000)) }
        await session.begin()
        engine.emit(.utterance("첫 말"))
        XCTAssertTrue(engine.isThinking)
        engine.bargeIn()                    // 생각 중 소리 위로 덧붙이기 시작(엔진이 소리를 멈춤)
        XCTAssertEqual(session.stage, .sending)
        engine.emit(.utterance("덧붙임"))
        try? await Task.sleep(for: .milliseconds(200))
        await settle()
        XCTAssertEqual(sends.count, 2)
        XCTAssertEqual(session.stage, .sending, "덧붙인 말을 보내는 중")
        XCTAssertTrue(engine.isThinking, "덧붙인 말을 보내며 다시 기다린다(생각 중 소리)")
        session.end()
    }

    func testNothingToReadGoesStraightToListening() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "ok")))
        store.apply(.messageCreated(assistant("a1", "", status: .final, second: 2)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, [], "읽을 것이 없다")
        engine.finishPlaying()  // 엔진은 읽을 게 없으면 바로 끝을 알린다
        XCTAssertEqual(session.phase, .listening)
    }

    func testStopLineEndsTheTurn() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(msg("s1", role: .system, content: ChatStore.stoppedText, at: at(3))))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
    }

    func testSpeakingFinishedBeforePendingUtteranceIsTolerated() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답.", status: .final)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        engine.finishPlaying()
        engine.emit(.utterance("그다음"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘", "그다음"])
        XCTAssertEqual(session.phase, .thinking)
    }

    // MARK: 턴 끝 신호(입력 중 틱·typing.stopped)

    func testTypingTickBeforeFinalStatusStillEndsTheTurn() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(assistant("a1", "답입니다. 끝")))
        store.apply(.typing(chatId: "c_1"))  // 코어는 2초마다 틱을 보낸다
        // 끝 표시가 틱이 켜진 채로 온다: 스토어는 행을 넣은 뒤에야 입력 중을 끈다.
        store.apply(.messageUpdated(assistant("a1", "답입니다. 끝", status: .final)))
        XCTAssertFalse(store.typingChatIds.contains("c_1"))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1, "입력 중이 꺼진 뒤 다시 판단해 턴을 끝낸다")
    }

    func testTickDuringSettleWindowReschedulesInsteadOfDropping() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답.", status: .final)))
        clock.advance(by: 1)
        store.apply(.typing(chatId: "c_1"))  // 답 뒤에 오는 틱 하나
        clock.advance(by: 5)
        XCTAssertEqual(engine.finishCount, 0, "입력 중이면 아직 끝이 아니다")
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1, "typing.stopped 뒤 끝난 답이 마지막이면 짧게만 기다린다")
    }

    func testFinalThenTypingStoppedEndsQuickly() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답.", status: .final)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, ["답.", "\n"])
    }

    func testTypingStoppedBeforeFinalStatusFlushesTailAndEndsOnFinal() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(assistant("a1", "마지막 문장")))
        store.apply(.typingStopped(chatId: "c_1"))
        XCTAssertEqual(engine.enqueued, ["마지막 문장", "\n"], "끝 표시를 기다리지 않고 마지막 문장을 읽는다")
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 0, "답이 아직 스트리밍이면 짧은 기다림으로 끝내지 않는다")
        store.apply(.messageUpdated(assistant("a1", "마지막 문장", status: .final)))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, ["마지막 문장", "\n"], "꼬리는 한 번만 끝낸다")
    }

    func testTypingStoppedWithStreamingAnswerEndsAfterDebounce() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답입니다.")))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1, "끝 표시가 늦어도 typing.stopped 뒤 조용하면 끝낸다")
    }

    func testToolOnlyTurnReturnsToListeningOnTypingStopped() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "running")))
        store.apply(.messageUpdated(tool("t1", name: "terminal", status: "ok")))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, [], "읽을 것도 `응답 없음`도 없다")
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
    }

    func testMidTurnTypingStoppedThenTickKeepsTurnOpen() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "ok")))
        store.apply(.typingStopped(chatId: "c_1"))  // 코어가 턴 중간에도 한 번 보낸다
        clock.advance(by: 1)
        store.apply(.typing(chatId: "c_1"))
        clock.advance(by: 5)
        XCTAssertEqual(engine.finishCount, 0)
        store.apply(.messageCreated(assistant("a1", "결과.", status: .final, second: 9)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
    }

    func testTypingStoppedOfEarlierTurnIsIgnoredWhileMyMessageIsQueued() async {
        let session = makeSession()
        api.sendQueued = true
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a0", "앞 턴 답.", status: .final, second: 30, minute: 0)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: 10)
        XCTAssertEqual(engine.finishCount, 0)
        XCTAssertEqual(engine.enqueued, [], "앞 턴의 답은 읽지 않는다")
        XCTAssertEqual(session.phase, .thinking)
    }

    func testFreshFinalRowRepeatingSpokenTextIsNotReadAgain() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "긴 답의 앞부분입니다. ")))
        // 60초 넘게 스트리밍하면 게이트웨이가 전체 답을 새 행으로 다시 보낸다(옛 행은 스트리밍으로 남는다).
        store.apply(.messageCreated(assistant("a2", "긴 답의 앞부분입니다. 나머지입니다.", status: .final, second: 50)))
        XCTAssertEqual(engine.enqueued, ["긴 답의 앞부분입니다. ", "나머지입니다.", "\n"], "이미 읽은 부분은 다시 읽지 않는다")
        store.apply(.messageUpdated(assistant("a1", "긴 답의 앞부분입니다. 늦은 미리보기")))
        XCTAssertEqual(engine.enqueued.count, 3, "옛 미리보기 행은 더 읽지 않는다")
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
    }

    func testRewrittenPrefixStopsForwardingThatAnswer() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "처음 글. ")))
        store.apply(.messageUpdated(assistant("a1", "고친 글. 이어지는 글.")))
        XCTAssertEqual(engine.enqueued, ["처음 글. "], "앞부분이 바뀌면 엉뚱한 곳부터 읽지 않는다")
    }

    // MARK: 새 말이 앞 턴을 멈춘다·맞장구

    func testUtteranceDuringStreamingAnswerStopsTheTurnThenSends() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "긴 답의 앞부분. ")))
        engine.emit(.utterance("아니 그거 말고"))
        XCTAssertEqual(session.phase, .sending)
        await settle()
        XCTAssertEqual(api.stopCalls, ["c_1"], "멈추기는 한 번")
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:아니 그거 말고"], "멈춘 뒤에 보낸다")
        XCTAssertNil(store.lastMutationError, "통화 중 멈추기는 안내를 띄우지 않는다")
        XCTAssertEqual(session.phase, .thinking)
    }

    func testUtteranceWhileToolsRunStopsTheTurnThenSends() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "running")))
        XCTAssertEqual(session.phase, .thinking)
        engine.emit(.utterance("그만하고 요약만"))
        await settle()
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:그만하고 요약만"])
    }

    func testUtteranceAfterFinishedTurnDoesNotStop() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답.", status: .final)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        engine.finishPlaying()
        engine.emit(.utterance("다음 질문"))
        await settle()
        XCTAssertEqual(api.stopCalls, [], "끝난 턴은 멈추지 않는다")
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘", "다음 질문"])
    }

    func testBargeInAloneOnlyStopsSpeech() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "길게 설명하면, ")))
        engine.bargeIn()
        XCTAssertEqual(session.phase, .listening)
        clock.advance(by: 30)
        await settle()
        XCTAssertEqual(api.stopCalls, [], "소리만으로는 서버의 턴을 멈추지 않는다")
        XCTAssertEqual(api.sendCalls.count, 1)
        XCTAssertEqual(session.stage, .answering, "이어 읽는다")
        // 그 뒤에 말을 마치면 그때 멈추고 보낸다.
        engine.emit(.utterance("잠깐 다른 거"))
        await settle()
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:잠깐 다른 거"])
    }

    func testFillerDuringAnswerIsIgnored() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "running")))
        engine.emit(.utterance("응응"))
        store.apply(.messageCreated(assistant("a1", "첫 문장. ", second: 2)))
        engine.emit(.utterance("네네."))
        await settle()
        XCTAssertEqual(api.sendCalls.count, 1, "맞장구는 보내지 않는다")
        XCTAssertEqual(api.stopCalls, [], "맞장구는 턴을 멈추지 않는다")
        XCTAssertEqual(engine.stopSpeakingCount, 0, "읽기도 멈추지 않는다")
        XCTAssertEqual(session.stage, .answering)
        store.apply(.messageUpdated(assistant("a1", "첫 문장. 둘째 문장.", status: .final, second: 2)))
        XCTAssertEqual(engine.enqueued, ["첫 문장. ", "둘째 문장.", "\n"], "답은 계속 읽는다")
    }

    func testFillerAfterBargeInResumesReading() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "길게 설명하면, ")))
        engine.bargeIn()
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 나머지 내용입니다.")))
        XCTAssertEqual(engine.enqueued, ["길게 설명하면, "], "끊긴 동안은 넘기지 않는다")
        engine.emit(.utterance("응"))
        await settle()
        XCTAssertEqual(engine.resumeCount, 1, "끊긴 문장부터 다시 읽는다")
        clock.advance(by: engine.endpointDelay + VoiceCallSession.bargeInResumeGrace)
        XCTAssertEqual(engine.resumeCount, 1, "기다림 타이머가 한 번 더 이어 읽지 않는다")
        XCTAssertEqual(session.stage, .answering)
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(engine.enqueued, ["길게 설명하면, ", "나머지 내용입니다."], "끊긴 동안 온 글도 이어 읽는다")
        XCTAssertEqual(api.sendCalls.count, 1)
        XCTAssertEqual(api.stopCalls, [])
        store.apply(.messageUpdated(assistant("a1", "길게 설명하면, 나머지 내용입니다.", status: .final)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1, "턴 끝도 그대로 알아본다")
    }

    func testFillerAfterBargeInOnFinishedAnswerResumesTail() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "답입니다. 꼬리.", status: .final)))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(session.stage, .finishing)
        engine.bargeIn()
        engine.emit(.utterance("오케이"))
        XCTAssertEqual(engine.resumeCount, 1)
        XCTAssertEqual(session.stage, .finishing, "남은 꼬리를 읽고")
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening, "다 읽으면 듣기로")
        XCTAssertEqual(api.sendCalls.count, 1)
    }

    func testFillerWhileListeningIsSent() async {
        let session = makeSession()
        await session.begin()
        engine.emit(.utterance("응"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.text), ["응"], "듣는 중의 맞장구는 대답이라 보낸다")
        store.apply(.messageCreated(assistant("a1", "네, 진행할게요.", status: .final)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        engine.finishPlaying()
        engine.emit(.utterance("네"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.text), ["응", "네"])
        XCTAssertEqual(api.stopCalls, [])
    }

    func testStopFailureStillSendsTheUtterance() async {
        let session = makeSession()
        await startAndSay(session)
        api.stopResult = .failure(.server(500))
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        engine.emit(.utterance("다른 거 해 줘"))
        await settle()
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:다른 거 해 줘"], "멈추기가 실패해도 보낸다")
        XCTAssertNil(store.lastMutationError)
        XCTAssertEqual(session.phase, .thinking, "통화는 이어진다")
        store.apply(.messageCreated(assistant("a2", "새 답.", status: .final, second: 5, minute: 2)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued.suffix(2), ["새 답.", "\n"])
    }

    func testStoppedTurnsLateEventsDoNotEndTheNewTurnAndStopLineIsNotSpoken() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        engine.emit(.utterance("그만, 다른 거"))
        await settle()
        XCTAssertEqual(api.stopCalls, ["c_1"])
        // 멈춘 턴의 늦은 이벤트: 중단된 답 행, `답변 중단됨` 줄, typing.stopped.
        var interrupted = assistant("a1", "앞부분. 늦은 글", second: 1)
        interrupted.status = .interrupted
        interrupted.updatedAt = at(40)
        store.apply(.messageUpdated(interrupted))
        store.apply(.messageCreated(msg("s1", role: .system, content: ChatStore.stoppedText, at: at(41))))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.answerSettleDelay * 2)
        XCTAssertEqual(engine.finishCount, 0, "멈춘 턴의 끝 신호는 새 턴의 끝이 아니다")
        XCTAssertEqual(session.phase, .thinking)
        // 새 턴의 답은 읽고 끝을 알아본다.
        store.apply(.typing(chatId: "c_1"))
        store.apply(.messageCreated(assistant("a2", "새 답입니다.", status: .final, second: 5, minute: 2)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, ["앞부분. ", "새 답입니다.", "\n"])
        XCTAssertFalse(engine.spoken.contains(ChatStore.stoppedText), "`답변 중단됨`은 읽지 않는다")
        XCTAssertTrue(store.messages["c_1"]?.contains { $0.isStopLine } == true, "대화에는 남는다")
    }

    func testNewUtteranceQueuedBehindStoppingTurnGoesOutOnce() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        api.sendQueued = true  // 코어가 아직 세션을 붙잡고 있다: 새 말은 대기열로
        engine.emit(.utterance("다른 거"))
        await settle()
        store.apply(.messageCreated(msg("s1", role: .system, content: ChatStore.stoppedText, at: at(41))))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: 10)
        XCTAssertEqual(engine.finishCount, 0)
        XCTAssertEqual(session.phase, .thinking)
        // 플러그인이 대기열에서 넘기며 created_at을 넘긴 시각으로 바꾼다.
        guard var mine = store.messages["c_1"]?.first(where: { $0.content == "다른 거" }) else { return XCTFail() }
        mine.dispatchState = "pending"
        mine.createdAt = at(30, minute: 2)
        mine.updatedAt = at(30, minute: 2)
        store.apply(.messageUpdated(mine))
        store.apply(.messageCreated(assistant("a2", "다른 답.", status: .final, second: 55, minute: 2)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, ["앞부분. ", "다른 답.", "\n"])
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘", "다른 거"], "한 번만 보낸다")
        XCTAssertEqual(api.stopCalls, ["c_1"])
    }

    func testFillerWhileSendingIsDroppedSoTheRealAnswerIsFollowed() async {
        let session = makeSession()
        api.sendGate = { try await Task.sleep(for: .milliseconds(50)) }
        await session.begin()
        engine.emit(.utterance("로그 봐 줘"))
        engine.emit(.utterance("음…"))
        try? await Task.sleep(for: .milliseconds(200))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘"], "보내는 중의 맞장구는 따로 보내지 않는다")
        store.apply(.messageCreated(assistant("a1", "로그 결과입니다.", status: .final)))
        XCTAssertEqual(engine.enqueued, ["로그 결과입니다.", "\n"], "진짜 질문의 답을 읽는다")
    }

    func testUtteranceHeldDuringSendingStopsTheJustStartedTurnThenSends() async {
        let session = makeSession()
        api.sendGate = { try await Task.sleep(for: .milliseconds(50)) }
        await session.begin()
        engine.emit(.utterance("로그 봐 줘"))
        engine.emit(.utterance("아니 어제 것만"))
        try? await Task.sleep(for: .milliseconds(250))
        await settle()
        XCTAssertEqual(api.callOrder, ["send:로그 봐 줘", "stop:c_1", "send:아니 어제 것만"], "방금 시작된 턴을 멈추고 보낸다")
        XCTAssertEqual(session.phase, .thinking)
        // 멈춘 턴의 늦은 끝 신호는 새 턴의 끝이 아니다.
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: 5)
        XCTAssertEqual(engine.finishCount, 0)
        store.apply(.messageCreated(assistant("a2", "어제 로그입니다.", status: .final, second: 5, minute: 2)))
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.stopSettleDelay)
        XCTAssertEqual(engine.finishCount, 1)
        XCTAssertEqual(engine.enqueued, ["어제 로그입니다.", "\n"])
    }

    func testHangUpWhileStoppingDoesNotSendTheUtterance() async {
        let session = makeSession()
        await startAndSay(session)
        api.stopGate = { try? await Task.sleep(for: .milliseconds(50)) }
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        engine.emit(.utterance("다른 거"))
        session.end()
        try? await Task.sleep(for: .milliseconds(200))
        await settle()
        XCTAssertEqual(api.stopCalls, ["c_1"], "멈추기는 끝까지 간다")
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘"], "끊은 뒤에는 보내지 않는다")
    }

    func testTypingStoppedDuringPauseStillEndsTheTurnAfterResume() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "확인해 볼게요. ")))
        engine.bargeIn()
        // 읽기가 멈춘 동안 턴이 도구로 끝났다.
        store.apply(.messageUpdated(assistant("a1", "확인해 볼게요. ", status: .final)))
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "running", second: 2)))
        store.apply(.messageUpdated(tool("t1", name: "terminal", status: "ok", second: 2)))
        store.apply(.typingStopped(chatId: "c_1"))
        engine.emit(.utterance("응"))
        XCTAssertEqual(session.stage, .answering)
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(engine.finishCount, 1, "멈춘 동안 온 끝 신호로 턴 끝을 알아본다(90초를 기다리지 않는다)")
    }

    func testStaleStreamingRowDoesNotSwallowListeningFiller() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))  // 끊긴 스트림(갱신이 오래전)
        engine.isPlayingSpeech = false
        clock.advance(by: VoiceCallSession.answerTimeout)
        XCTAssertEqual(session.stage, .notice)
        engine.finishPlaying()
        engine.emit(.utterance("네"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.text), ["로그 봐 줘", "네"], "오래된 스트리밍 행은 답하는 중이 아니다")
        XCTAssertEqual(api.stopCalls, [])
    }

    func testStaleTickRightAfterSendDoesNotCountAsTheNewTurn() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분. ")))
        engine.emit(.utterance("다른 거"))
        await settle()
        store.apply(.typing(chatId: "c_1"))       // 멈춘 턴의 늦은 틱(보낸 직후)
        store.apply(.typingStopped(chatId: "c_1"))  // 멈춘 턴의 늦은 끝 신호
        clock.advance(by: VoiceCallSession.answerSettleDelay * 2)
        XCTAssertEqual(engine.finishCount, 0)
        XCTAssertEqual(session.phase, .thinking)
    }

    func testFillerDetection() {
        for text in ["응", "응응", "네네.", "예", "음...", "아, 네", "어어", "그래", "그렇지!", "맞아 맞아", "오케이", "OK", "okay.", "Ok ok"] {
            XCTAssertTrue(VoiceCallFiller.isFiller(text), text)
        }
        for text in ["", " ", ".", "아니", "네 1번", "응 그거 말고", "그래서", "맞아요", "okey", "네모", "어디",
                     "네 그거 해 줘", "네, 그래요", "응 다시 해"] {
            XCTAssertFalse(VoiceCallFiller.isFiller(text), text)
        }
    }

    // MARK: 실패와 시간 제한

    func testSendFailureSpeaksNoticeThenListens() async {
        let session = makeSession()
        api.sendError = .unreachable
        await startAndSay(session)
        XCTAssertEqual(session.stage, .notice)
        XCTAssertEqual(session.phase, .speaking)
        XCTAssertEqual(engine.enqueued, [VoiceCallSession.sendFailedPhrase])
        XCTAssertEqual(engine.finishCount, 1)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
        XCTAssertEqual(store.messages["c_1"]?.last?.status, .failed, "실패한 말은 다시 보내기로 남는다")
    }

    func testDispatchFailureSpeaksNotice() async {
        let session = makeSession()
        await startAndSay(session)
        guard var mine = store.messages["c_1"]?.first(where: { $0.role == .user }) else { return XCTFail() }
        mine.dispatchState = "failed"
        mine.updatedAt = at(4)
        store.apply(.messageUpdated(mine))
        XCTAssertEqual(session.stage, .notice)
        XCTAssertEqual(engine.enqueued.last, VoiceCallSession.sendFailedPhrase)
    }

    func testNoAnswerFor90SecondsSpeaksNoAnswerThenListens() async {
        let session = makeSession()
        await startAndSay(session)
        clock.advance(by: 60)
        store.apply(.messageCreated(tool("t1", name: "terminal", status: "running")))
        clock.advance(by: 89)
        XCTAssertEqual(session.phase, .thinking, "진전이 있으면 시간을 다시 잰다")
        clock.advance(by: 1)
        XCTAssertEqual(session.stage, .notice)
        XCTAssertEqual(engine.enqueued, [VoiceCallSession.noAnswerPhrase])
        XCTAssertEqual(engine.finishCount, 1)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
        // 늦게 온 답은 읽지 않는다.
        store.apply(.messageCreated(assistant("a1", "늦은 답.", status: .final, second: 50)))
        XCTAssertEqual(engine.enqueued, [VoiceCallSession.noAnswerPhrase])
    }

    func testStalledStreamAfterPartialAnswerTimesOut() async {
        let session = makeSession()
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "앞부분만 왔어요. ")))
        clock.advance(by: 90)
        XCTAssertEqual(session.phase, .speaking, "아직 소리가 나는 중이면 기다린다")
        engine.isPlayingSpeech = false  // 받은 문장을 다 읽었다. 읽기 차례(isSpeaking)는 열려 있다
        XCTAssertTrue(engine.isSpeaking)
        clock.advance(by: 90)
        XCTAssertEqual(session.stage, .notice, "멈춘 스트림은 90초 뒤 끝낸다")
        XCTAssertEqual(engine.enqueued.last, VoiceCallSession.noAnswerPhrase)
        engine.finishPlaying()
        XCTAssertEqual(session.phase, .listening)
    }

    func testTimeoutWaitsWhileTypingContinues() async {
        let session = makeSession()
        await startAndSay(session)
        clock.advance(by: 80)
        store.apply(.typing(chatId: "c_1"))
        clock.advance(by: 10)
        XCTAssertEqual(session.phase, .thinking, "입력 중 표시가 살아 있으면 기다린다")
        XCTAssertEqual(engine.enqueued, [], "`응답 없음`을 읽지 않는다")
        // 아무 행 없이 턴이 끝났다(typing.stopped): 읽을 것 없이 바로 듣기로 간다.
        store.apply(.typingStopped(chatId: "c_1"))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        XCTAssertEqual(session.stage, .finishing)
        XCTAssertEqual(engine.enqueued, [])
    }

    func testPermissionDeniedReportsWhichPermission() async {
        engine.startError = DictationError.permissionDenied
        let session = makeSession(denied: .speechDenied)
        await session.begin()
        XCTAssertEqual(session.failure, .speechDenied)
        XCTAssertEqual(session.failure?.title, "음성 인식 권한 필요")
        XCTAssertEqual(VoiceCallStartFailure.microphoneDenied.title, "마이크 권한 필요")
        XCTAssertTrue(session.failure?.opensSettings == true)
        XCTAssertEqual(session.phase, .ended)
        XCTAssertTrue(api.callMarkerCalls.isEmpty, "시작하지 못한 통화는 표시를 남기지 않는다")
    }

    func testEngineThatDidNotStartFailsGracefully() async {
        engine.startLeavesStopped = true
        let session = makeSession()
        await session.begin()
        XCTAssertEqual(session.failure, .startFailed)
        XCTAssertEqual(session.failure?.title, "통화 시작 실패")
        XCTAssertFalse(session.failure?.opensSettings ?? true)
        await settle()
        XCTAssertTrue(api.callMarkerCalls.isEmpty)
    }

    // MARK: 대화·프로필·표시

    func testProfileChatSendsToThatConversation() async {
        var profiled = conv("c_ops")
        profiled.profile = "ops"
        api.conversationsList = [profiled]
        await store.refresh()
        let session = makeSession(chatId: "c_ops")
        await session.begin()
        engine.emit(.utterance("상태 알려 줘"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.chatId), ["c_ops"], "그 프로필 대화로 보낸다(서버가 그 프로필로 넘긴다)")
        XCTAssertEqual(api.sendProfiles, [nil], "기존 대화는 프로필을 따로 보내지 않는다")
        XCTAssertEqual(api.callMarkerCalls.map(\.chatId), ["c_ops"])
    }

    func testNewChatFirstUtteranceCreatesConversationThenStartMarker() async {
        let session = makeSession(chatId: nil, profile: "ops")
        await session.begin()
        await settle()
        XCTAssertTrue(api.callMarkerCalls.isEmpty, "새 대화는 첫 말 전에는 표시가 없다")
        engine.emit(.utterance("새로 시작"))
        await settle()
        XCTAssertEqual(api.sendCalls.first?.chatId, nil)
        XCTAssertEqual(api.sendProfiles, ["ops"], "새 대화 화면에서 고른 프로필로 보낸다")
        XCTAssertEqual(session.chatId, "c_new")
        XCTAssertEqual(api.callMarkerCalls.map(\.chatId), ["c_new"])
        XCTAssertEqual(api.callMarkerCalls.map(\.event), ["start"])
        XCTAssertEqual(store.messages["c_new"]?.last?.content, "음성 통화 시작", "시작 표시는 대화가 생긴 뒤에 붙는다")
        store.apply(.messageCreated(assistant("a1", "네.", status: .final, second: 3, chat: "c_new")))
        clock.advance(by: VoiceCallSession.answerSettleDelay)
        engine.finishPlaying()
        engine.emit(.utterance("다음"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.chatId), [nil, "c_new"])
    }

    func testNewChatProfileQuestionIsAnsweredWithDefault() async {
        api.profileRouteNext = PostMessageResponse(chatId: nil, message: nil, routed: "new", profile: nil,
                                                   profileRoute: "asked", profileCandidates: ["ops", "default"])
        let session = makeSession(chatId: nil)
        await session.begin()
        engine.emit(.utterance("이거 누구한테 물어봐"))
        await settle()
        XCTAssertEqual(api.sendProfiles, [nil, "default"], "통화 중에는 묻지 않고 기본 프로필로 보낸다")
        XCTAssertEqual(session.chatId, "c_new")
        XCTAssertTrue(store.pendingProfileAsks.isEmpty)
        XCTAssertEqual(session.phase, .thinking)
    }

    func testNewChatRouteQuestionContinuesInNewChat() async {
        api.routeNext = PostMessageResponse(chatId: nil, message: nil, routed: "ask",
                                            candidate: RouteCandidate(chatId: "c_1", title: "NAS", confidence: 0.5))
        let session = makeSession(chatId: nil)
        await session.begin()
        engine.emit(.utterance("NAS 다시"))
        await settle()
        XCTAssertEqual(api.sendCalls.map(\.route), [true, false])
        XCTAssertEqual(api.sendCalls.map(\.chatId), [nil, nil], "묻지 않고 새 대화로")
        XCTAssertTrue(store.pendingAsks.isEmpty)
        XCTAssertEqual(session.chatId, "c_new")
    }

    func testStartAndEndMarkersOnceWithRoundedDuration() async {
        let session = makeSession()
        var ended = 0
        session.onEnded = { ended += 1 }
        await session.begin()
        clock.advance(by: 65.4)
        XCTAssertEqual(session.elapsedSeconds, 65)
        session.end()
        session.end()
        await session.waitForMarkers()
        XCTAssertEqual(engine.stopCount, 1)
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(api.callMarkerCalls.map(\.event), ["start", "end"])
        XCTAssertEqual(api.callMarkerCalls.map(\.callId), ["call1", "call1"], "한 통화는 call_id 하나")
        XCTAssertEqual(api.callMarkerCalls.last?.durationS, 65)
        XCTAssertEqual(session.phase, .ended)
        clock.advance(by: 30)
        XCTAssertEqual(session.elapsedSeconds, 65, "끝난 뒤에는 시간이 멈춘다")
    }

    func testEndMarkerWaitsForSlowStartMarker() async {
        api.callMarkerGate = { try? await Task.sleep(for: .milliseconds(50)) }
        let session = makeSession()
        await session.begin()
        clock.advance(by: 3)
        session.end()
        await session.waitForMarkers()
        XCTAssertEqual(api.callMarkerCalls.map(\.event), ["start", "end"], "대화에는 시작 → 끝 순서로 남는다")
    }

    func testInterruptionEndsCallAndPostsEndMarkerOnce() async {
        let session = makeSession()
        var ended = 0
        session.onEnded = { ended += 1 }
        await startAndSay(session)
        store.apply(.messageCreated(assistant("a1", "읽는 중. ")))
        clock.advance(by: 12)
        engine.emit(.interrupted(.background))
        engine.emit(.interrupted(.audioSession))
        await session.waitForMarkers()
        XCTAssertEqual(session.endReason, .interrupted(.background))
        XCTAssertEqual(session.phase, .ended)
        XCTAssertEqual(ended, 1)
        XCTAssertEqual(api.callMarkerCalls.map(\.event), ["start", "end"])
        XCTAssertEqual(api.callMarkerCalls.last?.durationS, 12)
        store.apply(.messageUpdated(assistant("a1", "읽는 중. 끝난 뒤.", status: .final)))
        XCTAssertEqual(engine.enqueued, ["읽는 중. "], "끝난 뒤에는 읽지 않는다")
        XCTAssertNil(store.onChatChange, "끝나면 스토어 연결을 푼다")
    }

    func testEndingNewChatWhileFirstSendIsInFlightStillLeavesMarkers() async {
        api.sendGate = { try await Task.sleep(for: .milliseconds(50)) }
        let session = makeSession(chatId: nil)
        await session.begin()
        clock.advance(by: 4)
        engine.emit(.utterance("첫 말"))
        session.end()
        try? await Task.sleep(for: .milliseconds(150))
        await settle()
        await session.waitForMarkers()
        XCTAssertEqual(session.chatId, "c_new")
        XCTAssertEqual(api.callMarkerCalls.map(\.event), ["start", "end"])
        XCTAssertEqual(api.callMarkerCalls.last?.durationS, 4)
    }

    func testMuteTogglesTheEngine() async {
        let session = makeSession()
        await session.begin()
        XCTAssertFalse(session.isMuted)
        session.toggleMute()
        XCTAssertTrue(session.isMuted)
        session.toggleMute()
        XCTAssertFalse(session.isMuted)
        XCTAssertEqual(engine.muteCalls, [true, false])
        XCTAssertEqual(session.phase, .listening, "음소거는 상태를 바꾸지 않는다")
    }

    func testEndDuringPermissionPromptDoesNotStart() async {
        let session = makeSession()
        session.end()
        XCTAssertEqual(session.phase, .ended)
        await session.begin()
        XCTAssertEqual(engine.startCount, 0, "끝난 통화는 다시 시작하지 않는다")
    }

    // MARK: 표시 형식

    func testElapsedAndBannerFormat() {
        XCTAssertEqual(VoiceCallFormat.elapsed(0), "0:00")
        XCTAssertEqual(VoiceCallFormat.elapsed(42), "0:42")
        XCTAssertEqual(VoiceCallFormat.elapsed(605), "10:05")
        XCTAssertEqual(VoiceCallFormat.elapsed(3723), "1:02:03")
        XCTAssertEqual(VoiceCallFormat.elapsed(-3), "0:00")
        XCTAssertEqual(VoiceCallFormat.banner(42), "통화 중 0:42")
    }

    func testPhaseAccessibilityTexts() {
        XCTAssertEqual(VoiceCallPhase.listening.accessibilityText, "듣는 중")
        XCTAssertEqual(VoiceCallPhase.sending.accessibilityText, "확인 중")
        XCTAssertEqual(VoiceCallPhase.thinking.accessibilityText, "확인 중")
        XCTAssertEqual(VoiceCallPhase.speaking.accessibilityText, "말하는 중")
    }

    func testCallMarkerAndVoiceTagDetection() {
        let start = msg("s", role: .system, content: "음성 통화 시작", at: at(1))
        let end = msg("e", role: .system, content: "음성 통화 · 1분 5초", at: at(2))
        let other = msg("o", role: .system, content: ChatStore.stoppedText, at: at(3))
        XCTAssertTrue(start.isCallMarker)
        XCTAssertTrue(end.isCallMarker)
        XCTAssertFalse(other.isCallMarker)
        XCTAssertEqual(SystemMessageStyle.of(end), .notice(stop: false), "가운데 짧은 안내로 보인다")
        var user = msg("u", role: .user, content: "말", at: at(4))
        XCTAssertFalse(user.isVoice)
        user.via = "voice"
        XCTAssertTrue(user.isVoice)
    }
}

@MainActor
final class VoiceCallControllerTests: XCTestCase {
    private final class SilentSynth: SpeechSynthesizing {
        var voiceLanguages: [String] = ["ko-KR"]
        var stops = 0
        func speak(_ text: String, language: String?, rate: Float,
                   onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {}
        func pause() {}
        func resume() {}
        func stop() { stops += 1 }
    }

    private func settle() async {
        for _ in 0..<30 { await Task.yield() }
        try? await Task.sleep(for: .milliseconds(5))
    }

    func testShowChatKeepsCallForBannerAndEndClearsIt() async {
        let api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        let store = ChatStore(api: api)
        let suite = "hermes.tests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        settings.voiceEndpointDelay = 2.4
        settings.voiceCallVoiceID = "v.enhanced"
        settings.thinkingCue = .hmm
        settings.callStartSound = .bell
        let synth = SilentSynth()
        let speech = SpeechReader(synthesizer: synth)
        let engine = FakeVoiceEngine()
        let voices = [SpeechVoiceOption(id: "v.premium", name: "Yuna", language: "ko-KR", quality: .premium),
                      SpeechVoiceOption(id: "v.enhanced", name: "Sora", language: "ko-KR", quality: .enhanced)]
        let controller = VoiceCallController(store: store, settings: settings, speech: speech,
                                             makeEngine: { engine }, installedVoices: { voices })
        controller.start(VoiceCallStart(chatId: "c_1", profile: nil))
        await settle()
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(engine.endpointDelay, 2.4, "설정의 말 끝 판단 시간")
        XCTAssertEqual(engine.voiceIdentifier, "v.enhanced", "설정에서 고른 목소리")
        XCTAssertEqual(engine.thinkingCue, .hmm, "설정에서 고른 생각 중 소리")
        XCTAssertEqual(engine.startSound, .bell, "설정에서 고른 통화 시작 소리")
        XCTAssertEqual(controller.session?.phase, .listening)

        controller.showChat()
        XCTAssertFalse(controller.isPresented, "글로 보기: 화면은 내려가고")
        XCTAssertEqual(controller.session?.isActive, true, "통화는 이어진다(띠가 보인다)")
        // 통화 중에 다시 통화 버튼을 눌러도 새 통화가 아니라 그 통화로 돌아간다.
        controller.start(VoiceCallStart(chatId: "c_2", profile: nil))
        XCTAssertTrue(controller.isPresented)
        XCTAssertEqual(controller.session?.request.chatId, "c_1")
        controller.showChat()
        controller.showCall()
        XCTAssertTrue(controller.isPresented, "띠를 누르면 통화 화면으로")

        controller.end()
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.session, "끝나면 띠가 사라진다")
        XCTAssertNil(controller.notice, "직접 끝내면 안내 없음")
        controller.showCall()
        XCTAssertFalse(controller.isPresented, "끝난 통화로는 돌아가지 않는다")
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func testAudioFeaturesAreLockedWhileACallIsOpen() async {
        let api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        let store = ChatStore(api: api)
        let suite = "hermes.tests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        let engine = FakeVoiceEngine()
        let controller = VoiceCallController(store: store, settings: settings, speech: SpeechReader(synthesizer: SilentSynth()),
                                             makeEngine: { engine }, installedVoices: { [] })
        XCTAssertFalse(controller.locksAudioFeatures)
        controller.start(VoiceCallStart(chatId: "c_1", profile: nil))
        XCTAssertTrue(controller.locksAudioFeatures, "권한을 묻는 동안부터")
        await settle()
        controller.showChat()
        XCTAssertTrue(controller.locksAudioFeatures, "글로 보기 중에도 받아쓰기·소리 내어 읽기는 꺼진다")
        controller.end()
        XCTAssertFalse(controller.locksAudioFeatures, "끝나면 다시 쓸 수 있다")
        XCTAssertEqual(VoiceCallController.audioLockedHint, "통화 중에는 쓸 수 없음")
    }

    /// 통화가 쓰는 대화는 화면을 떠나도 창을 줄이지 않는다(최종 검토 M2): 통화가 그 턴의 행을 창에서 찾아 읽는다.
    /// 다른 대화는 줄이고, 통화가 끝나면 그 대화도 줄인다.
    func testLeavingTheCallsChatKeepsItsWindowUntilTheCallEnds() async {
        let api = FakeAPI()
        api.windowedServer = true
        api.conversationsList = [conv("c_1"), conv("c_2")]
        api.serverMessages = (0..<70).map { i in
            msg(String(format: "m_%03d", i), role: i % 5 == 0 ? .user : .assistant,
                at: String(format: "2026-11-14T08:%02d:%02d.000000+09:00", i / 60, i % 60))
        }
        let store = ChatStore(api: api, policy: ChatWindowPolicy(max: 60, keep: 40, page: 20, protect: 10))
        await store.open("c_1")
        await store.loadOlder("c_1")
        let floor = store.window(for: "c_1")?.floor
        XCTAssertEqual(floor, api.serverMessages[0].createdAt)
        let suite = "hermes.tests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        let engine = FakeVoiceEngine()
        let controller = VoiceCallController(store: store, settings: settings, speech: SpeechReader(synthesizer: SilentSynth()),
                                             makeEngine: { engine }, installedVoices: { [] })
        controller.start(VoiceCallStart(chatId: "c_1", profile: nil))
        await settle()
        controller.showChat()
        XCTAssertTrue(controller.holdsWindow(of: "c_1"))
        XCTAssertFalse(controller.holdsWindow(of: "c_2"))
        store.shrinkOnLeave("c_1")
        XCTAssertEqual(store.window(for: "c_1")?.floor, floor, "통화 중에는 그대로")
        XCTAssertTrue(store.messages["c_1"]?.contains { $0.id == "m_000" } == true)
        controller.end()
        XCTAssertFalse(controller.holdsWindow(of: "c_1"))
        store.shrinkOnLeave("c_1")
        // 통화 시작·끝 표시 줄도 최신 행이라 남는 확인된 행 수는 그만큼 줄 수 있다(자른 자리는 질문 앞).
        XCTAssertGreaterThanOrEqual(store.window(for: "c_1")?.floor ?? "", api.serverMessages[50].createdAt,
                                    "통화가 끝나면 최신 한 페이지 근처로")
        XCTAssertFalse(store.messages["c_1"]?.contains { $0.id == "m_000" } == true)
        UserDefaults().removePersistentDomain(forName: suite)
    }

    func testInterruptedCallShowsEndNotice() async {
        let api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        let store = ChatStore(api: api)
        let suite = "hermes.tests.\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        let engine = FakeVoiceEngine()
        let controller = VoiceCallController(store: store, settings: settings, speech: SpeechReader(synthesizer: SilentSynth()),
                                             makeEngine: { engine }, installedVoices: { [] })
        controller.start(VoiceCallStart(chatId: "c_1", profile: nil))
        await settle()
        engine.emit(.interrupted(.audioSession))
        XCTAssertFalse(controller.isPresented)
        XCTAssertNil(controller.session)
        XCTAssertEqual(controller.notice, "통화 끝")
        XCTAssertNil(engine.voiceIdentifier, "설치된 한국어 목소리가 없으면 시스템 기본")
    }
}

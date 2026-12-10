import XCTest
import AVFoundation
@testable import Hermes

/// 시간을 손으로 앞당기는 시계(ServerSpeech의 2초 마감용).
@MainActor
final class ManualClock: VoiceCallClock {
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

/// 가짜 서버 TTS: 요청을 붙들고 있다가 테스트가 respond로 답한다. 취소된 요청은 cancelled에 남는다.
@MainActor
final class FakeTTS {
    private(set) var requested: [String] = []
    private(set) var cancelled: [String] = []
    private var pending: [(id: Int, text: String, continuation: CheckedContinuation<ServerAudio, Error>)] = []
    private var nextID = 0

    var fetch: ServerSpeech.Fetch { { [self] text in try await self.handle(text) } }
    var pendingTexts: [String] { pending.map(\.text) }

    static func audio(_ text: String) -> ServerAudio { ServerAudio(data: Data(text.utf8), contentType: "audio/mpeg") }

    private func handle(_ text: String) async throws -> ServerAudio {
        nextID += 1
        let id = nextID
        requested.append(text)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    cancelled.append(text)
                    continuation.resume(throwing: CancellationError())
                } else {
                    pending.append((id, text, continuation))
                }
            }
        } onCancel: {
            MainActor.assumeIsolated { self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let index = pending.firstIndex(where: { $0.id == id }) else { return }
        let entry = pending.remove(at: index)
        cancelled.append(entry.text)
        entry.continuation.resume(throwing: CancellationError())
    }

    /// 가장 오래 기다린 그 글의 요청에 답한다. 기본은 그 글의 소리.
    func respond(_ text: String, _ result: Result<ServerAudio, Error>? = nil) {
        guard let index = pending.firstIndex(where: { $0.text == text }) else { return XCTFail("기다리는 요청 없음: \(text)") }
        let entry = pending.remove(at: index)
        entry.continuation.resume(with: result ?? .success(Self.audio(text)))
    }
}

/// 메인 큐와 작업이 돌 틈을 준다(가짜 TTS 요청이 시작되고 답이 메인으로 돌아오게).
@MainActor
func settleTasks(_ rounds: Int = 20) async {
    for _ in 0..<rounds { await Task.yield() }
}

@MainActor
private final class FakePlayer: ServerAudioPlaying {
    private(set) var played: [(audio: ServerAudio, rate: Float)] = []
    private(set) var stops = 0
    private(set) var paused = false
    var accepts = true
    private var finish: ((ServerPlayOutcome) -> Void)?

    func play(_ audio: ServerAudio, rate: Float, onFinish: @escaping @MainActor (ServerPlayOutcome) -> Void) {
        played.append((audio, rate))
        if accepts { finish = onFinish } else { onFinish(.unplayable) }
    }
    func pause() { paused = true }
    func resume() { paused = false }
    func stop() {
        stops += 1
        finish = nil
    }
    func finishPlaying() {
        let f = finish
        finish = nil
        f?(.finished)
    }
    /// 전화·Siri·알람이 세션을 끊었다.
    func interrupt() {
        let f = finish
        finish = nil
        f?(.interrupted)
    }
    var playedTexts: [String] { played.map { String(decoding: $0.audio.data, as: UTF8.self) } }
}

@MainActor
private final class DeviceSynth: SpeechSynthesizing {
    var voiceLanguages: [String] = ["ko-KR"]
    private(set) var spoken: [(text: String, language: String?, rate: Float)] = []
    private(set) var stops = 0
    private(set) var paused = false
    var onRange: ((NSRange) -> Void)?
    var onFinish: (() -> Void)?
    var onInterrupted: (() -> Void)?

    func speak(_ text: String, language: String?, rate: Float,
               onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {
        speak(text, language: language, rate: rate, onRange: onRange, onFinish: onFinish, onInterrupted: onFinish)
    }
    func speak(_ text: String, language: String?, rate: Float, onRange: @escaping (NSRange) -> Void,
               onFinish: @escaping () -> Void, onInterrupted: @escaping () -> Void) {
        spoken.append((text, language, rate))
        self.onRange = onRange
        self.onFinish = onFinish
        self.onInterrupted = onInterrupted
    }
    /// 시스템이 지금 문장을 끊었다(didCancel).
    func interrupt() {
        let f = onInterrupted
        onInterrupted = nil
        onFinish = nil
        f?()
    }
    func pause() { paused = true }
    func resume() { paused = false }
    func stop() { stops += 1 }
    func finish() {
        let f = onFinish
        onFinish = nil
        f?()
    }
}

/// 0.3초 440Hz 모노 16kHz MP3(ffmpeg로 만든 792바이트). Edge가 주는 형식(audio/mpeg)과 같다.
private let toneMP3 = Data(base64Encoded: "//MoxAALwALNv0EYAqkAZLh/+AAD4Pg+D58EIPg+CDjkuD4Pg/wQdg+f/5QP8HDmIAf1g4cyAP8CO5/oaUoF//4NAE9feP39//MoxAwQMOaIAZuQADCi84RmBhkcYogUUPHFQHyDeEPhAcYt6ADqHcxAhzhzij/kVIqZF4vf+iiYiI99YKiI9/BVhAAJBG/5//MoxAYMkGJiGd0IAv/6yy3yGlpKSBgCmDQ3mnwqHDI8GJYoGFQNmCQdkoFqwy24eJ//7/9/v//71SAABA4IYGB///5Yxp3V//MoxA4QIGo9vt+0gIVKoQAYNFDBkEzPuMZijozhRPjAmA1BxY6G8yZsOPL1gadtDPu+v/Gfz37f6qqv///+5SAABJBEJAB8//MoxAgOaGJZvg9ySsA1diDS00AqBZgYJhlj8RsoOBg2CphhmlMX+ZvOWwz61O2PXpd/Iet3//r+j2oT91NaqAAAFtsEFnBH//MoxAkMCF5qXgm4Qs5lSh8IYuRBADVITggYH0qyARJ/UNwW+/07Jj9n7P/+z///V/+j9NUBQAWJANY00ahlwlVQuGMVJMtf//MoxBMNGGJYdga6KlTZ4ZwEBzDTA0Ji9jJZdZDi/v///9//+p3/6XffR2UZ7QqAAAACSQMCAH+nWm4AXmIgCAIcmNGQmfYq//MoxBkMwF5iXg9wSpgQBBeA0vVK3k+Zd/q0bP2q///6P///+vZpiAAAg2wFGAGH//6/92M5XI2UBQWNqIzxyEMD19hUHU7i//MoxCEM0Fp+X1sAAuFnQx9tdF0eXfzH//+zd//d+6rCgggSiwABnDEGkrC/8CLnLqoTv8wEJOVOlCjCCH/A3IIG54nMY4QW//MoxCgXOQ6MVZugABBbjmEENDMWaKBFAkO9N6Ec4c4mSKkV/+ZF4vGJdLv8RBUFWe9EDBUFREFfovRAoSBoSnQ7TEFNRTQu//MoxAYAAANIAcAAADBVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV")!

private func rmsDecibels(_ buffer: AVAudioPCMBuffer) -> Float {
    guard let channel = buffer.floatChannelData?[0] else { return -160 }
    return VoiceCallAudio.rmsDecibels(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
}

@MainActor
final class ServerSpeechTests: XCTestCase {
    private var clock: ManualClock!
    private var tts: FakeTTS!
    private var speech: ServerSpeech!
    private var results: [ServerAudio?] = []

    override func setUp() async throws {
        clock = ManualClock()
        tts = FakeTTS()
        speech = ServerSpeech(clock: clock, fetch: tts.fetch)
        results = []
    }

    private func ask(_ text: String) {
        speech.audio(for: text) { [unowned self] in self.results.append($0) }
    }

    // MARK: 엔진별 마감

    private func session(engine: String?) async -> ServerSpeech {
        let probed = ServerSpeech(clock: clock, engine: { engine }, fetch: tts.fetch)
        probed.reset()
        await settleTasks()
        return probed
    }

    func testDeadlineFollowsEngine() async {
        let heygen = await session(engine: "heygen")
        XCTAssertEqual(heygen.deadline, 4.5)
        for engine in ["hermes", nil] as [String?] {
            let other = await session(engine: engine)
            XCTAssertEqual(other.deadline, 2)
        }
        XCTAssertEqual(speech.deadline, 2, "엔진을 묻지 않으면 기본")
    }

    func testHeygenWaitsLongerAndHermesDoesNot() async {
        let heygen = await session(engine: "heygen")
        heygen.audio(for: "하나.") { [unowned self] in self.results.append($0) }
        await settleTasks()
        clock.advance(by: 4.4)
        XCTAssertTrue(results.isEmpty, "HeyGen은 4.5초까지 기다린다")
        tts.respond("하나.")
        await settleTasks()
        XCTAssertEqual(results, [FakeTTS.audio("하나.")])
        heygen.reset()

        let hermes = await session(engine: "hermes")
        hermes.audio(for: "둘.") { [unowned self] in self.results.append($0) }
        await settleTasks()
        clock.advance(by: 2)
        XCTAssertEqual(results.last!, nil, "Hermes는 2초")
    }

    func testHeygenDeadlineCountsPrefetchTimeAlreadySpent() async {
        let heygen = await session(engine: "heygen")
        heygen.prefetch("미리.")
        await settleTasks()
        clock.advance(by: 4.6)   // 앞 문장을 읽는 동안 답이 없었다
        heygen.audio(for: "미리.") { [unowned self] in self.results.append($0) }
        XCTAssertEqual(results, [nil], "미리 받기에 쓴 시간도 마감에 든다(4.5초)")
    }

    func testEachSessionRereadsTheEngine() async {
        final class Box: @unchecked Sendable { var engine: String? = "heygen" }
        let box = Box()
        let probed = ServerSpeech(clock: clock, engine: { box.engine }, fetch: tts.fetch)
        probed.reset()
        await settleTasks()
        XCTAssertEqual(probed.deadline, 4.5)
        box.engine = "hermes"
        XCTAssertEqual(probed.deadline, 4.5, "세션 도중에는 바꾸지 않는다")
        probed.reset()
        await settleTasks()
        XCTAssertEqual(probed.deadline, 2)
    }

    /// 답을 늦게 주는 엔진 확인.
    private final class ProbeGate: @unchecked Sendable {
        private var continuation: CheckedContinuation<String?, Never>?
        func probe() async -> String? { await withCheckedContinuation { continuation = $0 } }
        func release(_ engine: String?) {
            continuation?.resume(returning: engine)
            continuation = nil
        }
    }

    func testRememberedEngineSetsTheFirstDeadlineBeforeTheProbeAnswers() async {
        let gate = ProbeGate()
        let probed = ServerSpeech(clock: clock, engine: { await gate.probe() }, lastEngine: { "heygen" }, fetch: tts.fetch)
        XCTAssertEqual(probed.deadline, 4.5, "만들자마자")
        probed.reset()
        await settleTasks()
        XCTAssertEqual(probed.deadline, 4.5, "확인 전에도 마지막으로 안 엔진의 마감")
        gate.release("hermes")
        await settleTasks()
        XCTAssertEqual(probed.deadline, 2)
    }

    func testProbeLandingLaterExtendsTheWaitingSentence() async {
        let gate = ProbeGate()
        let probed = ServerSpeech(clock: clock, engine: { await gate.probe() }, fetch: tts.fetch)
        probed.reset()
        await settleTasks()
        probed.audio(for: "느린.") { [unowned self] in self.results.append($0) }
        await settleTasks()
        clock.advance(by: 1)
        gate.release("heygen")   // 이미 기다리는 문장: 2초 타이머가 4.5초로
        await settleTasks()
        clock.advance(by: 2.5)   // 3.5초
        XCTAssertTrue(results.isEmpty, "예전 2초 타이머가 남아 있으면 여기서 끊긴다")
        clock.advance(by: 1.0)   // 4.5초
        XCTAssertEqual(results, [nil])
    }

    func testProbeLandingShorterExpiresASentenceThatAlreadyWaitedTooLong() async {
        let gate = ProbeGate()
        let probed = ServerSpeech(clock: clock, engine: { await gate.probe() }, lastEngine: { "heygen" }, fetch: tts.fetch)
        probed.reset()
        await settleTasks()
        probed.audio(for: "하나.") { [unowned self] in self.results.append($0) }
        await settleTasks()
        clock.advance(by: 3)
        XCTAssertTrue(results.isEmpty)
        gate.release("hermes")
        await settleTasks()
        XCTAssertEqual(results, [nil], "새 마감(2초)을 이미 넘었다")
    }

    func testRememberedEngineIsStored() {
        let defaults = UserDefaults(suiteName: "appvoice-\(UUID().uuidString)")!
        XCTAssertNil(AppSettings.rememberedTTSEngine(defaults: defaults))
        AppSettings.rememberTTSEngine("heygen", defaults: defaults)
        XCTAssertEqual(AppSettings.rememberedTTSEngine(defaults: defaults), "heygen")
    }

    // MARK: 오디오 → 엔진 PCM

    func testMP3DecodesToEnginePlayerFormat() throws {
        // 통화 엔진의 플레이어 노드 형식: 목소리 표본 빈도의 Float32 모노(SystemVoiceCallBackend.speechFormat).
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let pcm = try ServerSpeechDecoder.pcm(from: ServerAudio(data: toneMP3, contentType: "audio/mpeg"), format: format)
        XCTAssertEqual(pcm.format, format, "플레이어 노드에 그대로 예약할 수 있는 형식")
        let seconds = Double(pcm.frameLength) / format.sampleRate
        XCTAssertEqual(seconds, 0.3, accuracy: 0.15)
        XCTAssertGreaterThan(rmsDecibels(pcm), -30, "소리가 남아 있다")
    }

    func testStereoWAVIsResampledAndMixedDown() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("tts-test-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let source = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2))
        do {
            let file = try AVAudioFile(forWriting: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 2,
                AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false,
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: source, frameCapacity: 9600))
            buffer.frameLength = 9600
            for channel in 0..<2 {
                for i in 0..<9600 { buffer.floatChannelData![channel][i] = 0.5 * sin(Float(i) * 2 * .pi * 440 / 48000) }
            }
            try file.write(from: buffer)
        }
        let data = try Data(contentsOf: url)
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1))
        let pcm = try ServerSpeechDecoder.pcm(from: ServerAudio(data: data, contentType: "audio/wav"), format: format)
        XCTAssertEqual(pcm.format, format)
        XCTAssertEqual(Double(pcm.frameLength), 4800, accuracy: 100)
        XCTAssertGreaterThan(rmsDecibels(pcm), -20)
    }

    func testUnreadableAudioThrows() {
        let format = AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1)!
        XCTAssertThrowsError(try ServerSpeechDecoder.pcm(from: ServerAudio(data: Data("not audio".utf8), contentType: "audio/mpeg"),
                                                         format: format))
        XCTAssertThrowsError(try ServerSpeechDecoder.pcm(from: ServerAudio(data: Data(), contentType: nil), format: format))
    }

    func testFileExtensionFollowsContentType() {
        XCTAssertEqual(ServerSpeechDecoder.fileExtension(for: "audio/mpeg"), "mp3")
        XCTAssertEqual(ServerSpeechDecoder.fileExtension(for: "audio/wav; charset=binary"), "wav")
        XCTAssertEqual(ServerSpeechDecoder.fileExtension(for: "audio/mp4"), "m4a")
        XCTAssertEqual(ServerSpeechDecoder.fileExtension(for: "audio/ogg"), "ogg")
        XCTAssertEqual(ServerSpeechDecoder.fileExtension(for: nil), "mp3")
    }

    // MARK: 긴 문장 쪼개기

    func testShortTextIsOnePiece() {
        XCTAssertEqual(ServerSpeech.pieces("  안녕하세요.  "), ["안녕하세요."])
        XCTAssertEqual(ServerSpeech.pieces("   "), [])
    }

    func testTextOverLimitSplitsAtSpaces() {
        let words = (0..<400).map { "단어\($0)" }
        let text = words.joined(separator: " ")
        XCTAssertGreaterThan(text.unicodeScalars.count, 1000)
        let pieces = ServerSpeech.pieces(text)
        XCTAssertGreaterThan(pieces.count, 1)
        XCTAssertTrue(pieces.allSatisfy { $0.unicodeScalars.count <= ServerSpeech.maxCharacters })
        XCTAssertEqual(pieces.joined(separator: " "), text, "공백에서만 자른다(단어가 잘리지 않는다)")
    }

    func testTextWithoutSpacesIsCutAtLimit() {
        let text = String(repeating: "가", count: 2500)
        let pieces = ServerSpeech.pieces(text)
        XCTAssertEqual(pieces.map { $0.count }, [1000, 1000, 500])
    }

    func testLimitCountsUnicodeScalarsLikeTheServer() {
        // "👍🏽"는 한 글자(Character)지만 스칼라 2개다. 서버(파이썬 len)는 2로 센다.
        let text = String(repeating: "👍🏽", count: 600)
        let pieces = ServerSpeech.pieces(text)
        XCTAssertTrue(pieces.allSatisfy { $0.unicodeScalars.count <= 1000 })
        XCTAssertEqual(pieces.joined(), text)
    }

    func testSentenceRangesSplitAtTerminatorsAndLines() {
        let text = "첫 문장이에요. 둘째는 \"인용\"이에요!\n셋째 줄\n\n3.14는 숫자"
        let sentences = ServerSpeech.sentenceRanges(in: text).map { (text as NSString).substring(with: $0) }
        XCTAssertEqual(sentences, ["첫 문장이에요.", "둘째는 \"인용\"이에요!", "셋째 줄", "3.14는 숫자"])
    }

    // MARK: 요청·마감·미리 받기

    func testAudioThatArrivesInTimeIsUsed() async {
        ask("하나.")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나."])
        clock.advance(by: 1.9)
        XCTAssertTrue(results.isEmpty)
        tts.respond("하나.")
        await settleTasks()
        XCTAssertEqual(results, [FakeTTS.audio("하나.")])
    }

    func testSlowServerFallsBackAfterTwoSeconds() async {
        ask("느린 문장.")
        await settleTasks()
        clock.advance(by: 1.9)
        XCTAssertTrue(results.isEmpty)
        clock.advance(by: 0.1)
        XCTAssertEqual(results, [nil], "2초가 지나면 그 문장은 기본 음성")
        await settleTasks()
        XCTAssertEqual(tts.cancelled, ["느린 문장."], "늦은 요청은 버린다")
        clock.advance(by: 5)
        XCTAssertEqual(results.count, 1, "한 번만 알린다")
    }

    func testFailureFallsBackRightAway() async {
        ask("실패.")
        await settleTasks()
        tts.respond("실패.", .failure(APIError.server(502)))
        await settleTasks()
        XCTAssertEqual(results, [nil])
    }

    func testBusyServerFallsBackForThatSentenceOnly() async {
        ask("하나.")
        await settleTasks()
        tts.respond("하나.", .failure(APIError.server(503)))
        await settleTasks()
        XCTAssertEqual(results, [nil])
        ask("둘.")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나.", "둘."], "503 뒤에도 다음 문장은 서버에 묻는다")
        tts.respond("둘.")
        await settleTasks()
        XCTAssertEqual(results, [nil, FakeTTS.audio("둘.")])
    }

    func testUnavailableStopsAskingForTheRestOfTheSession() async {
        ask("하나.")
        speech.prefetch("둘.")
        await settleTasks()
        tts.respond("하나.", .failure(APIError.server(501)))
        await settleTasks()
        XCTAssertEqual(results, [nil])
        XCTAssertTrue(speech.isStopped)
        XCTAssertEqual(tts.cancelled, ["둘."], "미리 받던 것도 버린다")
        ask("둘.")
        speech.prefetch("셋.")
        XCTAssertEqual(results, [nil, nil], "바로 기본 음성")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나.", "둘."], "더 묻지 않는다")

        speech.reset()
        ask("넷.")
        await settleTasks()
        XCTAssertEqual(tts.requested.last, "넷.", "새 세션은 다시 묻는다")
    }

    func testPrefetchKeepsExactlyOneNextSentence() async {
        ask("하나.")
        speech.prefetch("둘.")
        speech.prefetch("둘.")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나.", "둘."], "같은 문장은 한 번")
        speech.prefetch("셋.")
        await settleTasks()
        XCTAssertEqual(tts.cancelled, ["둘."], "미리 받기는 하나만: 앞의 것은 버린다")
        XCTAssertEqual(tts.pendingTexts, ["하나.", "셋."])

        tts.respond("셋.")
        tts.respond("하나.")
        await settleTasks()
        ask("셋.")
        XCTAssertEqual(results, [FakeTTS.audio("하나."), FakeTTS.audio("셋.")], "미리 받은 소리는 바로 쓴다")
        XCTAssertEqual(tts.requested, ["하나.", "둘.", "셋."], "다시 요청하지 않는다")
    }

    func testDeadlineCountsTimeThePrefetchWasAlreadyInFlight() async {
        speech.prefetch("둘.")
        await settleTasks()
        clock.advance(by: 1.5)
        ask("둘.")
        clock.advance(by: 0.4)
        XCTAssertTrue(results.isEmpty)
        clock.advance(by: 0.1)
        XCTAssertEqual(results, [nil], "미리 받기를 시작한 때부터 2초")
    }

    func testPrefetchAlreadyPastTheDeadlineFallsBackRightAway() async {
        speech.prefetch("둘.")
        await settleTasks()
        clock.advance(by: 2.5)   // 걸린 공급자: 앞 문장을 읽는 내내 답이 없었다
        ask("둘.")
        XCTAssertEqual(results, [nil], "말없이 2초를 더 기다리지 않는다")
        await settleTasks()
        XCTAssertEqual(tts.cancelled, ["둘."])
    }

    func testOldPluginWithoutTTSStopsAskingLikeUnavailable() async {
        ask("하나.")
        await settleTasks()
        tts.respond("하나.", .failure(APIError.notFound))
        await settleTasks()
        XCTAssertTrue(speech.isStopped, "옛 플러그인(404)은 501처럼")
        ask("둘.")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나."])
    }

    func testPrefetchedFailureFallsBackWithoutWaiting() async {
        speech.prefetch("둘.")
        await settleTasks()
        tts.respond("둘.", .failure(APIError.unreachable))
        await settleTasks()
        ask("둘.")
        XCTAssertEqual(results, [nil])
    }

    func testCancelAllDropsWaitingAndPrefetchedAudio() async {
        ask("하나.")
        speech.prefetch("둘.")
        await settleTasks()
        speech.cancelAll()
        await settleTasks()
        XCTAssertEqual(Set(tts.cancelled), ["하나.", "둘."])
        clock.advance(by: 3)
        XCTAssertTrue(results.isEmpty, "버린 요청은 알리지 않는다")
        ask("둘.")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나.", "둘.", "둘."], "미리 받은 소리도 버렸다")
    }

    // MARK: 소리 내어 읽기

    private func makeReader() -> (ServerSpeechSynthesizer, FakePlayer, DeviceSynth) {
        let player = FakePlayer()
        let device = DeviceSynth()
        let synth = ServerSpeechSynthesizer(fallback: device, player: player, clock: clock, fetch: tts.fetch)
        return (synth, player, device)
    }

    func testReadAloudPlaysServerAudioSentenceBySentence() async {
        let (synth, player, device) = makeReader()
        var ranges: [NSRange] = []
        var finished = 0
        let text = "첫 문장이에요. 둘째 문장이에요."
        synth.speak(text, language: "ko-KR", rate: SpeechReader.utteranceRate(factor: 1.25),
                    onRange: { ranges.append($0) }, onFinish: { finished += 1 })
        await settleTasks()
        XCTAssertEqual(tts.requested, ["첫 문장이에요.", "둘째 문장이에요."], "다음 문장 하나를 미리 받는다")
        tts.respond("첫 문장이에요.")
        await settleTasks()
        XCTAssertEqual(player.playedTexts, ["첫 문장이에요."])
        XCTAssertEqual(player.played.first?.rate ?? 0, 1.25, accuracy: 0.001, "읽기 속도 배율을 따른다")
        tts.respond("둘째 문장이에요.")
        await settleTasks()
        player.finishPlaying()
        XCTAssertEqual(player.playedTexts, ["첫 문장이에요.", "둘째 문장이에요."])
        player.finishPlaying()
        XCTAssertEqual(finished, 1)
        XCTAssertTrue(device.spoken.isEmpty)
        XCTAssertEqual(ranges.map { (text as NSString).substring(with: $0) }, ["첫 문장이에요.", "둘째 문장이에요."])
    }

    func testReadAloudFallsBackPerSentence() async {
        let (synth, player, device) = makeReader()
        var ranges: [NSRange] = []
        var finished = 0
        let rate = SpeechReader.utteranceRate(factor: 1.0)
        synth.speak("하나. 둘. 셋.", language: "ko-KR", rate: rate, onRange: { ranges.append($0) }, onFinish: { finished += 1 })
        await settleTasks()
        tts.respond("하나.")
        await settleTasks()
        tts.respond("둘.", .failure(APIError.server(502)))
        await settleTasks()
        player.finishPlaying()
        XCTAssertEqual(device.spoken.map(\.text), ["둘."], "실패한 문장만 아이폰 음성")
        XCTAssertEqual(device.spoken.first?.language, "ko-KR")
        XCTAssertEqual(device.spoken.first?.rate, rate)
        device.onRange?(NSRange(location: 0, length: 1))
        XCTAssertEqual(ranges.last, NSRange(location: 4, length: 1), "아이폰 음성의 범위는 글 전체 기준으로")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["하나.", "둘.", "셋."])
        device.finish()
        tts.respond("셋.")
        await settleTasks()
        XCTAssertEqual(player.playedTexts, ["하나.", "셋."], "다음 문장은 다시 서버 소리")
        player.finishPlaying()
        XCTAssertEqual(finished, 1)
    }

    func testReadAloudFallsBackWhenAudioIsLateOrUnplayable() async {
        let (synth, player, device) = makeReader()
        synth.speak("하나. 둘.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: {})
        await settleTasks()
        clock.advance(by: 2)
        XCTAssertEqual(device.spoken.map(\.text), ["하나."], "2초 안에 안 오면 아이폰 음성")
        tts.respond("둘.")
        await settleTasks()
        player.accepts = false
        device.finish()
        XCTAssertEqual(player.playedTexts, ["둘."])
        XCTAssertEqual(device.spoken.map(\.text), ["하나.", "둘."], "틀 수 없는 소리도 아이폰 음성")
    }

    func testReadAloudStopsAskingAfterUnavailable() async {
        let (synth, _, device) = makeReader()
        synth.speak("하나. 둘. 셋.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: {})
        await settleTasks()
        tts.respond("하나.", .failure(APIError.server(501)))
        await settleTasks()
        device.finish()
        device.finish()
        await settleTasks()
        XCTAssertEqual(device.spoken.map(\.text), ["하나.", "둘.", "셋."])
        XCTAssertEqual(tts.requested, ["하나.", "둘."], "501 뒤로는 묻지 않는다")

        synth.speak("넷.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: {})
        await settleTasks()
        XCTAssertEqual(tts.requested.last, "넷.", "새 읽기는 다시 묻는다")
    }

    func testReadAloudStopCancelsRequestsAndPlayback() async {
        let (synth, player, device) = makeReader()
        var finished = 0
        synth.speak("하나. 둘.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: { finished += 1 })
        await settleTasks()
        synth.stop()
        await settleTasks()
        XCTAssertEqual(Set(tts.cancelled), ["하나.", "둘."])
        XCTAssertGreaterThanOrEqual(player.stops, 1)
        XCTAssertGreaterThanOrEqual(device.stops, 1)
        clock.advance(by: 3)
        XCTAssertTrue(player.played.isEmpty)
        XCTAssertTrue(device.spoken.isEmpty)
        XCTAssertEqual(finished, 0)
    }

    func testReadAloudPauseWhileWaitingHoldsAudioUntilResume() async {
        let (synth, player, _) = makeReader()
        synth.speak("하나.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: {})
        await settleTasks()
        synth.pause()
        tts.respond("하나.")
        await settleTasks()
        XCTAssertTrue(player.played.isEmpty, "일시정지 중에는 틀지 않는다")
        synth.resume()
        XCTAssertEqual(player.playedTexts, ["하나."])
        synth.pause()
        XCTAssertTrue(player.paused)
    }

    func testReadAloudPauseWhileWaitingDoesNotStartDeviceVoice() async {
        let (synth, _, device) = makeReader()
        synth.speak("하나.", language: nil, rate: 0.5, onRange: { _ in }, onFinish: {})
        await settleTasks()
        synth.pause()
        clock.advance(by: 2)
        XCTAssertTrue(device.spoken.isEmpty, "일시정지 중에는 아이폰 음성도 시작하지 않는다")
        synth.resume()
        XCTAssertEqual(device.spoken.map(\.text), ["하나."])
        XCTAssertFalse(device.paused)
    }

    func testInterruptedServerSentenceEndsTheWholeRead() async {
        let (synth, player, _) = makeReader()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("하나. 둘. 셋.", id: "m1")
        await settleTasks()
        tts.respond("하나.")
        tts.respond("둘.")
        await settleTasks()
        let stops = player.stops
        player.interrupt()
        await settleTasks()
        XCTAssertEqual(reader.state, .idle, "전화·Siri·알람이 끊으면 읽기가 끝난다")
        XCTAssertEqual(player.playedTexts, ["하나."], "다음 문장으로 넘어가지 않는다")
        XCTAssertGreaterThan(player.stops, stops, "세션을 놓는다")
        clock.advance(by: 5)
        XCTAssertEqual(tts.requested, ["하나.", "둘."], "더 묻지 않는다")
    }

    func testInterruptedDeviceSentenceEndsTheWholeRead() async {
        let (synth, player, device) = makeReader()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("하나. 둘. 셋.", id: "m1")
        await settleTasks()
        tts.respond("하나.", .failure(APIError.server(502)))
        await settleTasks()
        XCTAssertEqual(device.spoken.map(\.text), ["하나."])
        let stops = player.stops
        device.interrupt()
        await settleTasks()
        XCTAssertEqual(reader.state, .idle, "시스템이 끊은 아이폰 음성 문장은 끝이 아니라 끊김")
        XCTAssertEqual(device.spoken.map(\.text), ["하나."])
        XCTAssertGreaterThan(player.stops, stops)
        XCTAssertEqual(Set(tts.cancelled), ["둘."], "미리 받던 것도 버린다")
        XCTAssertEqual(tts.requested, ["하나.", "둘."])
    }

    func testSpeechReaderReadsThroughServerPath() async {
        let (synth, player, _) = makeReader()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("**안녕**하세요.", id: "m1")
        await settleTasks()
        XCTAssertEqual(tts.requested, ["안녕하세요."], "읽는 글(마크다운 제거본)을 보낸다")
        tts.respond("안녕하세요.")
        await settleTasks()
        XCTAssertEqual(reader.state, .reading("m1"))
        player.finishPlaying()
        XCTAssertEqual(reader.state, .idle)
    }

    func testPlayerRateMapsUtteranceRate() {
        XCTAssertEqual(ServerSpeechSynthesizer.playerRate(forUtteranceRate: SpeechReader.utteranceRate(factor: 1.0)), 1.0, accuracy: 0.001)
        XCTAssertEqual(ServerSpeechSynthesizer.playerRate(forUtteranceRate: SpeechReader.utteranceRate(factor: 0.8)), 0.8, accuracy: 0.001)
        XCTAssertEqual(ServerSpeechSynthesizer.playerRate(forUtteranceRate: 0.0), 0.5, accuracy: 0.001)
    }

    // MARK: 설정 안내 줄

    func testReadVoiceLine() {
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(TTSInfo(provider: "edge", available: true)),
                       "읽기 음성: Hermes 설정(Edge) · 연결 안 되면 아이폰 음성")
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(TTSInfo(provider: "openai", available: true)),
                       "읽기 음성: Hermes 설정(OpenAI) · 연결 안 되면 아이폰 음성")
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(TTSInfo(provider: "edge", available: false)), "읽기 음성: 아이폰 음성")
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(TTSInfo(provider: nil, available: false)), "읽기 음성: 아이폰 음성")
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(nil), "읽기 음성: 아이폰 음성", "서버에 닿지 않음")
        XCTAssertEqual(VoiceCallSettingsView.checkingLine, "읽기 음성: 확인 중", "읽기 전에는 빈 줄 대신")
    }
}

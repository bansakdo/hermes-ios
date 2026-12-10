// 구현 목적: 음성 통화와 소리 내어 읽기가 Hermes 서버 음성(플러그인 `POST /tts`, Hermes TTS 설정)으로 문장을 읽게 한다.
//   서버 소리가 안 되면(실패·2초 안에 안 옴·바꿀 수 없음) 그 문장만 아이폰 음성(AVSpeechSynthesizer)으로 읽는다.
// 디자인 패턴: ServerSpeech는 문장 → 오디오 요청의 판단(마감·미리 받기 1개·501 멈춤·취소)만 맡는다. 네트워크(Fetch)와 시계는 주입해
//   가짜로 테스트한다. 재생은 쓰는 쪽이 한다: 통화는 같은 엔진의 플레이어 노드(에코 제거 유지, VoiceCallAudio),
//   소리 내어 읽기는 AVAudioPlayer(ServerSpeechSynthesizer → ServerAudioPlaying).
// 결정:
//   - 마감 2초: 요청을 시작한 때부터 잰다(미리 받기라면 앞 문장을 읽는 동안 흐른 시간도 친다). 읽을 차례에 이미 2초가 지났으면
//     바로, 아니면 남은 시간만 기다린 뒤 그 요청은 버리고 아이폰 음성으로 읽는다(걸린 공급자에서도 문장마다 말없이 2초를 기다리지 않게).
//   - 501(서버에 TTS 없음)·404(TTS가 없는 옛 플러그인)는 그 세션(통화 한 번·읽기 한 번) 동안 더 묻지 않는다.
//     503(서버가 바쁨)·502·연결 실패는 그 문장만.
//   - 미리 받기는 정확히 1개: 새 문장을 미리 받으면 앞의 미리 받기는 버린다.
//   - 서버는 1000자(유니코드 스칼라, 파이썬 len과 같음)를 넘는 글을 거절한다: 앱이 공백에서 더 쪼개 보낸다.
import AVFoundation
import Foundation

/// 서버가 준 문장 하나의 소리. 형식은 contentType이 알린다(Edge는 audio/mpeg). 요청의 format은 서버가 무시한다.
struct ServerAudio: Equatable, Sendable {
    let data: Data
    let contentType: String?
}

/// GET /tts/info: 지금 Hermes TTS 설정의 provider와 쓸 수 있는지. 설정을 못 읽으면 provider nil·available false.
/// engine·voice·voices는 앱 목소리 설정(옛 플러그인에는 없다 → nil).
struct TTSInfo: Decodable, Equatable, Sendable {
    var provider: String?
    var available: Bool
    var engine: String?
    var voice: String?
    var voices: [String]?
    /// OpenRouter 키가 있어 HeyGen을 쓸 수 있는지(옛 플러그인은 nil).
    var heygenAvailable: Bool?

    /// 실제로 읽는 엔진: HeyGen인데 키가 없으면 서버는 Hermes 설정으로 읽는다.
    var effectiveEngine: String? {
        engine == TTSSettings.Engine.heygen.rawValue && heygenAvailable == false ? TTSSettings.Engine.hermes.rawValue : engine
    }
}

/// GET·PUT /tts/settings: 앱 목소리. heygen(OpenRouter 무료 HeyGen) 또는 hermes(Hermes TTS 설정).
struct TTSSettings: Codable, Equatable, Sendable {
    enum Engine: String, Codable, Sendable {
        case hermes, heygen
    }
    var engine: Engine
    var voice: String
}

@MainActor
final class ServerSpeech {
    typealias Fetch = @Sendable (String) async throws -> ServerAudio

    /// 서버가 받는 글 길이(글자, 유니코드 스칼라).
    nonisolated static let maxCharacters = 1000
    /// 읽을 차례가 된 문장의 소리를 기다리는 시간(초). 넘으면 그 문장은 아이폰 음성. HeyGen은 한 문장에 2.3~2.5초가 걸려 더 길게.
    static let defaultDeadline: TimeInterval = 2
    static let heygenDeadline: TimeInterval = 4.5
    typealias EngineProbe = @Sendable () async -> String?

    static func deadline(forEngine engine: String?) -> TimeInterval {
        engine == TTSSettings.Engine.heygen.rawValue ? heygenDeadline : defaultDeadline
    }

    /// 이번 세션의 마감. reset()이 기본으로 돌리고, 엔진 확인(GET /tts/info)이 오면 엔진에 맞춘다(모르면 기본).
    private(set) var deadline: TimeInterval = ServerSpeech.defaultDeadline
    private let engineProbe: EngineProbe?
    /// 마지막으로 안 엔진(AppSettings): 확인이 오기 전의 첫 마감.
    private let lastEngine: (@Sendable () -> String?)?
    private var probeToken = 0

    private enum Outcome {
        case pending
        case ready(ServerAudio)
        case failed
    }

    private final class Request {
        let text: String
        var outcome: Outcome = .pending
        var task: Task<Void, Never>?
        var timer: VoiceCallTimer?
        var waiter: (@MainActor (ServerAudio?) -> Void)?
        var dropped = false
        let startedAt: TimeInterval
        init(_ text: String, startedAt: TimeInterval) {
            self.text = text
            self.startedAt = startedAt
        }
    }

    /// 501을 받아 이번 세션에는 더 묻지 않는다. reset()이 푼다.
    private(set) var isStopped = false

    private let fetch: Fetch
    private let clock: VoiceCallClock
    /// 지금 읽을 차례인 문장의 요청(소리를 기다리는 중일 때만).
    private var current: Request?
    /// 미리 받는 다음 문장(많아야 1개).
    private var next: Request?

    init(clock: VoiceCallClock, engine: EngineProbe? = nil, lastEngine: (@Sendable () -> String?)? = nil,
         fetch: @escaping Fetch) {
        self.clock = clock
        self.fetch = fetch
        engineProbe = engine
        self.lastEngine = lastEngine
        deadline = Self.deadline(forEngine: lastEngine?())
    }

    /// 새 세션(통화 한 번·읽기 한 번): 남은 요청을 버리고 501 멈춤을 푼다.
    func reset() {
        cancelAll()
        isStopped = false
        deadline = Self.deadline(forEngine: lastEngine?())
        probeToken += 1
        guard let engineProbe else { return }
        let mine = probeToken
        Task { [weak self] in   // 세션마다 한 번: 읽는 도중 설정이 바뀌어도 이 세션은 그대로
            let engine = await engineProbe()
            guard let self, self.probeToken == mine else { return }
            let landed = Self.deadline(forEngine: engine)
            guard landed != self.deadline else { return }
            self.deadline = landed
            self.rearmCurrent()   // 이미 기다리는 문장의 마감도 새 값으로
        }
    }

    /// 읽을 차례가 된 문장의 소리. 마감(요청 시작부터 2초) 안에 오면 소리, 실패·마감 초과·멈춤이면 nil(그 문장은 아이폰 음성).
    /// completion은 많아야 한 번, 메인에서 불린다. 이미 받은 소리·실패·멈춤이면 바로(이 호출 안에서) 불린다.
    /// cancelAll·reset·다음 audio(for:)가 오면 기다리던 completion은 불리지 않는다.
    func audio(for text: String, completion: @escaping @MainActor (ServerAudio?) -> Void) {
        drop(current)
        current = nil
        guard !isStopped else {
            completion(nil)
            return
        }
        let request: Request
        if let next, next.text == text {
            request = next
            self.next = nil
        } else {
            drop(next)
            next = nil
            request = start(text)
        }
        switch request.outcome {
        case .ready(let audio):
            completion(audio)
        case .failed:
            completion(nil)
        case .pending:
            let remaining = deadline - (clock.now - request.startedAt)
            guard remaining > 0 else {
                // 미리 받기가 앞 문장 내내 답이 없었다: 더 기다리지 않는다.
                drop(request)
                completion(nil)
                return
            }
            current = request
            request.waiter = completion
            arm(request, after: remaining)
        }
    }

    private func arm(_ request: Request, after remaining: TimeInterval) {
        request.timer?.cancel()
        request.timer = clock.schedule(after: remaining) { [weak self, weak request] in
            guard let self, let request else { return }
            self.expire(request)
        }
    }

    private func expire(_ request: Request) {
        guard request === current, let waiter = request.waiter else { return }
        current = nil
        drop(request)
        waiter(nil)
    }

    /// 마감이 바뀌었다: 소리를 기다리는 문장의 타이머를 새 마감으로 다시 건다(이미 넘었으면 바로 만료).
    private func rearmCurrent() {
        guard let request = current, request.waiter != nil, case .pending = request.outcome else { return }
        let remaining = deadline - (clock.now - request.startedAt)
        if remaining <= 0 { expire(request) } else { arm(request, after: remaining) }
    }

    /// 다음 문장 하나를 미리 받는다. 이미 받는 중인 다른 미리 받기는 버린다. nil이면 아무것도 하지 않는다.
    func prefetch(_ text: String?) {
        guard !isStopped, let text else { return }
        if next?.text == text || current?.text == text { return }
        drop(next)
        next = start(text)
    }

    /// 기다리는 요청·미리 받은 소리를 모두 버린다(끼어들기·멈춤·통화 끝). 기다리던 completion은 불리지 않는다.
    func cancelAll() {
        drop(current)
        drop(next)
        current = nil
        next = nil
    }

    private func start(_ text: String) -> Request {
        let request = Request(text, startedAt: clock.now)
        let fetch = fetch
        request.task = Task { [weak self, weak request] in
            let outcome: Outcome
            var unavailable = false
            do {
                outcome = .ready(try await fetch(text))
            } catch {
                outcome = .failed
                // 404: /tts가 없는 옛 플러그인(앱을 먼저 고친 경우). 501과 같이 이번 세션에는 더 묻지 않는다.
                unavailable = [APIError.server(501), .notFound].contains(error as? APIError)
            }
            guard let self, let request, !request.dropped else { return }
            self.finished(request, outcome, unavailable: unavailable)
        }
        return request
    }

    private func finished(_ request: Request, _ outcome: Outcome, unavailable: Bool) {
        request.outcome = outcome
        request.task = nil
        if unavailable {
            // 서버에 TTS가 없다: 이번 세션에는 더 묻지 않는다(미리 받던 것도 버린다).
            isStopped = true
            if next !== request {
                drop(next)
                next = nil
            }
        }
        guard request === current, let waiter = request.waiter else { return }
        request.timer?.cancel()
        request.timer = nil
        request.waiter = nil
        current = nil
        if case .ready(let audio) = outcome { waiter(audio) } else { waiter(nil) }
    }

    private func drop(_ request: Request?) {
        guard let request else { return }
        request.dropped = true
        request.waiter = nil
        request.timer?.cancel()
        request.timer = nil
        request.task?.cancel()
        request.task = nil
    }
}

// MARK: - 글 나누기

extension ServerSpeech {
    /// 서버 한도(1000자)를 넘는 글을 공백에서 쪼갠다. 공백이 없으면 한도에서 자른다. 앞뒤 공백은 걷고 빈 조각은 버린다.
    nonisolated static func pieces(_ text: String, limit: Int = maxCharacters) -> [String] {
        pieceRanges(in: text, text.startIndex..<text.endIndex, limit: limit).map { String(text[$0]) }
    }

    /// 소리 내어 읽기용 문장 범위(NSRange, 읽는 글 기준). 줄바꿈, 그리고 통화와 같은 끝 기호(`.?!。` 뒤 공백·글 끝)에서 나눈다.
    /// 통화의 SpeakableSentenceSplitter는 마크다운 정리까지 하며 위치를 남기지 않아, 끝 기호 정의만 같이 쓴다(위치는 이어 읽기에 쓴다).
    nonisolated static func sentenceRanges(in text: String, limit: Int = maxCharacters) -> [NSRange] {
        var result: [NSRange] = []
        func emit(_ range: Range<String.Index>) {
            for piece in pieceRanges(in: text, range, limit: limit) { result.append(NSRange(piece, in: text)) }
        }
        var start = text.startIndex
        var index = start
        while index < text.endIndex {
            let character = text[index]
            if character.isNewline {
                emit(start..<index)
                index = text.index(after: index)
                start = index
            } else if SpeakableSentenceSplitter.terminators.contains(character) {
                var end = text.index(after: index)
                while end < text.endIndex, SpeakableSentenceSplitter.closers.contains(text[end]) { end = text.index(after: end) }
                if end == text.endIndex || text[end].isWhitespace {
                    emit(start..<end)
                    start = end
                }
                index = end
            } else {
                index = text.index(after: index)
            }
        }
        emit(start..<text.endIndex)
        return result
    }

    /// range 안을 한도 이하 조각으로(문자 경계에서, 길이는 유니코드 스칼라로 잰다). 앞뒤 공백 없는 범위만 낸다.
    nonisolated private static func pieceRanges(in text: String, _ range: Range<String.Index>, limit: Int) -> [Range<String.Index>] {
        var pieces: [Range<String.Index>] = []
        var start = range.lowerBound
        while true {
            while start < range.upperBound, text[start].isWhitespace { start = text.index(after: start) }
            guard start < range.upperBound else { break }
            var end = start
            var count = 0
            var lastSpace: String.Index?
            while end < range.upperBound {
                let size = text[end].unicodeScalars.count
                if count + size > limit { break }
                count += size
                if text[end].isWhitespace { lastSpace = end }
                end = text.index(after: end)
            }
            if end == start { end = text.index(after: start) }   // 한 글자가 한도보다 긴 드문 경우
            var cut = end
            if end < range.upperBound, !text[end].isWhitespace, let lastSpace, lastSpace > start { cut = lastSpace }
            var trimmed = cut
            while trimmed > start, text[text.index(before: trimmed)].isWhitespace { trimmed = text.index(before: trimmed) }
            if trimmed > start { pieces.append(start..<trimmed) }
            start = cut
        }
        return pieces
    }
}

// MARK: - 소리 바꾸기

/// 서버 소리(mp3·wav·m4a 등) → 플레이어 형식(Float32) PCM 버퍼 하나. 통화 엔진의 플레이어 노드에 그대로 예약할 수 있다.
enum ServerSpeechDecoder {
    enum DecodeError: Error {
        case empty, unreadable, conversion
    }

    /// Content-Type → 임시 파일 확장자(AVAudioFile이 형식을 알아보게). 모르는 형식은 mp3(Edge 기본).
    static func fileExtension(for contentType: String?) -> String {
        let type = contentType?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() } ?? ""
        switch type {
        case "audio/wav", "audio/x-wav", "audio/wave": return "wav"
        case "audio/mp4", "audio/m4a", "audio/x-m4a": return "m4a"
        case "audio/aac": return "aac"
        case "audio/flac", "audio/x-flac": return "flac"
        case "audio/ogg", "audio/opus": return "ogg"
        case "audio/webm": return "webm"
        case "audio/x-caf": return "caf"
        default: return "mp3"
        }
    }

    /// 아무 스레드에서나 불러도 된다(메인이 아니게 부르는 것이 좋다). 바꿀 수 없으면 던진다(그 문장은 아이폰 음성).
    static func pcm(from audio: ServerAudio, format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard !audio.data.isEmpty else { throw DecodeError.empty }
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("hermes-tts-\(UUID().uuidString).\(fileExtension(for: audio.contentType))")
        try audio.data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let file: AVAudioFile
        do { file = try AVAudioFile(forReading: url) } catch { throw DecodeError.unreadable }
        let frames = AVAudioFrameCount(clamping: file.length)
        guard frames > 0, let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames) else {
            throw DecodeError.empty
        }
        do { try file.read(into: input) } catch { throw DecodeError.unreadable }
        guard input.frameLength > 0 else { throw DecodeError.empty }
        if input.format == format { return input }
        return try convert(input, to: format)
    }

    /// 표본 빈도·채널 수·표본 형식을 한 번에 바꾼다(채널이 많으면 섞어 내린다).
    static func convert(_ input: AVAudioPCMBuffer, to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let converter = AVAudioConverter(from: input.format, to: format) else { throw DecodeError.conversion }
        if input.format.channelCount > format.channelCount { converter.downmix = true }
        let ratio = format.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount((Double(input.frameLength) * ratio).rounded(.up)) + 4096
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { throw DecodeError.conversion }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .endOfStream
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0 else { throw DecodeError.conversion }
        return output
    }
}

// MARK: - 소리 내어 읽기

/// 서버 소리 한 문장의 재생 결과.
enum ServerPlayOutcome: Equatable, Sendable {
    /// 끝까지 들렸다.
    case finished
    /// 틀 수 없다(그 문장은 아이폰 음성).
    case unplayable
    /// 전화·Siri·알람 등 시스템이 오디오 세션을 끊었다(읽기 전체를 끝낸다).
    case interrupted
}

/// 소리 내어 읽기의 서버 소리 재생(실제는 AVAudioPlayer, SystemServerAudioPlayer). 통화 중에는 쓰지 않는다(통화는 엔진 플레이어 노드).
@MainActor
protocol ServerAudioPlaying: AnyObject {
    /// 틀기. 결과는 한 번 알린다(ServerPlayOutcome). stop()으로 끊긴 것은 알리지 않는다. rate는 배율(1.0 = 보통).
    func play(_ audio: ServerAudio, rate: Float, onFinish: @escaping @MainActor (ServerPlayOutcome) -> Void)
    func pause()
    func resume()
    /// 즉시 멈추고 이 재생이 잡은 오디오 세션을 놓는다.
    func stop()
}

/// 소리 내어 읽기: 글을 문장으로 나눠 서버 소리로 읽고, 안 되는 문장만 아이폰 음성(fallback)으로 읽는다.
/// SpeechReader가 보기에는 합성기 하나다: onRange는 문장이 시작할 때 그 문장 범위(아이폰 음성 문장은 단어 범위)를 알린다.
/// 시스템이 끊으면(전화·Siri·알람: 서버 소리의 .interrupted, 아이폰 음성의 onInterrupted) 다음 문장으로 넘어가지 않고 읽기 전체를 끝낸다
/// (onFinish → SpeechReader는 쉼, 세션은 놓는다). 예전 SystemSpeechSynthesizer 하나일 때 didCancel이 읽기를 끝내던 것과 같다.
@MainActor
final class ServerSpeechSynthesizer: SpeechSynthesizing {
    private enum Mode {
        case idle, waiting, server, device
    }

    private let fallback: SpeechSynthesizing
    private let player: ServerAudioPlaying
    private let server: ServerSpeech
    private var text: NSString = ""
    private var sentences: [NSRange] = []
    private var index = 0
    private var language: String?
    private var rate: Float = AVSpeechUtteranceDefaultSpeechRate
    private var onRange: ((NSRange) -> Void)?
    private var onFinish: (() -> Void)?
    private var mode: Mode = .idle
    private var paused = false
    /// 일시정지 중에 온 서버 소리: resume에 튼다.
    private var held: ServerAudio?
    /// 일시정지 중에 아이폰 음성으로 읽기로 정해진 문장: resume에 시작한다(시작 전 pauseSpeaking은 믿을 수 없다).
    private var devicePending = false
    private var token = 0

    init(fallback: SpeechSynthesizing, player: ServerAudioPlaying, clock: VoiceCallClock? = nil,
         engine: ServerSpeech.EngineProbe? = nil, lastEngine: (@Sendable () -> String?)? = nil,
         fetch: @escaping ServerSpeech.Fetch) {
        self.fallback = fallback
        self.player = player
        server = ServerSpeech(clock: clock ?? SystemVoiceCallClock(), engine: engine, lastEngine: lastEngine, fetch: fetch)
    }

    var voiceLanguages: [String] { fallback.voiceLanguages }

    func speak(_ text: String, language: String?, rate: Float,
               onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {
        halt()
        server.reset()   // 읽기 한 번이 한 세션: 앞 읽기의 501 멈춤은 풀린다
        self.text = text as NSString
        sentences = ServerSpeech.sentenceRanges(in: text)
        index = 0
        self.language = language
        self.rate = rate
        self.onRange = onRange
        self.onFinish = onFinish
        startSentence()
    }

    func pause() {
        guard !paused else { return }
        paused = true
        switch mode {
        case .server: player.pause()
        case .device: fallback.pause()
        case .idle, .waiting: break
        }
    }

    func resume() {
        guard paused else { return }
        paused = false
        switch mode {
        case .server: player.resume()
        case .device: fallback.resume()
        case .waiting:
            if let audio = held {
                held = nil
                playServer(audio, token: token)
            } else if devicePending {
                devicePending = false
                playDevice(token: token)
            }
        case .idle: break
        }
    }

    func stop() {
        halt()
        onRange = nil
        onFinish = nil
        player.stop()
        fallback.stop()
    }

    /// 서버 소리 배율: 합성기 속도(0.5 = 보통)를 AVAudioPlayer 배율(0.5~2.0)로.
    nonisolated static func playerRate(forUtteranceRate rate: Float) -> Float {
        min(max(rate / AVSpeechUtteranceDefaultSpeechRate, 0.5), 2.0)
    }

    private func halt() {
        token += 1
        server.cancelAll()
        mode = .idle
        paused = false
        held = nil
        devicePending = false
        sentences = []
        index = 0
    }

    private func startSentence() {
        guard index < sentences.count else {
            finishAll()
            return
        }
        let range = sentences[index]
        let sentence = text.substring(with: range)
        let mine = token
        let position = index
        mode = .waiting
        onRange?(range)
        server.audio(for: sentence) { [weak self] audio in
            guard let self, self.token == mine else { return }
            if let audio {
                self.playServer(audio, token: mine)
            } else {
                self.playDevice(token: mine)
            }
        }
        // 바로 끝난 문장(이미 받은 소리를 다 틀었음 등)이면 그 다음 문장이 미리 받기를 이미 했다.
        guard token == mine, index == position, index + 1 < sentences.count else { return }
        server.prefetch(text.substring(with: sentences[index + 1]))
    }

    private func playServer(_ audio: ServerAudio, token mine: Int) {
        guard !paused else {
            held = audio
            return
        }
        mode = .server
        player.play(audio, rate: Self.playerRate(forUtteranceRate: rate)) { [weak self] outcome in
            guard let self, self.token == mine else { return }
            switch outcome {
            case .finished: self.advance()
            case .unplayable: self.playDevice(token: mine)
            case .interrupted: self.finishAll()
            }
        }
    }

    private func playDevice(token mine: Int) {
        guard index < sentences.count else { return }
        guard !paused else {
            mode = .waiting
            devicePending = true
            return
        }
        let range = sentences[index]
        mode = .device
        fallback.speak(text.substring(with: range), language: language, rate: rate,
                       onRange: { [weak self] inner in
                           guard let self, self.token == mine else { return }
                           self.onRange?(NSRange(location: range.location + inner.location, length: inner.length))
                       },
                       onFinish: { [weak self] in
                           guard let self, self.token == mine else { return }
                           self.advance()
                       },
                       onInterrupted: { [weak self] in
                           guard let self, self.token == mine else { return }
                           self.finishAll()
                       })
    }

    private func advance() {
        index += 1
        startSentence()
    }

    private func finishAll() {
        halt()
        player.stop()   // 서버 소리가 잡은 세션을 놓는다(아이폰 음성 세션은 그쪽이 놓는다)
        let finish = onFinish
        onRange = nil
        onFinish = nil
        finish?()
    }
}

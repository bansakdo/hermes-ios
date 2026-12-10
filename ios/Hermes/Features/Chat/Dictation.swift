// 구현 목적: 한국어 받아쓰기. 마이크 소리를 SFSpeechRecognizer(ko-KR)로 글로 바꿔 transcript에 실시간으로 담는다.
// 디자인 패턴: 시작/정지 상태 기계(Dictation)와 시스템 음성 API(DictationBackend)를 나눠, 상태 기계는 가짜 백엔드로 테스트한다.
//   세션마다 generation 번호를 붙여, 이전 세션의 늦은 콜백이 새 녹음을 건드리지 못하게 한다.
//   인식 결과는 "지금 발화"만 담으므로(쉼 뒤엔 새 발화로 다시 시작), DictationTranscript가 끝난 발화를 쌓아 이어 붙인다.
import AVFoundation
import Observation
import os
import Speech

enum DictationError: Error {
    case permissionDenied
    case recognizerUnavailable
}

/// span: 결과 낱말들이 오디오에서 차지한 구간(초, 오디오 시작 기준). 인식기가 시각을 안 채우면 nil.
enum DictationEvent: Sendable, Equatable {
    /// 지금 발화의 중간 결과.
    case partial(String, span: ClosedRange<TimeInterval>? = nil)
    /// 쉼으로 지금 발화가 끝남. 다음 결과부터는 새 발화다.
    case utteranceEnded(String, span: ClosedRange<TimeInterval>? = nil)
    /// 인식 작업의 마지막 결과.
    case final(String, span: ClosedRange<TimeInterval>? = nil)
    case failed

    /// 인식 결과 하나를 이벤트로 바꾼다(실제 인식기 없이 테스트하려고 값만 받는다).
    /// endsUtterance: 결과에 speechRecognitionMetadata가 붙어 있음 — 발화 하나가 끝났다는 신호다.
    /// segments: (timestamp, duration) 목록.
    nonisolated static func recognized(text: String, isFinal: Bool, endsUtterance: Bool,
                                       segments: [(TimeInterval, TimeInterval)]) -> DictationEvent {
        var span: ClosedRange<TimeInterval>?
        if let first = segments.first, let last = segments.last {
            let start = first.0, end = last.0 + last.1
            if end > 0, end >= start { span = start...end }
        }
        if isFinal { return .final(text, span: span) }
        return endsUtterance ? .utteranceEnded(text, span: span) : .partial(text, span: span)
    }
}

/// 받아쓴 글 모으기. 인식기는 쉼 뒤 새 발화를 시작하면 앞 발화를 결과에서 빼고 새 발화만 보낸다(iOS 버전에 따라 다름).
/// 끝난 발화는 committed에 쌓고 지금 발화만 새 결과로 바꾼다. 방금 굳힌 발화를 다시 보낸 결과만 걸러 내고, 앞에 굳힌 글은 지우지 않는다.
struct DictationTranscript: Equatable {
    struct Piece: Equatable {
        var text: String
        var span: ClosedRange<TimeInterval>?
    }

    /// 새 발화로 볼 최소 쉼(초). 첫 낱말이 바뀌는 정도의 고쳐 쓰기는 이보다 짧다.
    static let pauseGap: TimeInterval = 0.5

    private(set) var committed: [Piece] = []
    private(set) var current: Piece?

    var text: String { Self.joinUtterances(committed.map(\.text) + [current?.text ?? ""]) }

    mutating func partial(_ text: String, span: ClosedRange<TimeInterval>? = nil) {
        receive(text, span: span)
    }

    /// 발화 끝(쉼) 또는 인식 작업의 마지막 결과: 받은 글을 끝난 발화로 굳힌다. 빈 결과면 지금 발화를 그대로 굳힌다.
    mutating func endUtterance(_ text: String, span: ClosedRange<TimeInterval>? = nil) {
        receive(text, span: span)
        if let current { committed.append(current) }
        current = nil
    }

    private mutating func receive(_ raw: String, span: ClosedRange<TimeInterval>?) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }   // 빈 결과는 정보가 없다: 보이는 글을 지우지 않는다
        let next = Piece(text: text, span: span)
        if let current {
            // 신호 없이 발화가 바뀐 경우(시각상 쉼 뒤의 새 말 등): 앞 발화를 굳힌다.
            if Self.startsNewUtterance(after: current, next: next) { committed.append(current) }
        } else if let last = committed.last {
            // 발화를 굳힌 직후: 방금 굳힌 발화를 다시 보낸 것만 걸러 낸다. 그보다 앞에 굳힌 글은 절대 건드리지 않는다.
            if Self.isResend(next, of: last) { return }
        }
        current = next
    }

    /// next가 방금 굳힌 발화(last)를 그대로 다시 보낸 것인가: 같은 글이고 시각이 겹치거나 모른다.
    /// 무시해도 잃는 말이 없다 — 새 발화가 같은 말로 시작했다면 다음 결과에서 길어지며 따로 붙는다.
    /// 늘어난 글("네" → "네 알겠어요")은 시각이 발화마다 0부터 시작하면 새 말과 구별되지 않으므로 덜어 내지 않는다(지우기보다 겹치기).
    private static func isResend(_ next: Piece, of last: Piece) -> Bool {
        !isLater(next, than: last) && squash(next.text) == squash(last.text)
    }

    /// next가 prev가 끝나고 쉼 뒤에 시작했는가(두 결과 모두 시각이 있을 때만 판단).
    private static func isLater(_ next: Piece, than prev: Piece) -> Bool {
        guard let a = prev.span, let b = next.span, a.upperBound > 0 else { return false }
        return b.lowerBound >= a.upperBound + pauseGap
    }

    /// 두 결과의 시각을 믿고 쓸 수 있는가: 둘 다 있고 시계가 뒤로 가지 않았다(발화마다 0부터 다시 세는 경우 제외).
    private static func hasUsableTiming(_ prev: Piece, _ next: Piece) -> Bool {
        guard let a = prev.span, let b = next.span, a.upperBound > 0 else { return false }
        return b.lowerBound >= a.lowerBound
    }

    private static func startsNewUtterance(after prev: Piece, next: Piece) -> Bool {
        // 시각이 있으면 시각만 믿는다: 겹치면 고쳐 쓰기다("이십오일에" → "25일에").
        if hasUsableTiming(prev, next) { return isLater(next, than: prev) }
        return looksLikeFreshStart(after: prev.text, next: next.text)
    }

    /// 시각이 없을 때만 쓰는 보수적인 글 비교: 고쳐 쓰기로 볼 여지가 있으면 새 발화로 보지 않는다.
    /// 새 발화의 첫 결과는 앞 발화보다 훨씬 짧고, 앞 글과 첫 글자·끝 글자가 다르며 숫자로 바뀐 것도 아니다.
    static func looksLikeFreshStart(after prevText: String, next nextText: String) -> Bool {
        let a = squash(prevText), b = squash(nextText)
        guard a.count >= 4, b.count * 2 <= a.count else { return false }      // 비슷한 길이 = 고쳐 쓰기
        guard a.first != b.first, a.last != b.last else { return false }      // 앞·뒤(조사·단위)를 지키면 고쳐 쓰기
        guard !a.contains(b) else { return false }                            // 앞 글 일부만 남은 것
        guard !b.contains(where: \.isNumber) else { return false }           // 말로 읽은 수를 숫자로 고친 것일 수 있다
        return true
    }

    /// 비교용: 글자와 숫자만 남긴다(띄어쓰기·문장부호 차이는 같은 글로 본다).
    private static func squash(_ s: String) -> String { s.filter { $0.isLetter || $0.isNumber } }

    static func joinUtterances(_ pieces: [String]) -> String {
        pieces.reduce("") { joinSpaced($0, $1.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    /// 두 글을 띄어 붙인다: 한 칸만, 앞이 공백·줄바꿈으로 끝나면 그대로, 문장부호 앞에는 띄우지 않는다.
    static func joinSpaced(_ a: String, _ b: String) -> String {
        guard let tail = a.last else { return b }
        guard let head = b.first else { return a }
        if tail.isWhitespace || head.isWhitespace || ".,!?;:…)]}%。，、！？".contains(head) { return a + b }
        return a + " " + b
    }
}

/// 시스템 음성 API 경계. 이벤트는 임의 스레드에서 불러도 된다.
@MainActor
protocol DictationBackend: AnyObject {
    func requestPermissions() async -> Bool
    /// 오디오 세션·엔진·인식 작업을 시작한다.
    func start(onEvent: @escaping @Sendable (DictationEvent) -> Void) throws
    /// 엔진 정지, 탭 제거, 입력 종료(endAudio), 오디오 세션 해제. 마지막 결과는 이후에도 올 수 있다.
    func stopAudio()
    /// 인식 작업을 취소하고 정리한다.
    func cancel()
}

@Observable @MainActor
final class Dictation {
    private(set) var isRecording = false
    private(set) var transcript = ""
    /// 녹음 도중 인식이 스스로 실패한 횟수. 뷰가 변화를 보고 알림을 띄운다(사용자 정지 뒤의 시간 초과는 세지 않는다).
    private(set) var failureCount = 0

    @ObservationIgnored private let backend: DictationBackend
    @ObservationIgnored private let finishTimeout: Duration
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var isStarting = false
    @ObservationIgnored private var cancelRequested = false
    @ObservationIgnored private var isFinishing = false
    @ObservationIgnored private var timeoutTask: Task<Void, Never>?
    @ObservationIgnored private var spoken = DictationTranscript()

    init(backend: DictationBackend? = nil, finishTimeout: Duration = .seconds(2)) {
        self.backend = backend ?? SystemSpeechBackend()
        self.finishTimeout = finishTimeout
    }

    /// 녹음 전에 적어 둔 글 뒤에 받아쓴 글을 이어 붙인다.
    static func merge(_ typed: String, _ spoken: String) -> String {
        DictationTranscript.joinSpaced(typed, spoken)
    }

    func start() async throws {
        guard !isRecording, !isStarting else { return }
        isStarting = true
        cancelRequested = false
        defer { isStarting = false }

        guard await backend.requestPermissions() else { throw DictationError.permissionDenied }
        // 권한 창이 떠 있는 동안 정지·화면 이탈이 있었으면 시작하지 않는다.
        guard !cancelRequested else { return }

        discardFinishingSession()
        generation += 1
        let session = generation
        spoken = DictationTranscript()
        transcript = ""
        // 이벤트는 받은 순서대로 메인 큐에 넣는다(DispatchQueue.main은 FIFO). 이벤트마다 Task를 만들면
        // 순서가 보장되지 않아, 발화 끝·중간 결과가 뒤바뀌면 모은 글이 겹치거나 빠질 수 있다.
        try backend.start { [weak self] event in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self?.handle(event, session: session) }
            }
        }
        isRecording = true
    }

    /// 사용자 정지: 입력만 끝내고 마지막 결과를 잠깐 기다린다.
    func stop() {
        if isStarting { cancelRequested = true; return }
        guard isRecording else { return }
        isRecording = false
        isFinishing = true
        backend.stopAudio()
        let session = generation
        timeoutTask = Task { [finishTimeout] in
            try? await Task.sleep(for: finishTimeout)
            guard !Task.isCancelled else { return }
            self.handle(.failed, session: session)
        }
    }

    /// 결과를 버리고 즉시 끝낸다(화면을 떠나거나 전송할 때).
    func cancel() {
        if isStarting { cancelRequested = true }
        generation += 1
        if isRecording { backend.stopAudio() }
        let hadSession = isRecording || isFinishing
        isRecording = false
        isFinishing = false
        timeoutTask?.cancel()
        timeoutTask = nil
        if hadSession { backend.cancel() }
    }

    private func handle(_ event: DictationEvent, session: Int) {
        guard session == generation else { return }
        switch event {
        case .partial(let text, let span):
            spoken.partial(text, span: span)
            transcript = spoken.text
        case .utteranceEnded(let text, let span):
            spoken.endUtterance(text, span: span)
            transcript = spoken.text
        case .final(let text, let span):
            spoken.endUtterance(text, span: span)
            transcript = spoken.text
            endSession()
        case .failed:
            if isRecording { failureCount += 1 }
            endSession()
        }
    }

    /// 인식이 스스로 끝났거나(최종 결과·오류·시간 초과) 마지막 결과를 받은 뒤의 정리.
    private func endSession() {
        guard isRecording || isFinishing else { return }
        if isRecording { backend.stopAudio() }
        isRecording = false
        isFinishing = false
        timeoutTask?.cancel()
        timeoutTask = nil
        backend.cancel()
    }

    private func discardFinishingSession() {
        guard isFinishing else { return }
        isFinishing = false
        timeoutTask?.cancel()
        timeoutTask = nil
        backend.cancel()
    }
}

@MainActor
final class SystemSpeechBackend: DictationBackend {
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ko-KR"))
    private let engine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    func requestPermissions() async -> Bool { await Self.requestSpeechAndMicPermissions() }

    /// 음성 인식 → 마이크 순으로 권한을 묻는다. 음성 통화(VoiceCallAudio)도 같은 순서를 쓴다.
    static func requestSpeechAndMicPermissions() async -> Bool {
        guard await requestSpeechAuthorization() == .authorized else { return false }
        return await AVAudioApplication.requestRecordPermission()
    }

    /// 받아쓰기 요청 설정(중간 결과, 가능하면 기기 안 인식). 음성 통화도 같은 설정으로 만든다.
    nonisolated static func makeRequest(for recognizer: SFSpeechRecognizer) -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        return request
    }

    func start(onEvent: @escaping @Sendable (DictationEvent) -> Void) throws {
        guard let recognizer, recognizer.isAvailable else { throw DictationError.recognizerUnavailable }

        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record, mode: .measurement, options: .duckOthers)
        try session.setActive(true, options: .notifyOthersOnDeactivation)

        let request = Self.makeRequest(for: recognizer)
        self.request = request

        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            self.request = nil
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            throw DictationError.recognizerUnavailable
        }
        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format,
                         block: Self.makeTap(for: request))
        engine.prepare()
        do {
            try engine.start()
        } catch {
            stopAudio()
            self.request = nil
            throw error
        }
        task = recognizer.recognitionTask(with: request, resultHandler: Self.makeResultHandler(onEvent))
    }

    func stopAudio() {
        if engine.isRunning { engine.stop() }
        engine.inputNode.removeTap(onBus: 0)
        request?.endAudio()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    func cancel() {
        task?.cancel()
        task = nil
        request = nil
    }

    // 아래 클로저들은 오디오/인식 스레드에서 불리므로 MainActor 격리 밖에서 만든다.
    private nonisolated static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { cont in
            SFSpeechRecognizer.requestAuthorization { cont.resume(returning: $0) }
        }
    }

    private nonisolated static func makeTap(for request: SFSpeechAudioBufferRecognitionRequest)
        -> @Sendable (AVAudioPCMBuffer, AVAudioTime) -> Void {
        { buffer, _ in request.append(buffer) }
    }

    /// 인식 결과 → DictationEvent. 음성 통화도 이 변환을 그대로 쓴다(발화 끝·최종·실패 판단을 한곳에 둔다).
    nonisolated static func makeResultHandler(_ onEvent: @escaping @Sendable (DictationEvent) -> Void)
        -> @Sendable (SFSpeechRecognitionResult?, Error?) -> Void {
        { result, error in
            if let result {
                // 결과는 지금 발화만 담는다. speechRecognitionMetadata가 붙은 결과를 발화 끝으로 본다(기기 로그로 확인할 가정).
                let best = result.bestTranscription
                #if DEBUG
                // 기기 로그로 가정 확인용(Release에선 빠진다): 쉼 신호(metadata)가 언제 붙는지, 시각이 오디오 기준인지.
                let seg = best.segments
                let start = seg.first?.timestamp ?? -1
                let end = seg.last.map { $0.timestamp + $0.duration } ?? -1
                dictationLog.debug("""
                    result final=\(result.isFinal) metadata=\(result.speechRecognitionMetadata != nil) \
                    chars=\(best.formattedString.count) segments=\(seg.count) span=\(start)...\(end)
                    """)
                #endif
                onEvent(DictationEvent.recognized(
                    text: best.formattedString, isFinal: result.isFinal,
                    endsUtterance: result.speechRecognitionMetadata != nil,
                    segments: best.segments.map { ($0.timestamp, $0.duration) }))
            }
            if error != nil, result?.isFinal != true { onEvent(.failed) }
        }
    }
}

#if DEBUG
private let dictationLog = Logger(subsystem: "com.bansakdo.hermes", category: "Dictation")
#endif

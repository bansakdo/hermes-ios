import XCTest
@testable import Hermes

@MainActor
private final class FakeBackend: DictationBackend {
    var permissionGranted = true
    var permissionGate: CheckedContinuation<Void, Never>?
    var holdPermission = false
    private(set) var startCount = 0
    private(set) var stopAudioCount = 0
    private(set) var cancelCount = 0
    private(set) var handlers: [@Sendable (DictationEvent) -> Void] = []

    func requestPermissions() async -> Bool {
        if holdPermission { await withCheckedContinuation { permissionGate = $0 } }
        return permissionGranted
    }
    func start(onEvent: @escaping @Sendable (DictationEvent) -> Void) throws {
        startCount += 1
        handlers.append(onEvent)
    }
    func stopAudio() { stopAudioCount += 1 }
    func cancel() { cancelCount += 1 }
    func releasePermission() { permissionGate?.resume(); permissionGate = nil }
}

@MainActor
final class DictationTests: XCTestCase {
    private func settle() async { for _ in 0..<5 { await Task.yield() } }

    func testStaleCallbackFromPreviousSessionDoesNotStopNewRecording() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        dictation.stop()
        try await dictation.start()
        XCTAssertTrue(dictation.isRecording)
        backend.handlers[0](.failed)
        backend.handlers[0](.partial("옛날"))
        await settle()
        XCTAssertTrue(dictation.isRecording)
        XCTAssertEqual(dictation.transcript, "")
    }

    func testFinalResultAfterAutoStopReachesTranscript() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        backend.handlers[0](.partial("안녕"))
        backend.handlers[0](.final("안녕하세요"))
        await settle()
        XCTAssertFalse(dictation.isRecording)
        XCTAssertEqual(dictation.transcript, "안녕하세요")
    }

    func testFailureWhileRecordingBumpsFailureCount() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        backend.handlers[0](.failed)
        await settle()
        XCTAssertEqual(dictation.failureCount, 1)
    }

    func testFinalAndUserStopDoNotCountAsFailure() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend, finishTimeout: .milliseconds(20))
        try await dictation.start()
        backend.handlers[0](.final("끝"))
        await settle()
        try await dictation.start()
        dictation.stop()
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(dictation.failureCount, 0)
    }

    func testErrorAfterPartialKeepsPartialAndEnds() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        backend.handlers[0](.partial("안녕"))
        backend.handlers[0](.failed)
        await settle()
        XCTAssertFalse(dictation.isRecording)
        XCTAssertEqual(dictation.transcript, "안녕")
    }

    func testUserStopWaitsForTrailingFinalBeforeCancelling() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        dictation.stop()
        XCTAssertEqual(backend.stopAudioCount, 1)
        XCTAssertEqual(backend.cancelCount, 0, "task must not be cancelled before the final result")
        backend.handlers[0](.final("마지막 말"))
        await settle()
        XCTAssertEqual(dictation.transcript, "마지막 말")
        XCTAssertEqual(backend.cancelCount, 1)
    }

    func testStopFallsBackToCancelAfterTimeout() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend, finishTimeout: .milliseconds(30))
        try await dictation.start()
        dictation.stop()
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(backend.cancelCount, 1)
    }

    func testReentrantStartProducesOneSession() async throws {
        let backend = FakeBackend()
        backend.holdPermission = true
        let dictation = Dictation(backend: backend)
        async let first: Void = dictation.start()
        await settle()
        try await dictation.start()   // second tap while the prompt is up: ignored
        backend.releasePermission()
        try await first
        XCTAssertEqual(backend.startCount, 1)
        XCTAssertTrue(dictation.isRecording)
    }

    func testStopDuringPermissionPreventsStart() async throws {
        let backend = FakeBackend()
        backend.holdPermission = true
        let dictation = Dictation(backend: backend)
        async let first: Void = dictation.start()
        await settle()
        dictation.stop()
        backend.releasePermission()
        try await first
        XCTAssertEqual(backend.startCount, 0)
        XCTAssertFalse(dictation.isRecording)
    }

    func testCancelDiscardsLateResults() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        dictation.cancel()
        backend.handlers[0](.final("늦게 온 글"))
        await settle()
        XCTAssertEqual(dictation.transcript, "")
        XCTAssertFalse(dictation.isRecording)
    }

    func testPermissionDeniedThrows() async {
        let backend = FakeBackend()
        backend.permissionGranted = false
        let dictation = Dictation(backend: backend)
        do { try await dictation.start(); XCTFail("expected throw") }
        catch { XCTAssertEqual(error as? DictationError, .permissionDenied) }
        XCTAssertEqual(backend.startCount, 0)
    }

    func testMergeAppendsToTypedText() {
        XCTAssertEqual(Dictation.merge("", "안녕"), "안녕")
        XCTAssertEqual(Dictation.merge("먼저", ""), "먼저")
        XCTAssertEqual(Dictation.merge("먼저", "안녕"), "먼저 안녕")
        XCTAssertEqual(Dictation.merge("먼저 ", "안녕"), "먼저 안녕")
        XCTAssertEqual(Dictation.merge("줄\n", "안녕"), "줄\n안녕")
    }

    // MARK: - 쉼을 넘어 받아쓴 글 모으기

    private func accumulate(_ events: [DictationEvent]) -> String {
        var t = DictationTranscript()
        for e in events {
            switch e {
            case .partial(let text, let span): t.partial(text, span: span)
            case .utteranceEnded(let text, let span), .final(let text, let span): t.endUtterance(text, span: span)
            case .failed: break
            }
        }
        return t.text
    }

    func testGrowingPartialsWithoutResetAreNotDuplicated() {
        XCTAssertEqual(accumulate([.partial("안녕"), .partial("안녕하세요"), .partial("안녕하세요 오늘"),
                                   .partial("안녕하세요 오늘 날씨")]), "안녕하세요 오늘 날씨")
    }

    func testResetAfterPauseKeepsEarlierUtterance() {
        // 쉼 신호(metadata) 뒤 인식기가 새 발화만 보낸다.
        XCTAssertEqual(accumulate([.partial("안녕"), .utteranceEnded("안녕하세요"), .partial("오늘"),
                                   .partial("오늘 날씨")]), "안녕하세요 오늘 날씨")
        // 신호 없이 바로 새 발화로 바뀐 경우(글이 첫 글자부터 다르고 짧아짐).
        XCTAssertEqual(accumulate([.partial("안녕하세요"), .partial("오늘")]), "안녕하세요 오늘")
    }

    func testResetDetectedFromTimestampsWithoutMetadata() {
        XCTAssertEqual(accumulate([.partial("네", span: 0.2...0.5), .partial("네", span: 2.0...2.3)]), "네 네")
        XCTAssertEqual(accumulate([.partial("안녕하세요", span: 0.2...1.0),
                                   .partial("안녕하세요 반가워요", span: 3.0...4.0)]),
                       "안녕하세요 안녕하세요 반가워요", "timeline says the repeat is new speech")
    }

    func testRevisionOfFirstWordIsNotTreatedAsReset() {
        XCTAssertEqual(accumulate([.partial("한 시"), .partial("1시")]), "1시")
        XCTAssertEqual(accumulate([.partial("음 안녕하세요"), .partial("안녕하세요")]), "안녕하세요")
        XCTAssertEqual(accumulate([.partial("음", span: 0.2...0.5), .partial("안녕", span: 0.6...1.0)]), "안녕")
    }

    func testResendAfterUtteranceEndIsIgnored() {
        // 쉼 신호 뒤 인식기가 방금 끝난 발화를 그대로 다시 보내도 겹치지 않는다.
        XCTAssertEqual(accumulate([.utteranceEnded("안녕하세요", span: 0.2...1.0), .partial("안녕하세요", span: 0.2...1.0),
                                   .partial("오늘", span: 2.0...2.4)]), "안녕하세요 오늘")
    }

    func testWithoutTimingNeverDropsEarlierWords() {
        // 시각이 없으면 다시 보낸 것인지 새 말인지 모른다: 지우기보다 남긴다.
        XCTAssertEqual(accumulate([.utteranceEnded("하나"), .partial("하나 둘")]), "하나 하나 둘")
        XCTAssertEqual(accumulate([.utteranceEnded("하나"), .utteranceEnded("둘"), .partial("하나 둘 셋")]),
                       "하나 둘 하나 둘 셋", "earlier committed pieces are never wiped")
        // 같은 지점에서 시작해 늘어난 글도 새 말일 수 있다(시각이 발화마다 0부터): 덜어 내지 않는다.
        XCTAssertEqual(accumulate([.utteranceEnded("안녕하세요", span: 0.2...1.0),
                                   .partial("안녕하세요 오늘", span: 0.2...1.6)]), "안녕하세요 안녕하세요 오늘")
    }

    func testNewUtteranceStartingWithSameWordKeepsBoth() {
        XCTAssertEqual(accumulate([.utteranceEnded("네"), .partial("네"), .partial("네 알겠어요")]), "네 네 알겠어요")
        XCTAssertEqual(accumulate([.utteranceEnded("네"), .partial("네 알겠어요")]), "네 네 알겠어요")
        // 시각이 발화마다 0부터 다시 세어도 마찬가지.
        XCTAssertEqual(accumulate([.utteranceEnded("네", span: 0.1...0.4), .partial("네", span: 0.1...0.4),
                                   .partial("네 알겠어요", span: 0.1...1.2)]), "네 네 알겠어요")
    }

    func testRepeatedWordsAcrossUtterances() {
        XCTAssertEqual(accumulate([.utteranceEnded("좋아요"), .utteranceEnded("좋아요 정말")]), "좋아요 좋아요 정말")
        XCTAssertEqual(accumulate([.utteranceEnded("좋아요", span: 0.2...0.8), .partial("좋아요", span: 2.0...2.6),
                                   .utteranceEnded("좋아요", span: 2.0...2.6)]), "좋아요 좋아요")
    }

    func testResentFinalIsNotDuplicated() {
        XCTAssertEqual(accumulate([.utteranceEnded("하나"), .partial("둘"), .utteranceEnded("둘"), .final("둘")]),
                       "하나 둘")
        XCTAssertEqual(accumulate([.utteranceEnded("오늘 날씨", span: 0.2...1.0), .final("오늘 날씨", span: 0.2...1.0)]),
                       "오늘 날씨")
        XCTAssertEqual(accumulate([.utteranceEnded("오늘 날씨"), .final("오늘, 날씨")]), "오늘 날씨",
                       "punctuation-only difference is the same text")
    }

    func testKoreanNumberRevisionsAreNotResets() {
        // 시각 없이: 말로 읽은 수를 숫자로 고치는 고쳐 쓰기.
        XCTAssertEqual(accumulate([.partial("이십오일에"), .partial("25일에")]), "25일에")
        XCTAssertEqual(accumulate([.partial("삼월 이십오일"), .partial("3월 25일")]), "3월 25일")
        XCTAssertEqual(accumulate([.partial("일이삼사"), .partial("1234")]), "1234")
        XCTAssertEqual(accumulate([.partial("이천이십오년에"), .partial("2025년에")]), "2025년에")
        XCTAssertEqual(accumulate([.partial("오늘은 날씨가"), .partial("오늘 날씨가")]), "오늘 날씨가")
        // 시각이 겹치면 글이 어떻게 바뀌어도 고쳐 쓰기다.
        XCTAssertEqual(accumulate([.partial("이십오일에", span: 0.3...1.2), .partial("25일에", span: 0.3...1.1)]),
                       "25일에")
        XCTAssertEqual(accumulate([.partial("안녕하세요", span: 0.2...1.0), .partial("오늘", span: 0.4...0.8)]),
                       "오늘", "usable timing overrides the text heuristic")
    }

    func testFreshStartHeuristicIsConservative() {
        XCTAssertTrue(DictationTranscript.looksLikeFreshStart(after: "안녕하세요", next: "오늘"))
        XCTAssertFalse(DictationTranscript.looksLikeFreshStart(after: "이십오일에", next: "25일에"))
        XCTAssertFalse(DictationTranscript.looksLikeFreshStart(after: "안녕하세요", next: "3시에"), "digits may be a revision")
        XCTAssertFalse(DictationTranscript.looksLikeFreshStart(after: "안녕하세요", next: "오늘 날씨"), "similar length")
        XCTAssertFalse(DictationTranscript.looksLikeFreshStart(after: "한 시", next: "새"), "too short to judge")
    }

    func testFinalMidSessionThenNewPartialsAppend() {
        XCTAssertEqual(accumulate([.partial("안녕"), .final("안녕하세요"), .partial("오늘")]), "안녕하세요 오늘")
    }

    func testRepeatedIdenticalResultsDoNotDuplicate() {
        XCTAssertEqual(accumulate([.partial("안녕하세요"), .partial("안녕하세요"), .utteranceEnded("안녕하세요"),
                                   .utteranceEnded("안녕하세요"), .final("안녕하세요")]), "안녕하세요")
    }

    func testEmptyResultsKeepVisibleText() {
        XCTAssertEqual(accumulate([.partial("안녕하세요"), .partial(""), .final("")]), "안녕하세요")
        XCTAssertEqual(accumulate([.utteranceEnded("안녕하세요"), .final("  ")]), "안녕하세요")
    }

    func testEnglishAndPunctuationSpacing() {
        XCTAssertEqual(accumulate([.utteranceEnded("Hello there "), .partial(" how are you"),
                                   .utteranceEnded("how are you"), .partial("?")]), "Hello there how are you?")
        XCTAssertEqual(DictationTranscript.joinSpaced("오늘", ", 내일"), "오늘, 내일")
        XCTAssertEqual(DictationTranscript.joinSpaced("오늘 ", "내일"), "오늘 내일")
    }

    func testRecognizedResultMapsToEvent() {
        XCTAssertEqual(DictationEvent.recognized(text: "안녕", isFinal: false, endsUtterance: false, segments: []),
                       .partial("안녕"))
        XCTAssertEqual(DictationEvent.recognized(text: "안녕", isFinal: false, endsUtterance: true,
                                                 segments: [(0.5, 0.3), (1.0, 0.5)]),
                       .utteranceEnded("안녕", span: 0.5...1.5))
        XCTAssertEqual(DictationEvent.recognized(text: "안녕", isFinal: true, endsUtterance: true,
                                                 segments: [(0, 0)]),
                       .final("안녕"), "zero timestamps mean no timing")
    }

    func testEngineAccumulatesAcrossPausesWithTypedPrefix() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        backend.handlers[0](.partial("안녕하세요"))
        backend.handlers[0](.utteranceEnded("안녕하세요"))
        backend.handlers[0](.partial("오늘"))
        await settle()
        XCTAssertTrue(dictation.isRecording, "a pause must not end the session")
        XCTAssertEqual(dictation.transcript, "안녕하세요 오늘")
        XCTAssertEqual(Dictation.merge("먼저 쓴 글", dictation.transcript), "먼저 쓴 글 안녕하세요 오늘")
        dictation.stop()
        backend.handlers[0](.final("오늘 날씨"))
        await settle()
        XCTAssertEqual(dictation.transcript, "안녕하세요 오늘 날씨")
        XCTAssertFalse(dictation.isRecording)
    }

    func testCancelDiscardsInFlightUtteranceAndNextStartIsFresh() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        backend.handlers[0](.utteranceEnded("안녕하세요"))
        backend.handlers[0](.partial("오늘"))
        await settle()
        dictation.cancel()
        backend.handlers[0](.partial("오늘 날씨"))
        backend.handlers[0](.final("오늘 날씨 좋네"))
        await settle()
        XCTAssertEqual(dictation.transcript, "안녕하세요 오늘")
        try await dictation.start()
        backend.handlers[1](.partial("새로"))
        await settle()
        XCTAssertEqual(dictation.transcript, "새로", "a new session must not carry earlier utterances")
    }

    func testEventsFromBackgroundThreadArriveInOrder() async throws {
        let backend = FakeBackend()
        let dictation = Dictation(backend: backend)
        try await dictation.start()
        let post = backend.handlers[0]
        // 인식 스레드처럼 메인 밖에서 연달아 보낸다: 발화 끝과 다음 중간 결과가 뒤바뀌면 글이 겹치거나 빠진다.
        DispatchQueue.global().sync {
            for i in 1...200 {
                post(.partial("말\(i)"))
                post(.utteranceEnded("말\(i) 끝"))
            }
            post(.partial("마지막"))
        }
        await settle()
        let expected = (1...200).map { "말\($0) 끝" }.joined(separator: " ") + " 마지막"
        XCTAssertEqual(dictation.transcript, expected)
        XCTAssertTrue(dictation.isRecording)
    }
}

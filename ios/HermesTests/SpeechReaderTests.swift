import XCTest
import AVFoundation
@testable import Hermes

@MainActor
private final class FakeSynth: SpeechSynthesizing {
    var voiceLanguages: [String] = ["en-US", "ko-KR"]
    var spoken: [(text: String, language: String?, rate: Float)] = []
    var stops = 0
    var paused = false
    var onRange: ((NSRange) -> Void)?
    var onFinish: (() -> Void)?

    func speak(_ text: String, language: String?, rate: Float,
               onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {
        spoken.append((text, language, rate))
        self.onRange = onRange
        self.onFinish = onFinish
    }
    func pause() { paused = true }
    func resume() { paused = false }
    func stop() { stops += 1 }
}

@MainActor
final class SpeechReaderTests: XCTestCase {
    func testReadStripsMarkdown() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("### 제목\n\n**굵게** 와 [링크](https://a.com)\n\n```swift\nlet a = 1\n```\n\n끝", id: "m1")
        XCTAssertEqual(synth.spoken.last?.text, "제목\n굵게 와 링크\n끝")
        XCTAssertEqual(reader.state, .reading("m1"))
    }

    func testCodeOnlyAnswerReadsNothing() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("```\nprint(1)\n```", id: "m1")
        XCTAssertTrue(synth.spoken.isEmpty)
        XCTAssertEqual(reader.state, .idle)
    }

    func testStartingNewReadingStopsPrevious() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("첫째", id: "a")
        let staleFinish = synth.onFinish
        reader.read("둘째", id: "b")
        XCTAssertEqual(synth.stops, 2)
        XCTAssertEqual(reader.state, .reading("b"))
        staleFinish?()
        XCTAssertEqual(reader.state, .reading("b"), "끊긴 읽기의 끝 알림은 무시한다")
        synth.onFinish?()
        XCTAssertEqual(reader.state, .idle)
    }

    func testRateCycles() {
        let reader = SpeechReader(synthesizer: FakeSynth())
        XCTAssertEqual(reader.rate, 1.0)
        var seen: [Double] = []
        for _ in 0..<4 { reader.cycleRate(); seen.append(reader.rate) }
        XCTAssertEqual(seen, [1.25, 1.5, 0.8, 1.0])
    }

    func testRateChangeResumesFromCurrentPosition() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("가나다라마바사", id: "a")
        synth.onRange?(NSRange(location: 3, length: 2))
        reader.cycleRate()
        XCTAssertEqual(synth.spoken.last?.text, "라마바사")
        XCTAssertEqual(reader.state, .reading("a"))
        XCTAssertEqual(synth.spoken.last?.rate, SpeechReader.utteranceRate(factor: 1.25))
    }

    func testStopResetsState() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("글", id: "a")
        reader.pause()
        XCTAssertEqual(reader.state, .paused("a"))
        XCTAssertTrue(synth.paused)
        reader.resume()
        XCTAssertEqual(reader.state, .reading("a"))
        reader.stop()
        XCTAssertEqual(reader.state, .idle)
        XCTAssertNil(reader.currentRange)
    }

    func testKoreanVoiceSelected() {
        XCTAssertEqual(SpeechReader.preferredLanguage(in: ["en-US", "ko-KR", "ja-JP"]), "ko-KR")
        XCTAssertNil(SpeechReader.preferredLanguage(in: ["en-US"]))
        let synth = FakeSynth()
        SpeechReader(synthesizer: synth).read("글", id: "a")
        XCTAssertEqual(synth.spoken.last?.language, "ko-KR")
    }

    func testRateMappingClamps() {
        XCTAssertEqual(SpeechReader.utteranceRate(factor: 1.0), 0.5, accuracy: 0.001)
        XCTAssertEqual(SpeechReader.utteranceRate(factor: 1.5), 0.75, accuracy: 0.001)
        XCTAssertEqual(SpeechReader.utteranceRate(factor: 100), 1.0, accuracy: 0.001)
    }

    func testSecondRateChangeDoesNotDoubleCountOffset() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("가나다라마바사아자", id: "a")
        synth.onRange?(NSRange(location: 2, length: 1))
        reader.cycleRate()
        XCTAssertEqual(synth.spoken.last?.text, "다라마바사아자")
        synth.onRange?(NSRange(location: 2, length: 1)) // 새 발화 기준 2 = 전체 4
        reader.cycleRate()
        XCTAssertEqual(synth.spoken.last?.text, "마바사아자")
        reader.cycleRate() // 범위 이벤트 없이 한 번 더: 위치 유지
        XCTAssertEqual(synth.spoken.last?.text, "마바사아자")
    }

    func testRateChangeWhilePausedStaysPausedUntilResume() {
        let synth = FakeSynth()
        let reader = SpeechReader(synthesizer: synth)
        reader.read("가나다라", id: "a")
        synth.onRange?(NSRange(location: 1, length: 1))
        reader.pause()
        let count = synth.spoken.count
        reader.cycleRate()
        XCTAssertEqual(reader.state, .paused("a"))
        XCTAssertEqual(synth.spoken.count, count)
        reader.resume()
        XCTAssertEqual(reader.state, .reading("a"))
        XCTAssertEqual(synth.spoken.last?.text, "나다라")
        XCTAssertEqual(synth.spoken.last?.rate, SpeechReader.utteranceRate(factor: 1.25))
    }

    func testDeferredAudioDeactivationOnlyWhenIdleAndStillOurs() {
        XCTAssertTrue(SystemSpeechSynthesizer.shouldDeactivate(pending: true, reading: false, speaking: false, category: .playback))
        XCTAssertFalse(SystemSpeechSynthesizer.shouldDeactivate(pending: false, reading: false, speaking: false, category: .playback))
        XCTAssertFalse(SystemSpeechSynthesizer.shouldDeactivate(pending: true, reading: true, speaking: false, category: .playback),
                       "새 읽기가 시작됐다")
        XCTAssertFalse(SystemSpeechSynthesizer.shouldDeactivate(pending: true, reading: false, speaking: true, category: .playback),
                       "아직 소리를 내는 중이면 busy")
        XCTAssertFalse(SystemSpeechSynthesizer.shouldDeactivate(pending: true, reading: false, speaking: false, category: .record),
                       "받아쓰기가 세션을 가져갔다")
    }
}

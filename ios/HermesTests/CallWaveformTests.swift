import XCTest
@testable import Hermes

final class CallWaveformTests: XCTestCase {
    func testSilenceGivesMinimumBars() {
        let heights = CallWaveform.heights(level: 0, time: 12.3, seed: 0)
        XCTAssertEqual(heights.count, 11)
        XCTAssertTrue(heights.allSatisfy { $0 == CallWaveform.minBar })
    }

    func testLoudBarsStayInsideTheirHalfAndCentreIsTallest() {
        for t in stride(from: 0.0, to: 3.0, by: 0.37) {
            let heights = CallWaveform.heights(level: 1, time: t, seed: 1)
            XCTAssertTrue(heights.allSatisfy { $0 >= CallWaveform.minBar && $0 <= CallWaveform.maxBar })
        }
        XCTAssertEqual(CallWaveform.envelope(5), 1)
        XCTAssertGreaterThan(CallWaveform.envelope(5), CallWaveform.envelope(0))
        XCTAssertEqual(CallWaveform.envelope(0), CallWaveform.envelope(10), "좌우 대칭 모양")
        XCTAssertTrue(CallWaveform.heights(level: .nan, time: 0, seed: 0).allSatisfy { $0 == CallWaveform.minBar })
        XCTAssertTrue(CallWaveform.heights(level: 4, time: 0, seed: 0).allSatisfy { $0 <= CallWaveform.maxBar })
    }

    func testLouderIsTaller() {
        let quiet = CallWaveform.heights(level: 0.2, time: 1, seed: 0)
        let loud = CallWaveform.heights(level: 0.8, time: 1, seed: 0)
        XCTAssertTrue(zip(quiet, loud).allSatisfy { $0 < $1 })
    }

    func testGeometryMatchesSpec() {
        XCTAssertEqual(CallWaveform.barCount, 11)
        XCTAssertEqual(CallWaveform.barWidth, 6)
        XCTAssertEqual(CallWaveform.barGap, 9)
    }

    func testSweepMovesLeftToRight() {
        let period = CallWaveform.sweepPeriod
        func brightest(at t: TimeInterval) -> Int {
            (0..<11).max { CallWaveform.sweepIntensity(bar: $0, time: t) < CallWaveform.sweepIntensity(bar: $1, time: t) }!
        }
        let early = brightest(at: period * 0.25)
        let late = brightest(at: period * 0.75)
        XCTAssertLessThan(early, late, "빛은 왼쪽에서 오른쪽으로")
        for k in 0..<11 {
            let v = CallWaveform.sweepIntensity(bar: k, time: period * 0.4)
            XCTAssertTrue((0...1).contains(v))
        }
    }

    func testReduceMotionStaticBarsFollowWhoIsTalking() {
        let raised = CallWaveform.staticBar, low = CallWaveform.minBar
        var (up, down) = CallWaveform.staticHeights(phase: .listening, micLevel: 0)
        XCTAssertEqual(up.first, low)
        XCTAssertEqual(down.first, raised)
        (up, down) = CallWaveform.staticHeights(phase: .speaking, micLevel: 0)
        XCTAssertEqual(up.first, raised)
        XCTAssertEqual(down.first, low)
        (up, down) = CallWaveform.staticHeights(phase: .speaking, micLevel: 0.5)
        XCTAssertEqual(down.first, raised, "동시에 말하면 위아래 모두")
        (up, down) = CallWaveform.staticHeights(phase: .thinking, micLevel: 0.5)
        XCTAssertEqual(up.first, low)
        XCTAssertEqual(down.first, low)
        XCTAssertTrue(CallWaveform.flatOpacity.allSatisfy { $0 < 1 }, "확인 중은 옅기로 구별한다")
    }
}

@MainActor
final class VoiceCallSettingsViewTests: XCTestCase {
    private func freshSettings() -> (AppSettings, UserDefaults, Keychain, String) {
        let suite = "hermes.tests.\(UUID().uuidString)"
        let keychain = Keychain(service: suite)
        let defaults = UserDefaults(suiteName: suite)!
        return (AppSettings(defaults: defaults, keychain: keychain), defaults, keychain, suite)
    }

    func testDelayIsClampedToTenthsAndPersisted() {
        let (settings, defaults, keychain, suite) = freshSettings()
        VoiceCallSettingsView.setDelay(0.5, on: settings)
        XCTAssertEqual(settings.voiceEndpointDelay, 0.8)
        VoiceCallSettingsView.setDelay(3.7, on: settings)
        XCTAssertEqual(settings.voiceEndpointDelay, 3.0)
        VoiceCallSettingsView.setDelay(1.26, on: settings)
        XCTAssertEqual(settings.voiceEndpointDelay, 1.3)
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).voiceEndpointDelay, 1.3, "다시 열어도 남는다")
        XCTAssertEqual(VoiceCallSettingsView.delayText(1.3), "1.3초")
        defaults.removePersistentDomain(forName: suite)
    }

    func testVoiceSelectionPersistsAndRowsShowIt() {
        let (settings, defaults, keychain, suite) = freshSettings()
        let voices = [
            SpeechVoiceOption(id: "v.std", name: "Minjun", language: "ko-KR", quality: .standard),
            SpeechVoiceOption(id: "v.prem", name: "Yuna", language: "ko-KR", quality: .premium),
            SpeechVoiceOption(id: "v.en", name: "Ava", language: "en-US", quality: .premium),
        ]
        var rows = VoiceCallSettingsView.voiceRows(installed: voices, selected: settings.voiceCallVoiceID)
        XCTAssertEqual(rows.map(\.title), ["기본", "Yuna", "Minjun"], "기본 + 한국어 목소리만, 품질 높은 순")
        XCTAssertEqual(rows.first?.selected, true)
        XCTAssertEqual(rows.first?.detail, "Yuna · 프리미엄", "기본이 고를 목소리")
        XCTAssertEqual(rows[1].detail, "프리미엄")
        XCTAssertNil(rows[2].detail)

        VoiceCallSettingsView.setVoice("v.std", on: settings)
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: keychain).voiceCallVoiceID, "v.std")
        rows = VoiceCallSettingsView.voiceRows(installed: voices, selected: settings.voiceCallVoiceID)
        XCTAssertEqual(rows.filter(\.selected).map(\.id), ["v.std"])

        // 고른 목소리가 지워졌으면 기본에 표시한다.
        rows = VoiceCallSettingsView.voiceRows(installed: voices.filter { $0.id != "v.std" }, selected: "v.std")
        XCTAssertEqual(rows.filter(\.selected).map(\.id), ["default"])

        VoiceCallSettingsView.setVoice(nil, on: settings)
        XCTAssertNil(AppSettings(defaults: defaults, keychain: keychain).voiceCallVoiceID)
        XCTAssertEqual(VoiceCallSettingsView.voiceNote,
                       "설정 › 손쉬운 사용 › 읽기 및 말하기 › 음성에서 고품질 한국어 음성을 받으면 더 자연스러움")
        defaults.removePersistentDomain(forName: suite)
    }
}

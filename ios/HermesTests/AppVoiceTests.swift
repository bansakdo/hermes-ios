import AVFoundation
import XCTest
@testable import Hermes

/// 앱 목소리(HeyGen/Hermes): 설정 JSON, 설정 화면의 선택 상태, 서버가 주는 44.1kHz 모노 WAV의 재생 경로.
final class AppVoiceTests: XCTestCase {
    // MARK: 설정 decode/encode

    func testInfoDecodesEngineVoiceAndVoices() throws {
        let json = #"{"provider":"edge","available":true,"engine":"heygen","voice":"nadine","voices":["nadine","bram"]}"#
        let info = try JSONDecoder().decode(TTSInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info, TTSInfo(provider: "edge", available: true, engine: "heygen", voice: "nadine", voices: ["nadine", "bram"]))
    }

    func testOldPluginInfoHasNoEngine() throws {
        let info = try JSONDecoder().decode(TTSInfo.self, from: Data(#"{"provider":"edge","available":true}"#.utf8))
        XCTAssertNil(info.engine)
        XCTAssertNil(info.voices)
    }

    func testSettingsRoundTrip() throws {
        let settings = try JSONDecoder().decode(TTSSettings.self, from: Data(#"{"engine":"hermes","voice":"bram"}"#.utf8))
        XCTAssertEqual(settings, TTSSettings(engine: .hermes, voice: "bram"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: String])
        XCTAssertEqual(object, ["engine": "hermes", "voice": "bram"])
        XCTAssertThrowsError(try JSONDecoder().decode(TTSSettings.self, from: Data(#"{"engine":"azure","voice":"x"}"#.utf8)))
    }

    // MARK: 선택 상태

    func testPickerState() {
        let heygen = TTSInfo(provider: "edge", available: true, engine: "heygen", voice: "nadine", voices: ["nadine", "bram"])
        let state = VoiceCallSettingsView.readVoicePicker(heygen)
        XCTAssertEqual(state?.engine, .heygen)
        XCTAssertEqual(state?.engineOptions.map(\.title), ["HeyGen (무료)", "Hermes 설정(Edge)"])
        XCTAssertEqual(state?.voices, ["nadine", "bram"])
        XCTAssertEqual(state?.voice, "nadine")
        XCTAssertEqual(state?.showsVoices, true)

        let hermes = TTSInfo(provider: "openai", available: true, engine: "hermes", voice: "nadine", voices: ["nadine"])
        let second = VoiceCallSettingsView.readVoicePicker(hermes)
        XCTAssertEqual(second?.engine, .hermes)
        XCTAssertEqual(second?.showsVoices, false, "Hermes 설정이면 목소리 선택 없음")
        XCTAssertEqual(second?.engineOptions.last?.title, "Hermes 설정(OpenAI)")
    }

    func testPickerFallsBackToOldLine() {
        XCTAssertNil(VoiceCallSettingsView.readVoicePicker(nil), "서버에 닿지 않음")
        XCTAssertNil(VoiceCallSettingsView.readVoicePicker(TTSInfo(provider: "edge", available: true)), "엔진을 모르는 옛 플러그인")
    }

    func testDefaultVoiceWhenMissingFromList() {
        let info = TTSInfo(provider: "edge", available: true, engine: "heygen", voice: nil, voices: ["bram", "nadine"])
        XCTAssertEqual(VoiceCallSettingsView.readVoicePicker(info)?.voice, "nadine", "기본 nadine")
        XCTAssertEqual(VoiceCallSettingsView.voiceTitle("nadine"), "Nadine")
    }

    func testUnavailableHermesKeepsOldLine() {
        let info = TTSInfo(provider: "edge", available: false, engine: "hermes", voice: "nadine", voices: ["nadine"])
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(info), "읽기 음성: 아이폰 음성")
        XCTAssertNotNil(VoiceCallSettingsView.readVoicePicker(info), "HeyGen으로 바꿀 수 있게 선택 행은 남는다")
    }

    func testHeygenLineNeedsNoCore() {
        let info = TTSInfo(provider: "edge", available: false, engine: "heygen", voice: "nadine", voices: ["nadine"])
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(info), "읽기 음성: HeyGen · 연결 안 되면 아이폰 음성")
    }

    // MARK: 키 없음·실제 엔진

    func testInfoDecodesHeygenAvailable() throws {
        let json = #"{"provider":"edge","available":true,"engine":"heygen","voice":"nadine","voices":["nadine"],"heygen_available":false}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let info = try decoder.decode(TTSInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.heygenAvailable, false)
        XCTAssertEqual(info.effectiveEngine, "hermes", "키가 없으면 서버는 Hermes 설정으로 읽는다")
        XCTAssertEqual(TTSInfo(provider: "edge", available: true, engine: "heygen", heygenAvailable: true).effectiveEngine, "heygen")
        XCTAssertEqual(TTSInfo(provider: "edge", available: true, engine: "heygen").effectiveEngine, "heygen", "옛 플러그인은 모름 = 있다고 본다")
    }

    func testMissingKeyNoteAndLine() {
        let noKey = TTSInfo(provider: "edge", available: true, engine: "heygen", voice: "nadine", voices: ["nadine"], heygenAvailable: false)
        XCTAssertEqual(VoiceCallSettingsView.readVoiceNote(noKey), "OpenRouter 키 없음")
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(noKey), "읽기 음성: Hermes 설정(Edge) · 연결 안 되면 아이폰 음성")
        let noKeyNoCore = TTSInfo(provider: "edge", available: false, engine: "heygen", heygenAvailable: false)
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(noKeyNoCore), "읽기 음성: 아이폰 음성")
        let works = TTSInfo(provider: "edge", available: false, engine: "heygen", voice: "nadine", voices: ["nadine"], heygenAvailable: true)
        XCTAssertNil(VoiceCallSettingsView.readVoiceNote(works))
        XCTAssertEqual(VoiceCallSettingsView.readVoiceLine(works), "읽기 음성: HeyGen · 연결 안 되면 아이폰 음성",
                       "Hermes TTS(available)가 없어도 HeyGen이 되면 `소리 없음`처럼 보이지 않는다")
        XCTAssertNil(VoiceCallSettingsView.readVoiceNote(TTSInfo(provider: "edge", available: true, engine: "hermes", heygenAvailable: false)))
    }

    func testFieldLevelRollback() {
        let start = TTSInfo(provider: "edge", available: true, engine: "heygen", voice: "nadine", voices: ["nadine", "bram"])
        var shown = VoiceCallSettingsView.applying(start, engine: .hermes)       // 첫 저장(엔진)
        shown = VoiceCallSettingsView.applying(shown, voice: "bram")             // 둘째 저장(목소리)
        shown = VoiceCallSettingsView.rollingBack(shown, engine: .some(start.engine))   // 첫 저장 실패
        XCTAssertEqual(shown.engine, "heygen")
        XCTAssertEqual(shown.voice, "bram", "다른 항목의 변경은 그대로")
    }

    // MARK: 서버 WAV (44.1kHz 모노 16비트)

    /// 플러그인 wrap_wav와 같은 44바이트 머리글.
    static func wav(seconds: Double, rate: Int = 44100) -> Data {
        let frames = Int(Double(rate) * seconds)
        var pcm = Data()
        for i in 0..<frames {
            var sample = Int16(8000 * sin(Double(i) * 2 * .pi * 440 / Double(rate))).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        func u32(_ v: Int) -> Data { var x = UInt32(v).littleEndian; return Data(bytes: &x, count: 4) }
        func u16(_ v: Int) -> Data { var x = UInt16(v).littleEndian; return Data(bytes: &x, count: 2) }
        var data = Data("RIFF".utf8) + u32(36 + pcm.count) + Data("WAVE".utf8) + Data("fmt ".utf8) + u32(16)
        data += u16(1) + u16(1) + u32(rate) + u32(rate * 2) + u16(2) + u16(16) + Data("data".utf8) + u32(pcm.count)
        return data + pcm
    }

    func testServerWAVDecodesIntoTheCallEnginePCM() throws {
        let format = try XCTUnwrap(AVAudioFormat(standardFormatWithSampleRate: 22050, channels: 1))
        let pcm = try ServerSpeechDecoder.pcm(from: ServerAudio(data: Self.wav(seconds: 0.5), contentType: "audio/wav"), format: format)
        XCTAssertEqual(pcm.format, format)
        XCTAssertEqual(Double(pcm.frameLength), 11025, accuracy: 200)
        let channel = try XCTUnwrap(pcm.floatChannelData?[0])
        let peak = (0..<Int(pcm.frameLength)).map { abs(channel[$0]) }.max() ?? 0
        XCTAssertGreaterThan(peak, 0.15, "소리가 남아 있다")
    }

    func testServerWAVPlaysInReadAloud() throws {
        let player = try AVAudioPlayer(data: Self.wav(seconds: 0.5), fileTypeHint: AVFileType.wav.rawValue)
        XCTAssertEqual(player.duration, 0.5, accuracy: 0.02)
        XCTAssertEqual(player.format.sampleRate, 44100)
        XCTAssertEqual(player.numberOfChannels, 1)
    }
}

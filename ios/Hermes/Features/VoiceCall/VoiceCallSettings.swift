// 구현 목적: 설정 › 음성 통화(D7). 말 끝 판단 시간(0.8~3.0초, 0.1초 단위)과 통화 목소리(설치된 ko-KR 목소리 + 기본)를 고른다.
// 설계: 값은 AppSettings(UserDefaults)에 바로 저장하고 다음 통화부터 쓴다. 고른 목소리가 지워졌으면 `기본`으로 보인다.
//       맨 위는 읽기 음성(server-tts): `읽기 음성` 선택 행(HeyGen 무료 / Hermes 설정)과, HeyGen이면 `목소리` 선택. 통화·소리 내어 읽기가
//       따르고, 서버가 안 되면 아래에서 고른 아이폰 음성이다. 서버가 엔진을 모르면(옛 플러그인·연결 안 됨) 예전 안내 줄만 보인다.
//       `들어 보기`는 소리 내어 읽기와 같은 경로(서버 → 안 되면 아이폰 음성)로 짧은 글을 읽는다. 통화 중에는 막는다(오디오 세션).
//       `생각 중 소리`(call-sync): 답을 기다리는 동안 통화에서 나는 작은 소리(후보 8개 + 끔, 기본 울림). 고르면 한 번 들려준다(통화 중 제외).
//       `통화 시작 소리`: 통화가 열려 듣기 시작할 때 한 번 나는 소리(후보 5개 + 끔, 기본 올라가는 두 음). 고르면 한 번 들려준다(통화 중 제외).
import AVFoundation
import SwiftUI

struct VoiceCallSettingsView: View {
    let api: HermesAPI
    @Environment(AppSettings.self) private var settings
    @Environment(SpeechReader.self) private var speech
    @Environment(VoiceCallController.self) private var calls
    @State private var voices: [SpeechVoiceOption] = []
    /// GET /tts/info 결과. nil = 아직 모름 또는 서버에 닿지 않음.
    @State private var ttsInfo: TTSInfo?
    @State private var ttsInfoLoaded = false
    @State private var saveFailed = false
    @State private var saveTask: Task<Void, Never>?
    @State private var soundPreview = SoundPreview()

    /// /tts/info를 읽는 동안(최대 3초).
    static let checkingLine = "읽기 음성: 확인 중"
    static let sampleText = "안녕하세요. Hermes 읽기 음성으로 답을 읽어 드려요."
    static let sampleID = "voiceCall.sample"

    static let voiceNote = "설정 › 손쉬운 사용 › 읽기 및 말하기 › 음성에서 고품질 한국어 음성을 받으면 더 자연스러움"

    var body: some View {
        Form {
            Section {
                if ttsInfoLoaded, let picker = Self.readVoicePicker(ttsInfo) {
                    Picker("읽기 음성", selection: Binding(get: { picker.engine }, set: { save(engine: $0) })) {
                        ForEach(picker.engineOptions, id: \.engine) { Text($0.title).tag($0.engine) }
                    }
                    .pickerStyle(.menu)
                    .foregroundStyle(Theme.strong)
                    .accessibilityIdentifier("voiceCall.engine")
                    if picker.showsVoices {
                        Picker("목소리", selection: Binding(get: { picker.voice }, set: { save(voice: $0) })) {
                            ForEach(picker.voices, id: \.self) { Text(Self.voiceTitle($0)).tag($0) }
                        }
                        .pickerStyle(.menu)
                        .foregroundStyle(Theme.strong)
                        .accessibilityIdentifier("voiceCall.heygenVoice")
                    }
                    if saveFailed {
                        Text("저장 실패").font(.footnote).foregroundStyle(Theme.warn)
                            .accessibilityIdentifier("voiceCall.saveFailed")
                    } else if let note = Self.readVoiceNote(ttsInfo) {
                        Text(note).font(.footnote).foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("voiceCall.readVoiceNote")
                    }
                    if !saveFailed, ttsInfo?.effectiveEngine == TTSSettings.Engine.hermes.rawValue, ttsInfo?.available == false {
                        Text(Self.readVoiceLine(ttsInfo)).font(.footnote).foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("voiceCall.readVoice")
                    }
                } else {
                    Text(ttsInfoLoaded ? Self.readVoiceLine(ttsInfo) : Self.checkingLine)
                        .foregroundStyle(Theme.strong)
                        .accessibilityIdentifier("voiceCall.readVoice")
                }
                Button("들어 보기") { speech.read(Self.sampleText, id: Self.sampleID) }
                    .foregroundStyle(calls.locksAudioFeatures ? Theme.muted : Theme.accent)
                    .disabled(calls.locksAudioFeatures)
                    .accessibilityHint(calls.locksAudioFeatures ? VoiceCallController.audioLockedHint : "")
                    .accessibilityIdentifier("voiceCall.sample")
            }
            .listRowBackground(Theme.surface)

            Section {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("말 끝 판단 시간").foregroundStyle(Theme.strong)
                        Spacer()
                        Text(Self.delayText(settings.voiceEndpointDelay))
                            .monospacedDigit()
                            .foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("voiceCall.delayValue")
                    }
                    Slider(value: Binding(get: { settings.voiceEndpointDelay },
                                          set: { Self.setDelay($0, on: settings) }),
                           in: AppSettings.voiceEndpointDelayRange, step: 0.1)
                        .tint(Theme.accent)
                        .accessibilityLabel("말 끝 판단 시간")
                        .accessibilityValue(Self.delayText(settings.voiceEndpointDelay))
                        .accessibilityIdentifier("voiceCall.delay")
                }
                .padding(.vertical, 4)
                Picker("생각 중 소리", selection: Binding(get: { ThinkingCue.storedValue(settings.thinkingCue) },
                                                       set: { pickCue($0) })) {
                    ForEach(Self.cueOptions, id: \.value) { Text($0.title).tag($0.value) }
                }
                .pickerStyle(.menu)
                .foregroundStyle(Theme.strong)
                .accessibilityIdentifier("voiceCall.thinkingCue")
                Picker("통화 시작 소리", selection: Binding(get: { CallStartSound.storedValue(settings.callStartSound) },
                                                        set: { pickStartSound($0) })) {
                    ForEach(Self.startSoundOptions, id: \.value) { Text($0.title).tag($0.value) }
                }
                .pickerStyle(.menu)
                .foregroundStyle(Theme.strong)
                .accessibilityIdentifier("voiceCall.startSound")
            }
            .listRowBackground(Theme.surface)

            Section {
                ForEach(Self.voiceRows(installed: voices, selected: settings.voiceCallVoiceID)) { row in
                    Button { Self.setVoice(row.voiceID, on: settings) } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.title).foregroundStyle(Theme.strong)
                                if let detail = row.detail {
                                    Text(detail).font(.footnote).foregroundStyle(Theme.muted)
                                }
                            }
                            Spacer()
                            if row.selected {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(Theme.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(row.selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("voiceCall.voice.\(row.id)")
                }
            } header: {
                Text("목소리")
            } footer: {
                Text(Self.voiceNote)
            }
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("음성 통화")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { voices = SpeechReader.installedKoreanVoices() }
        .onDisappear { soundPreview.stop() }
        .task {
            ttsInfo = try? await api.ttsInfo()
            ttsInfoLoaded = true
        }
    }

    /// 생각 중 소리를 저장하고, 통화 중이 아니면 한 번 들려준다(통화 중에는 오디오 세션을 건드리지 않는다).
    private func pickCue(_ value: String) {
        let cue = ThinkingCue.stored(value)
        Self.setThinkingCue(cue, on: settings)
        preview(cue?.url())
    }

    private func pickStartSound(_ value: String) {
        let sound = CallStartSound.stored(value)
        Self.setStartSound(sound, on: settings)
        preview(sound?.url())
    }

    private func preview(_ url: URL?) {
        guard !calls.locksAudioFeatures else { return }
        speech.stop()   // `들어 보기`와 오디오 세션이 겹치지 않게
        soundPreview.play(url)
    }

    struct CueOption: Equatable {
        /// 저장 값(ThinkingCue.rawValue, 끔은 ThinkingCue.offValue).
        let value: String
        let title: String
    }

    /// 후보 8개 + `끔`.
    static let cueOptions: [CueOption] = ThinkingCue.allCases.map { CueOption(value: $0.rawValue, title: $0.title) }
        + [CueOption(value: ThinkingCue.offValue, title: "끔")]

    static func setThinkingCue(_ cue: ThinkingCue?, on settings: AppSettings) {
        settings.thinkingCue = cue
    }

    /// 후보 5개 + `끔`.
    static let startSoundOptions: [CueOption] = CallStartSound.allCases.map { CueOption(value: $0.rawValue, title: $0.title) }
        + [CueOption(value: ThinkingCue.offValue, title: "끔")]

    static func setStartSound(_ sound: CallStartSound?, on settings: AppSettings) {
        settings.callStartSound = sound
    }

    /// 고른 값을 서버에 저장하고 화면 값도 바로 바꾼다. 저장은 차례로(앞 저장이 끝나야 다음), 실패하면 그 항목만 되돌리고 `저장 실패`.
    private func save(engine: TTSSettings.Engine? = nil, voice: String? = nil) {
        guard let info = ttsInfo, let picker = Self.readVoicePicker(info) else { return }
        let next = TTSSettings(engine: engine ?? picker.engine, voice: voice ?? picker.voice)
        saveFailed = false
        ttsInfo = Self.applying(info, engine: engine, voice: voice)
        let previous = saveTask
        saveTask = Task {
            await previous?.value
            do { _ = try await api.setTTSSettings(next) } catch {
                if let current = ttsInfo {
                    ttsInfo = Self.rollingBack(current, engine: engine == nil ? nil : .some(info.engine),
                                               voice: voice == nil ? nil : .some(info.voice))
                }
                saveFailed = true
            }
        }
    }

    struct ReadVoicePicker: Equatable {
        struct EngineOption: Equatable {
            let engine: TTSSettings.Engine
            let title: String
        }
        let engine: TTSSettings.Engine
        let engineOptions: [EngineOption]
        let voices: [String]
        let voice: String
        var showsVoices: Bool { engine == .heygen && !voices.isEmpty }
    }

    static let defaultHeygenVoice = "nadine"

    /// 선택 행의 상태. 서버가 엔진을 모르면(연결 안 됨·옛 플러그인) nil → 예전 안내 줄.
    static func readVoicePicker(_ info: TTSInfo?) -> ReadVoicePicker? {
        guard let info, let raw = info.engine, let engine = TTSSettings.Engine(rawValue: raw) else { return nil }
        let voices = info.voices ?? []
        let voice = info.voice.flatMap { voices.contains($0) ? $0 : nil }
            ?? (voices.contains(defaultHeygenVoice) ? defaultHeygenVoice : voices.first ?? defaultHeygenVoice)
        let hermes = info.provider?.trimmingCharacters(in: .whitespaces).isEmpty == false ? providerName(info.provider ?? "") : nil
        return ReadVoicePicker(
            engine: engine,
            engineOptions: [.init(engine: .heygen, title: "HeyGen (무료)"),
                            .init(engine: .hermes, title: hermes.map { "Hermes 설정(\($0))" } ?? "Hermes 설정")],
            voices: voices, voice: voice)
    }

    /// `nadine` → `Nadine`.
    static func voiceTitle(_ key: String) -> String { key.prefix(1).uppercased() + key.dropFirst() }

    /// HeyGen을 골랐는데 서버에 OpenRouter 키가 없을 때의 안내.
    static let missingKeyNote = "OpenRouter 키 없음"

    static func readVoiceNote(_ info: TTSInfo?) -> String? {
        info?.engine == TTSSettings.Engine.heygen.rawValue && info?.heygenAvailable == false ? missingKeyNote : nil
    }

    /// 선택 값을 바꾼 TTSInfo. 저장이 실패하면 바꾼 항목만 이전 값으로 되돌린다(그 사이 다른 항목의 변경은 둔다).
    static func applying(_ info: TTSInfo, engine: TTSSettings.Engine? = nil, voice: String? = nil) -> TTSInfo {
        var updated = info
        if let engine { updated.engine = engine.rawValue }
        if let voice { updated.voice = voice }
        return updated
    }

    static func rollingBack(_ current: TTSInfo, engine: String?? = nil, voice: String?? = nil) -> TTSInfo {
        var updated = current
        if let engine { updated.engine = engine }
        if let voice { updated.voice = voice }
        return updated
    }

    /// `읽기 음성: Hermes 설정(Edge) · 연결 안 되면 아이폰 음성`. 서버에 TTS가 없거나 닿지 않으면 `읽기 음성: 아이폰 음성`.
    /// 실제로 HeyGen으로 읽으면 `읽기 음성: HeyGen · 연결 안 되면 아이폰 음성`. HeyGen인데 키가 없으면 서버가 Hermes 설정으로 읽으니 그 줄을 따른다.
    static func readVoiceLine(_ info: TTSInfo?) -> String {
        if info?.effectiveEngine == TTSSettings.Engine.heygen.rawValue { return "읽기 음성: HeyGen · 연결 안 되면 아이폰 음성" }
        guard let info, info.available, let provider = info.provider?.trimmingCharacters(in: .whitespaces), !provider.isEmpty else {
            return "읽기 음성: 아이폰 음성"
        }
        return "읽기 음성: Hermes 설정(\(providerName(provider))) · 연결 안 되면 아이폰 음성"
    }

    /// Hermes provider 키(`edge`) → 보이는 이름(`Edge`). 모르는 키는 첫 글자만 대문자.
    static func providerName(_ key: String) -> String {
        let known = ["edge": "Edge", "openai": "OpenAI", "elevenlabs": "ElevenLabs", "minimax": "MiniMax", "xai": "xAI",
                     "neutts": "NeuTTS", "kittentts": "KittenTTS"]
        return known[key.lowercased()] ?? key.prefix(1).uppercased() + key.dropFirst()
    }

    struct VoiceRow: Identifiable, Equatable {
        /// 행 id: 기본은 "default", 나머지는 목소리 identifier.
        let id: String
        /// nil = 기본.
        let voiceID: String?
        let title: String
        let detail: String?
        let selected: Bool
    }

    /// `기본` + 설치된 목소리(품질 높은 순). 고른 목소리가 목록에 없으면(지워짐) 기본에 표시한다.
    static func voiceRows(installed: [SpeechVoiceOption], selected: String?) -> [VoiceRow] {
        let korean = SpeechReader.koreanVoices(in: installed)
        let chosen = selected.flatMap { id in korean.contains { $0.id == id } ? id : nil }
        let best = korean.first.map { "\($0.name) · \(qualityText($0.quality) ?? "기본 품질")" }
        var rows = [VoiceRow(id: "default", voiceID: nil, title: "기본", detail: best, selected: chosen == nil)]
        rows += korean.map {
            VoiceRow(id: $0.id, voiceID: $0.id, title: $0.name, detail: qualityText($0.quality), selected: chosen == $0.id)
        }
        return rows
    }

    static func qualityText(_ quality: SpeechVoiceOption.Quality) -> String? {
        switch quality {
        case .premium: "프리미엄"
        case .enhanced: "고품질"
        case .standard: nil
        }
    }

    /// `1.5초`.
    static func delayText(_ seconds: Double) -> String { String(format: "%.1f초", seconds) }

    /// 0.8~3.0초, 0.1초 단위로 맞춰 저장한다.
    static func setDelay(_ value: Double, on settings: AppSettings) {
        settings.voiceEndpointDelay = AppSettings.clampedEndpointDelay(value)
    }

    static func setVoice(_ id: String?, on settings: AppSettings) {
        settings.voiceCallVoiceID = id
    }
}

/// 설정에서 고른 소리를 한 번 들려준다. 앞서 남은 세션 종류(받아쓰기 뒤 .record면 소리가 안 남, 통화 뒤 .playAndRecord면 다른 앱 음악이
/// 멈춘 채)와 상관없이 .playback(다른 앱 소리와 섞음)으로 켜고, 다 들리거나 멈추면 세션을 풀어 다른 앱 소리를 돌려준다.
/// 통화 중에는 부르지 않는다(화면이 막는다).
@MainActor
final class SoundPreview: NSObject, AVAudioPlayerDelegate {
    private let session: SoundPreviewSession
    private let makePlayer: (URL) -> AVAudioPlayer?
    private var player: AVAudioPlayer?

    init(session: SoundPreviewSession = AVAudioSession.sharedInstance(),
         makePlayer: @escaping (URL) -> AVAudioPlayer? = { try? AVAudioPlayer(contentsOf: $0) }) {
        self.session = session
        self.makePlayer = makePlayer
    }

    var isPlaying: Bool { player != nil }

    /// url이 nil(끔)이면 앞 소리만 멈춘다.
    func play(_ url: URL?) {
        stop()
        guard let url, let player = makePlayer(url) else { return }
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true, options: [])
        } catch {
            return
        }
        player.delegate = self
        self.player = player
        if !player.play() { finished() }
    }

    func stop() {
        guard let player else { return }
        player.stop()
        finished()
    }

    /// 다 들림(또는 멈춤): 세션을 풀어 다른 앱 소리를 되돌린다.
    func finished() {
        guard player != nil else { return }
        player?.delegate = nil
        player = nil
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(player)
        Task { @MainActor in
            // 늦게 온 앞 소리의 끝 알림이 새로 고른 소리를 끊지 않게
            guard let current = self.player, ObjectIdentifier(current) == finishedID else { return }
            self.finished()
        }
    }
}

/// 미리 듣기가 쓰는 오디오 세션 면(테스트는 가짜로 호출을 본다).
protocol SoundPreviewSession: AnyObject {
    func setCategory(_ category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                     options: AVAudioSession.CategoryOptions) throws
    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws
}

extension AVAudioSession: SoundPreviewSession {}

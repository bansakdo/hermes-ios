// 구현 목적: 음성 통화 화면(시안 2~5)과 통화를 여닫는 컨트롤러, 대화 화면의 `통화 중 0:42` 띠(D6).
// 화면에는 상태 글씨가 없다: 막대 파형·자막·도구 한 줄로 보이고, VoiceOver는 상태를 말로 읽는다.
// 디자인 패턴: VoiceCallController가 앱 전체에 하나 있어 글로 보기로 내려가도 통화(VoiceCallSession)가 이어지고,
// 어느 탭·화면에서든 맨 위 띠를 눌러 돌아온다. 통화 화면은 앱 맨 위의 fullScreenCover로 뜬다.
import SwiftUI
import UIKit

@Observable @MainActor
final class VoiceCallController {
    private(set) var session: VoiceCallSession?
    /// 통화 화면이 그리는 통화. 끝난 뒤에도 화면이 내려가는 동안 남겨 둔다(빈 화면이 비치지 않게).
    private(set) var shownSession: VoiceCallSession?
    /// 통화 화면이 떠 있는지. 글로 보기면 false지만 통화는 이어진다.
    var isPresented = false
    /// 통화가 중단(전화·다른 앱 오디오·앱 나감)으로 끝났을 때 대화 화면에 잠깐 보이는 안내.
    private(set) var notice: String?
    static let interruptedNotice = "통화 끝"
    /// 통화 중 꺼 둔 받아쓰기·소리 내어 읽기의 VoiceOver 힌트.
    static let audioLockedHint = "통화 중에는 쓸 수 없음"

    /// 통화가 열려 있는 동안(글로 보기 포함) 받아쓰기·소리 내어 읽기를 막는다. 둘 다 오디오 세션 종류를 바꿔
    /// 통화의 마이크·에코 제거를 깨뜨린다.
    var locksAudioFeatures: Bool { session.map { $0.stage != .ended } ?? false }

    @ObservationIgnored private let store: ChatStore
    @ObservationIgnored private let settings: AppSettings
    @ObservationIgnored private let speech: SpeechReader
    @ObservationIgnored private let makeEngine: @MainActor () -> VoiceCallEngine
    @ObservationIgnored private let clock: VoiceCallClock
    @ObservationIgnored private let installedVoices: @MainActor () -> [SpeechVoiceOption]
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(store: ChatStore, settings: AppSettings, speech: SpeechReader,
         makeEngine: @escaping @MainActor () -> VoiceCallEngine = VoiceCallController.defaultEngine,
         clock: VoiceCallClock? = nil,
         installedVoices: @escaping @MainActor () -> [SpeechVoiceOption] = SpeechReader.installedKoreanVoices) {
        self.store = store
        self.settings = settings
        self.speech = speech
        self.makeEngine = makeEngine
        self.clock = clock ?? SystemVoiceCallClock()
        self.installedVoices = installedVoices
        store.holdsWindow = { [weak self] chatId in self?.holdsWindow(of: chatId) == true }
    }

    static func defaultEngine() -> VoiceCallEngine { defaultEngine(tts: nil) }

    /// tts가 있으면 답을 서버 음성(Hermes TTS 설정)으로 읽는다. 안 되는 문장은 아이폰 음성.
    static func defaultEngine(tts: ServerSpeech.Fetch?, ttsEngine: ServerSpeech.EngineProbe? = nil,
                              ttsLastEngine: (@Sendable () -> String?)? = nil) -> VoiceCallEngine {
        #if DEBUG
        if let demo = VoiceCallDemo.engine() { return demo }
        #endif
        return VoiceCallAudio(tts: tts, ttsEngine: ttsEngine, ttsLastEngine: ttsLastEngine)
    }

    /// 이 대화를 통화가 쓰고 있다(끝나기 전, 글로 보기 포함): 대화 화면을 떠나도 창을 줄이지 않는다(최종 검토 M2).
    /// 통화는 보낸 말의 턴 행(내 질문·답)을 창에서 찾아 따라 읽는다. 새 대화에서 연 통화는 첫 말이 대화를 만든 뒤부터.
    func holdsWindow(of chatId: String) -> Bool {
        guard let session, session.stage != .ended else { return false }
        return session.chatId == chatId
    }

    /// 통화를 연다. 이미 통화 중이면 그 통화 화면으로 돌아간다(두 통화가 오디오를 다투지 않게).
    func start(_ request: VoiceCallStart) {
        if let session, session.isActive {
            isPresented = true
            return
        }
        speech.stop()  // 소리 내어 읽기와 오디오 세션이 겹치지 않게
        let engine = makeEngine()
        engine.endpointDelay = settings.voiceEndpointDelay
        engine.voiceIdentifier = SpeechReader.callVoice(among: installedVoices(), preferred: settings.voiceCallVoiceID)?.id
        engine.thinkingCue = settings.thinkingCue
        engine.startSound = settings.callStartSound
        let session = VoiceCallSession(request: request, store: store, engine: engine, clock: clock)
        session.onEnded = { [weak self, weak session] in
            guard let self, let session else { return }
            self.ended(session)
        }
        self.session = session
        shownSession = session
        isPresented = true
        Task { await session.begin() }
    }

    /// 글로 보기: 통화 화면을 내리고 대화로 돌아간다. 통화는 이어진다.
    func showChat() { isPresented = false }

    /// 띠를 눌렀을 때 통화 화면으로 돌아간다.
    func showCall() {
        guard session?.isActive == true else { return }
        isPresented = true
    }

    func end() { session?.end() }

    /// 시작 실패 안내를 닫았다.
    func closeFailed() {
        isPresented = false
        session = nil
    }

    private func ended(_ ended: VoiceCallSession) {
        guard ended === session else { return }
        isPresented = false
        session = nil
        if case .interrupted = ended.endReason { show(Self.interruptedNotice) }
        // 앱이 백그라운드로 가며 끝났어도 끝 표시를 마저 보낸다.
        let background = BackgroundTask(name: "voice-call-end")
        Task {
            await ended.waitForMarkers()
            background.end()
        }
    }

    private func show(_ text: String) {
        notice = text
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.notice = nil
        }
    }
}

/// 백그라운드에서도 잠깐 더 돌 수 있게 하는 UIKit 작업 하나. end는 한 번만 효과가 있다.
@MainActor
private final class BackgroundTask {
    private var id = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}

struct VoiceCallView: View {
    let session: VoiceCallSession
    let controller: VoiceCallController
    @Environment(ChatStore.self) private var store
    @Environment(\.openURL) private var openURL

    var body: some View {
        let phase = session.phase
        ZStack {
            Theme.bg.ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 24).frame(maxHeight: 64)
                VStack(spacing: 22) {
                    CallWaveform(phase: phase, micLevel: session.engine.micLevel, speakLevel: session.engine.speakLevel,
                                 sampleInterval: session.engine.levelSampleInterval)
                    if phase == .thinking, let tool = session.toolLine { toolRow(tool) }
                    if let caption = session.caption {
                        Text(caption)
                            .font(.system(size: 15))
                            .lineSpacing(5)
                            .foregroundStyle(phase == .speaking ? Theme.text : phase == .listening ? Theme.strong : Theme.muted)
                            .multilineTextAlignment(.center)
                            .lineLimit(6)
                            .frame(maxWidth: 270)
                            .accessibilityIdentifier("call.caption")
                    }
                }
                .padding(.horizontal, 16)
                Spacer(minLength: 16)
                controls
                    .padding(.bottom, 24)
            }
        }
        .onChange(of: phase) { _, new in
            guard new != .idle, new != .ended else { return }
            AccessibilityNotification.Announcement(new.accessibilityText).post()
        }
        .alert(session.failure?.title ?? "", isPresented: Binding(get: { session.failure != nil }, set: { _ in })) {
            if session.failure?.opensSettings == true {
                Button("설정 열기") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                    controller.closeFailed()
                }
                Button("취소", role: .cancel) { controller.closeFailed() }
            } else {
                Button("확인", role: .cancel) { controller.closeFailed() }
            }
        } message: {
            Text(session.failure?.message ?? "")
        }
    }

    /// 프로필 대화는 프로필 아이콘·이름, 아니면 대화 제목(새 대화면 `새 대화`). 오른쪽은 통화 시간.
    private var topBar: some View {
        HStack(spacing: 8) {
            let conversation = session.chatId.flatMap { store.conversation($0) }
            let profile = conversation?.profile ?? session.request.profile
            let named = profile.flatMap { $0 == "default" ? nil : $0 }
            ProfileAvatarView(name: named, size: 26)
                .accessibilityHidden(true)
            Text(named.map { ProfileChat.displayName($0, profiles: store.profiles) } ?? conversation?.title ?? "새 대화")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .accessibilityIdentifier("call.title")
            Spacer(minLength: 8)
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                Text(VoiceCallFormat.elapsed(session.elapsedSeconds))
                    .font(.system(size: 13).monospacedDigit())
                    .foregroundStyle(Theme.muted)
                    .accessibilityLabel("통화 시간 \(VoiceCallFormat.elapsed(session.elapsedSeconds))")
                    .accessibilityIdentifier("call.timer")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
    }

    private func toolRow(_ tool: VoiceCallToolLine) -> some View {
        HStack(spacing: 6) {
            Image(systemName: tool.icon).font(.system(size: 12, weight: .semibold)).accessibilityHidden(true)
            Text(tool.text).lineLimit(1)
        }
        .font(.system(size: 13))
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Theme.chip, in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("call.tool")
    }

    private var controls: some View {
        HStack(alignment: .top, spacing: 28) {
            CallControlButton(systemName: session.isMuted ? "mic.slash.fill" : "mic.fill", label: "음소거",
                              identifier: "call.mute", selected: session.isMuted) { session.toggleMute() }
                .disabled(!session.isActive || session.phase == .idle)
            CallControlButton(systemName: "xmark", label: "끝내기", identifier: "call.end", prominent: true) {
                if session.isActive { controller.end() } else { controller.closeFailed() }
            }
            CallControlButton(systemName: "keyboard", label: "글로 보기", identifier: "call.showChat") {
                controller.showChat()
            }
            .disabled(!session.isActive)
        }
    }
}

/// 통화 화면 아래 원 버튼(58pt)과 그 밑 이름. 끝내기는 진한 무채색 원(strong 바탕, bg 아이콘), 빨강은 쓰지 않는다.
private struct CallControlButton: View {
    let systemName: String
    let label: String
    let identifier: String
    var prominent = false
    var selected = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: systemName)
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(prominent ? Theme.bg : Theme.strong)
                    .frame(width: 58, height: 58)
                    .background(prominent ? Theme.strong : Theme.chip, in: Circle())
                    .overlay(Circle().strokeBorder(selected ? Theme.strong : .clear, lineWidth: 1.5))
                Text(label)
                    .font(.system(size: 11.5))
                    .foregroundStyle(Theme.muted)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier(identifier)
    }
}

/// 글로 보기 중인 통화의 띠를 앱 전체(모든 탭·화면)에 둔다: iOS 26.1부터는 탭 막대 위 액세서리,
/// 26.0은 액세서리를 끌 수 없어(빈 칸이 남는다) 탭 화면 아래 여백에 둔다.
struct VoiceCallBannerAccessory: ViewModifier {
    let calls: VoiceCallController

    private var shown: VoiceCallSession? {
        guard let call = calls.session, call.isActive, !calls.isPresented else { return nil }
        return call
    }

    func body(content: Content) -> some View {
        if #available(iOS 26.1, *) {
            content.tabViewBottomAccessory(isEnabled: shown != nil) {
                if let call = shown { VoiceCallBanner(session: call) { calls.showCall() } }
            }
        } else {
            content.safeAreaInset(edge: .bottom, spacing: 0) {
                if let call = shown { VoiceCallBanner(session: call) { calls.showCall() } }
            }
        }
    }
}

/// 글로 보기 중인 통화의 띠(모든 탭·화면): `통화 중 0:42`, 강조색 옅은 바탕. 누르면 통화 화면으로 돌아간다.
struct VoiceCallBanner: View {
    let session: VoiceCallSession
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            TimelineView(.periodic(from: .now, by: 1)) { _ in
                HStack(spacing: 8) {
                    CallWaveShape()
                        .fill(Theme.accent)
                        .frame(width: 16, height: 16)
                        .accessibilityHidden(true)
                    Text(VoiceCallFormat.banner(session.elapsedSeconds))
                        .font(.footnote.weight(.semibold).monospacedDigit())
                        .foregroundStyle(Theme.accent)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.up")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal)
                .frame(minHeight: 44)
                .background(Theme.accent.opacity(0.12))
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(.plain)
        .accessibilityHint("통화 화면으로 돌아가기")
        .accessibilityIdentifier("call.banner")
    }
}

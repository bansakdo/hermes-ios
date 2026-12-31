// 구현 목적: Hermes 앱 진입점(항상 홈 탭에서 시작). 탭은 홈·채팅·편지함·작업·설정. 앱이 앞으로 오면 WS를 붙이고 놓친 메시지를 resync한다.
// 푸시 알림(PushNotifications.shared): 처음 메시지를 보낸 뒤 권한을 묻고, 앞으로 올 때 권한·등록을 다시 확인하고, 안 읽은 편지함 수로
// 앱 아이콘 배지를 맞춘다. 알림을 눌러 연 화면은 앱 화면이 처음 나타날 때(attach) 적용한다(꺼져 있던 앱 포함).
import SwiftUI

@main
struct HermesApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @Environment(\.scenePhase) private var scenePhase
    @State private var settings: AppSettings
    @State private var store: ChatStore
    @State private var inbox: InboxStore
    @State private var rooms: RoomStore
    @State private var jobs: JobsStore
    @State private var navigation: AppNavigation
    @State private var speech: SpeechReader
    @State private var terminalSettings: TerminalSettings
    @State private var terminal: TerminalPresenter
    @State private var calls: VoiceCallController
    @State private var push: PushNotifications
    private let api: APIClient

    init() {
        Theme.configureAppearance()
        let settings = AppSettings()
        #if DEBUG
        Self.seedForUITests(settings)
        #endif
        let api = APIClient(settings: settings)
        self.api = api
        _settings = State(initialValue: settings)
        let store = ChatStore(api: api)
        let inbox = InboxStore(api: api)
        let push = PushNotifications.shared
        push.configure(api: api, settings: settings,
                       makeAPI: { url, token in APIClient(settings: FixedServerCredentials(serverURL: url, token: token)) })
        _push = State(initialValue: push)
        // 설치 직후가 아니라 처음 메시지를 보낸 뒤 알림 권한을 묻는다(이미 정해졌으면 묻지 않는다. 통화 중이면 끝난 뒤).
        store.onMessageSent = { Task { await push.messageSent() } }
        store.onInboxEvent = { inbox.apply($0) }
        let rooms = RoomStore(api: api)
        store.onRoomEvent = { rooms.apply($0) }
        rooms.onReport = { [weak store] in store?.report($0) }
        rooms.profileName = { [weak store] in ProfileChat.displayName($0, profiles: store?.profiles ?? []) }
        _rooms = State(initialValue: rooms)
        store.onConnected = {
            await inbox.refresh()
            await rooms.resync()
        }
        // 사용자가 다른 프로필에 새 대화를 시작하면 채팅 목록 칩을 `전체`로 되돌려 돌아왔을 때 그 대화가 보이게 한다.
        ConversationProfileFilter.followUserStarts(store: store, settings: settings)
        _store = State(initialValue: store)
        _inbox = State(initialValue: inbox)
        _jobs = State(initialValue: JobsStore(api: api))
        let navigation = AppNavigation(tab: .home)
        _navigation = State(initialValue: navigation)
        // 두 칸 화면: 열린 대화의 보관·삭제가 서버에서 확인되면 오른쪽 칸에서 그 화면을 뺀다(실패하면 그대로 열려 있다).
        store.onConversationRemoved = { navigation.conversationRemoved($0) }
        rooms.onDeleted = { navigation.roomRemoved($0) }
        // 시크릿 대화: 앱이 새로 켜지면 지난 실행에서 남은 것을 서버에서 모두 지우고, 화면을 떠나면 확인 없이 바로 지운다.
        store.beginSecretSweep()
        navigation.onSecretLeave = { chatId in
            if let chatId { Task { await store.purgeSecret(chatId) } } else { store.discardSecretDraft() }
        }
        // 통화와 소리 내어 읽기는 서버 음성(Hermes TTS 설정)으로 읽고, 안 되는 문장만 아이폰 음성으로 읽는다.
        let tts: ServerSpeech.Fetch = { text in try await api.tts(text: text) }
        // 세션(통화·읽기)마다 한 번 엔진을 묻는다: HeyGen이면 문장 마감이 더 길다. 못 읽으면 기본 마감.
        let ttsEngine: ServerSpeech.EngineProbe = {
            let engine = try? await api.ttsInfo().effectiveEngine
            if let engine { AppSettings.rememberTTSEngine(engine) }   // 다음 세션은 확인이 오기 전에도 맞는 마감으로 시작
            return engine
        }
        let ttsLastEngine: @Sendable () -> String? = { AppSettings.rememberedTTSEngine() }
        let deviceVoice = SystemSpeechSynthesizer()
        let serverPlayer = SystemServerAudioPlayer()
        deviceVoice.keepsSession = { [weak serverPlayer] in serverPlayer?.holdsSession ?? false }
        let speech = SpeechReader(synthesizer: ServerSpeechSynthesizer(fallback: deviceVoice, player: serverPlayer, engine: ttsEngine, lastEngine: ttsLastEngine, fetch: tts))
        _speech = State(initialValue: speech)
        let calls = VoiceCallController(store: store, settings: settings, speech: speech,
                                        makeEngine: { VoiceCallController.defaultEngine(tts: tts, ttsEngine: ttsEngine, ttsLastEngine: ttsLastEngine) })
        _calls = State(initialValue: calls)
        push.permissionBlocked = { calls.locksAudioFeatures }
        let terminalSettings = TerminalSettings(app: settings)
        _terminalSettings = State(initialValue: terminalSettings)
        let presenter = TerminalPresenter(isReady: { terminalSettings.isReadyToConnect }, makeConnection: {
            TerminalConnection(settings: terminalSettings)
        })
        // 사용자 이름이 비어 있으면(도구 카드 메뉴 등) 설정 탭으로 보내 `사용자 이름 필요`를 보여 준다.
        presenter.onSetupRequired = { navigation.tab = .settings }
        _terminal = State(initialValue: presenter)
    }

    #if DEBUG
    /// UI 테스트 전용: 실행 환경에 서버 주소·토큰이 있으면 화면이 뜨기 전에 설정에 넣는다(Release에는 없다).
    private static func seedForUITests(_ settings: AppSettings) {
        let env = ProcessInfo.processInfo.environment
        if let text = env["HERMES_UITEST_SERVER"], let url = AppSettings.validatedServerURL(text) {
            settings.serverURL = url
        }
        if let token = env["HERMES_UITEST_TOKEN"], token != settings.token {
            try? settings.saveToken(token)
        }
    }
    #endif

    var body: some Scene {
        WindowGroup {
            // 탭 막대의 선택은 selectTab을 거친다: 보고 있는 채팅 탭을 다시 누른 것(맨 처음 화면으로)을 뒤로와 가린다.
            TabView(selection: Binding(get: { navigation.tab }, set: { navigation.selectTab($0) })) {
                Tab("홈", systemImage: "house", value: AppNavigation.Tab.home) {
                    HomeView()
                }
                Tab("채팅", systemImage: "bubble.left.and.bubble.right", value: AppNavigation.Tab.chat) {
                    ConversationListView()
                }
                Tab("편지함", systemImage: "tray", value: AppNavigation.Tab.inbox) {
                    InboxView()
                }
                .badge(inbox.unread)
                Tab("작업", systemImage: "clock.arrow.circlepath", value: AppNavigation.Tab.jobs) {
                    JobsView()
                }
                Tab("설정", systemImage: "gearshape", value: AppNavigation.Tab.settings) {
                    SettingsView(api: api)
                }
            }
            .tint(Theme.primary)
            .background(Theme.bg.ignoresSafeArea())
            // 글로 보기 중인 통화: 어느 탭·화면에서든 탭 막대 위 띠로 보이고, 누르면 통화 화면으로 돌아간다(마이크가 켜져 있음을 늘 알린다).
            .modifier(VoiceCallBannerAccessory(calls: calls))
            // 시크릿 대화를 나간 뒤 `시크릿 대화 삭제됨`: 어느 탭으로 갔든 아래에 잠깐 보인다.
            .modifier(SecretNoticeToast(store: store))
            // 창 크기가 바뀌면(Duo 접기·펼치기, 아이패드 창 크기) 허용 방향을 다시 묻는다(OrientationPolicy).
            .onGeometryChange(for: CGSize.self) { $0.size } action: { _ in OrientationPolicy.refreshAll() }
            .environment(navigation)
            .environment(store)
            .environment(inbox)
            .environment(rooms)
            .environment(jobs)
            .environment(settings)
            .environment(speech)
            .environment(terminalSettings)
            .environment(terminal)
            .environment(calls)
            .environment(push)
            // 음성 통화 화면. 글로 보기로 내려가도 통화는 이어지고 대화 화면의 띠로 돌아온다.
            .fullScreenCover(isPresented: $calls.isPresented) {
                if let session = calls.shownSession {
                    VoiceCallView(session: session, controller: calls)
                        .environment(store)
                }
            }
            .fullScreenCover(isPresented: $terminal.isPresented, onDismiss: { terminal.dismissed() }) {
                if let connection = terminal.connection {
                    TerminalScreen(connection: connection, initialInput: terminal.initialInput)
                        .environment(terminalSettings)
                        .environment(terminal)
                }
            }
            .task {
                // 화면이 준비됐다: 알림을 눌러 앱을 연 경우(cold start) 그 화면을 연다.
                push.attach(navigation)
                // D12: 런치 인자 `-terminalDemo`일 때만 실제 SSH 없이 터미널 화면을 바로 연다.
                if TerminalDemo.isEnabled { terminal.open() }
            }
            .onChange(of: inbox.unread) { _, unread in
                Task { await push.updateBadge(unread: unread) }
            }
            // 통화가 끝나면 미뤄 둔 알림 권한 요청을 띄운다.
            .onChange(of: calls.locksAudioFeatures) { _, locked in
                if !locked { Task { await push.permissionUnblocked() } }
            }
            // 서버 주소·토큰을 바꾸면 새 서버에 기기를 다시 등록한다(예전 서버에서는 지운다).
            .onChange(of: settings.serverURL.absoluteString + "\n" + settings.token) { _, _ in
                Task { await push.serverChanged() }
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                switch phase {
                case .active:
                    terminal.scenePhaseBecameActive()
                    store.start()
                    rooms.setActive(true)
                    Task {
                        await push.refreshAuthorization()
                        await store.resync()
                        // 지난번에 실패한 시크릿 대화 삭제를 다시 보낸다.
                        await store.retrySecretCleanup()
                        await inbox.refresh()
                        // 알림이 바꿔 둔 아이콘 배지를 지금 안 읽은 수로 맞춘다(수가 같으면 아래 onChange가 불리지 않는다).
                        // 목록을 받지 못했으면 예전 수로 덮지 않는다.
                        if inbox.lastRefreshSucceeded { await push.updateBadge(unread: inbox.unread) }
                    }
                case .background:
                    // 백그라운드에서는 소켓이 끊기므로 놓고, 돌아오면 다시 붙어 resync로 빈 곳을 채운다.
                    store.stop()
                    rooms.setActive(false)
                    speech.stop()
                    terminal.scenePhaseLeftActive()
                default:
                    break
                }
            }
        }
    }
}

// 구현 목적: 설정 첫 화면. 연결(서버 연결·서버 상태)과 앱(홈 화면·알림·프로필·도구 연결·음성 통화·터미널) 두 묶음의 목록이다.
// 설계(설정 정리 2026-11-29): 첫 화면에는 서버 주소·토큰을 보이지 않고 입력칸도 두지 않는다. 바꾸기는 서버 연결 화면의 시트에서 한다.
import SwiftUI

enum SettingsPresentation {
    /// 홈 화면 줄 오른쪽: 홈에 보일 항목 중 켠 개수.
    static func homeVisibleText(_ settings: AppSettings) -> String {
        let count = [settings.showSummary, settings.showWaiting, settings.showRecent, settings.showJobs].filter { $0 }.count
        return "\(count)개 표시"
    }

    /// 토큰 줄: 값은 보이지 않는다.
    static func tokenText(_ token: String) -> String {
        token.isEmpty ? "없음" : "설정됨 · 키체인"
    }

    enum TerminalRoute: Equatable { case openTerminal, showSettings }

    /// `터미널` 줄을 눌렀을 때: 접속 준비가 됐으면 터미널을 열고, 아니면 빠진 값을 볼 설정 화면으로.
    static func terminalRoute(isReady: Bool) -> TerminalRoute {
        isReady ? .openTerminal : .showSettings
    }

    static func status(_ connection: ConnectionState) -> ConnectionStatus {
        switch connection {
        case .connected: .connected
        case .connecting: .checking
        case .offline: .disconnected
        case .unauthorized: .rejected
        }
    }
}

struct SettingsView: View {
    let api: HermesAPI
    @Environment(AppSettings.self) private var settings
    @Environment(ChatStore.self) private var store
    @Environment(TerminalSettings.self) private var terminalSettings
    @Environment(TerminalPresenter.self) private var terminal
    @State private var showTerminalSettings = false
    /// 서버 상태 진입 줄의 요약. 설정이 나타날 때 한 번만 읽는다(폴링 없음).
    @State private var statusSummary: [ServerStatusFormat.SummaryPart]?

    var body: some View {
        NavigationStack {
            Form {
                Section("연결") {
                    NavigationLink {
                        ServerConnectionView(api: api)
                    } label: {
                        serverConnectionLabel
                    }
                    .accessibilityIdentifier("settings.serverConnection")
                    NavigationLink {
                        ServerStatusView(api: api)
                    } label: {
                        serverStatusLabel
                    }
                    .accessibilityIdentifier("settings.serverStatus")
                }
                .listRowBackground(Theme.surface)

                Section("앱") {
                    NavigationLink {
                        HomeSettingsView()
                    } label: {
                        HStack {
                            Label("홈 화면", systemImage: "house")
                            Spacer()
                            Text(SettingsPresentation.homeVisibleText(settings)).foregroundStyle(Theme.muted)
                        }
                    }
                    .accessibilityIdentifier("settings.home")
                    NavigationLink {
                        NotificationSettingsView()
                    } label: {
                        Label("알림", systemImage: "bell")
                    }
                    .accessibilityIdentifier("settings.notifications")
                    NavigationLink {
                        ProfilesView(api: api)
                    } label: {
                        Label("프로필", systemImage: "person.2")
                    }
                    .accessibilityIdentifier("settings.profiles")
                    if let toolsAPI = api as? ToolConnectionsAPI {
                        NavigationLink {
                            ToolConnectionsView(api: toolsAPI)
                        } label: {
                            Label("도구 연결", systemImage: "puzzlepiece.extension")
                        }
                        .accessibilityIdentifier("settings.tools")
                    }
                    NavigationLink {
                        VoiceCallSettingsView(api: api)
                    } label: {
                        Label("음성 통화", systemImage: "waveform")
                    }
                    .accessibilityIdentifier("settings.voiceCall")
                    Button {
                        switch SettingsPresentation.terminalRoute(isReady: terminalSettings.isReadyToConnect) {
                        case .openTerminal: terminal.open()
                        case .showSettings: showTerminalSettings = true
                        }
                    } label: {
                        HStack {
                            Label("터미널", systemImage: "terminal")
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.placeholder)
                        }
                        .contentShape(Rectangle())
                    }
                    .foregroundStyle(Theme.strong)
                    .accessibilityIdentifier("settings.terminal")
                    NavigationLink {
                        TerminalSettingsView()
                    } label: {
                        Label("터미널 설정", systemImage: "slider.horizontal.3")
                    }
                    .accessibilityIdentifier("settings.terminalSettings")
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("설정")
            .navigationDestination(isPresented: $showTerminalSettings) { TerminalSettingsView() }
            // 서버 주소·토큰을 저장하면 새 서버 값으로 다시 읽는다. 취소된 요청은 기존 요약을 지우지 않는다.
            .task(id: settings.serverURL.absoluteString + "\n" + settings.token) {
                statusSummary = await ServerStatusFormat.loadSummary(previous: statusSummary) { try await api.system() }
            }
        }
    }

    private var serverConnectionLabel: some View {
        let status = SettingsPresentation.status(store.connection)
        return Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("서버 연결")
                Text(status.text)
                    .font(.system(size: 12))
                    .foregroundStyle(status.color)
                    .accessibilityLabel(status.accessibilityText)
            }
        } icon: {
            Image(systemName: "link")
        }
    }

    private var serverStatusLabel: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                Text("서버 상태")
                if let parts = statusSummary, !parts.isEmpty {
                    parts.enumerated().reduce(Text("")) { acc, item in
                        let part = Text("\(item.element.label) ").foregroundStyle(Theme.label)
                            + Text(item.element.text).foregroundStyle(item.element.warn ? Theme.warn : Theme.label)
                        return item.offset == 0 ? part : acc + Text(" · ").foregroundStyle(Theme.label) + part
                    }
                    .font(.system(size: 12))
                }
            }
        } icon: {
            Image(systemName: "gauge.with.needle")
        }
    }
}

/// 설정 › 홈 화면: 홈에 보일 항목 토글(첫 화면에서 옮겨 왔다). 값은 바로 저장된다.
struct HomeSettingsView: View {
    @Environment(AppSettings.self) private var settings

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section("홈에 보일 항목") {
                Toggle("요약 칩", isOn: $settings.showSummary)
                Toggle("답을 기다리는 카드", isOn: $settings.showWaiting)
                Toggle("최근 대화", isOn: $settings.showRecent)
                Toggle("살펴볼 작업", isOn: $settings.showJobs)
            }
            .tint(Theme.accent)
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("홈 화면")
        .navigationBarTitleDisplayMode(.inline)
    }
}

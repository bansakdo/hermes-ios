// 구현 목적: 설정 › 터미널 화면(시안 1). 접속 대상·접속 키·서버 지문·세션·글자 크기를 편집하고 터미널을 연다.
// 설계: 값은 `TerminalSettings`(UserDefaults)에 바로 저장한다. 사용자 이름이 비면 `터미널 열기`를 막는다.
import SwiftUI

struct TerminalSettingsView: View {
    /// 터미널 화면의 시트로 띄운 경우: 두 번째 터미널을 열지 않도록 `터미널 열기`를 숨긴다.
    var fromTerminal = false
    @Environment(TerminalSettings.self) private var settings
    @Environment(TerminalPresenter.self) private var presenter
    @State private var fingerprint: FingerprintState = .none
    @State private var showFingerprint = false
    @State private var showCommands = false

    enum FingerprintState: Equatable {
        case none, unreadable
        case stored(StoredHostKey)
    }

    private let hostKeys = HostKeyStore()

    private var canOpen: Bool { settings.isReadyToConnect }

    var body: some View {
        @Bindable var settings = settings
        Form {
            Section {
                row("서버") {
                    TextField("서버 연결 주소와 같음", text: $settings.host)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("terminal.settings.host")
                }
                row("포트") {
                    TextField("22", value: $settings.port, format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                        .accessibilityIdentifier("terminal.settings.port")
                }
                row("사용자") {
                    TextField("필수", text: $settings.user)
                        .multilineTextAlignment(.trailing)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("terminal.settings.user")
                }
            } header: {
                Text("접속 대상")
            } footer: {
                Text("서버를 비워 두면 설정 › 서버 연결의 주소로 접속. Tailscale 안에서만 접속.")
            }
            .listRowBackground(Theme.surface)

            Section("보안") {
                NavigationLink {
                    TerminalKeyView()
                } label: {
                    Label("접속 키", systemImage: "key")
                }
                .accessibilityIdentifier("terminal.settings.key")
                Button { showFingerprint = true } label: {
                    HStack {
                        Label("서버 지문", systemImage: "checkmark.shield")
                        Spacer()
                        Text(fingerprintText)
                            .font(.system(size: 13, design: .monospaced))
                            .foregroundStyle(Theme.muted)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.placeholder)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.settings.fingerprint")
            }
            .listRowBackground(Theme.surface)

            Section {
                Toggle("tmux로 세션 유지", isOn: $settings.useTmux)
                    .tint(Theme.accent)
                    .accessibilityIdentifier("terminal.settings.tmux")
                Button { showCommands = true } label: {
                    HStack {
                        Label("자주 쓰는 명령", systemImage: "bolt")
                        Spacer()
                        Text("\(settings.commands.count)").foregroundStyle(Theme.muted)
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.placeholder)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("terminal.settings.commands")
                Stepper(value: $settings.fontSize, in: TerminalSettings.fontSizeRange) {
                    HStack {
                        Label("글자 크기", systemImage: "textformat.size")
                        Spacer()
                        Text("\(settings.fontSize)pt").foregroundStyle(Theme.muted)
                    }
                }
                .accessibilityIdentifier("terminal.settings.font")
            } header: {
                Text("세션")
            } footer: {
                Text(TerminalSettingsView.sessionFooter(useTmux: settings.useTmux))
            }
            .listRowBackground(Theme.surface)

            Section {
                if !fromTerminal {
                Button { presenter.open() } label: {
                    Label("터미널 열기", systemImage: "terminal")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.onPrimary)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(!canOpen)
                .listRowBackground(canOpen ? Theme.primary : Theme.primary.opacity(0.4))
                .accessibilityIdentifier("terminal.settings.open")
                }
            } footer: {
                if settings.user.trimmingCharacters(in: .whitespaces).isEmpty {
                    Text("사용자 이름 필요").foregroundStyle(Theme.warn)
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("터미널")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: reloadFingerprint)
        .onChange(of: settings.effectiveHost) { reloadFingerprint() }
        .onChange(of: settings.port) { reloadFingerprint() }
        .sheet(isPresented: $showFingerprint, onDismiss: reloadFingerprint) {
            FingerprintSheet(host: settings.effectiveHost, port: settings.port, state: fingerprint, store: hostKeys)
        }
        .sheet(isPresented: $showCommands) {
            QuickCommandsSheet()
        }
    }

    /// 세션 묶음 안내. tmux를 끄면 세션 여러 개를 쓸 수 없다는 줄을 더한다.
    static func sessionFooter(useTmux: Bool) -> String {
        let base = "앱이 백그라운드로 가면 연결이 끊김. tmux를 켜 두면 다시 열 때 하던 화면 그대로 이어짐."
        return useTmux ? base : base + " tmux를 켜면 세션 여러 개 사용."
    }

    private var fingerprintText: String {
        switch fingerprint {
        case .none: "저장 없음"
        case .unreadable: "읽을 수 없음"
        case .stored(let key): HostKeyDisplay.shortFingerprint(key.fingerprint)
        }
    }

    private func reloadFingerprint() {
        do {
            if let key = try hostKeys.stored(host: settings.effectiveHost, port: settings.port) {
                fingerprint = .stored(key)
            } else {
                fingerprint = .none
            }
        } catch {
            fingerprint = .unreadable
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder _ field: () -> Content) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            field().foregroundStyle(Theme.muted)
        }
        .frame(minHeight: 44)
    }
}

/// 저장한 서버 지문 전체와 `지문 지우기`. 지우면 다음 접속에서 처음 보는 서버로 다시 묻는다.
private struct FingerprintSheet: View {
    let host: String
    let port: Int
    let state: TerminalSettingsView.FingerprintState
    let store: HostKeyStore
    @Environment(\.dismiss) private var dismiss
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("서버 지문")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.strong)
                .frame(maxWidth: .infinity)
                .padding(.top, 22)
            Text("\(host):\(port)")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
            Group {
                switch state {
                case .stored(let key):
                    VStack(alignment: .leading, spacing: 2) {
                        Text(HostKeyDisplay.algorithmLabel(key.algorithm))
                        Text(key.fingerprint)
                    }
                    .font(.system(size: 13, design: .monospaced))
                    .foregroundStyle(Theme.strong)
                    .textSelection(.enabled)
                case .none:
                    Text("저장한 지문 없음. 처음 접속할 때 확인 후 저장.").foregroundStyle(Theme.muted)
                case .unreadable:
                    Text("지문 저장소를 읽을 수 없음").foregroundStyle(Theme.warn)
                }
            }
            .font(.system(size: 14))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.surfaceBorder, lineWidth: 1))
            .padding(.top, 16)
            if failed {
                Text("지문 삭제 실패").font(.system(size: 13)).foregroundStyle(Theme.warn).padding(.top, 8)
            }
            if state != .none {
                Button("지문 지우기") {
                    do {
                        if case .unreadable = state { try store.resetAll() } else { try store.forget(host: host, port: port) }
                        dismiss()
                    } catch { failed = true }
                }
                .buttonStyle(FilledButtonStyle(kind: .destructive))
                .accessibilityIdentifier("terminal.fingerprint.forget")
                .padding(.top, 16)
                Text(state == .unreadable ? "손상된 저장소를 비우면 모든 서버를 다음 접속에서 처음 보는 서버로 다시 확인."
                                          : "지우면 다음 접속에서 처음 보는 서버로 다시 확인.")
                    .font(.system(size: 13)).foregroundStyle(Theme.muted).padding(.top, 8)
            }
            Button("닫기") { dismiss() }
                .buttonStyle(FilledButtonStyle(kind: .outline))
                .padding(.top, 12)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 20)
        .presentationDetents([.height(400)])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(40)
    }
}

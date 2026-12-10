// 구현 목적: 접속 키 화면(시안 2). 공개키 보기·복사·공유, Hermes에게 등록 부탁, 등록 확인(실제 접속 시도), 키 다시 만들기.
// 설계: 공개키 한 줄만 화면·공유·요청 문구에 쓴다(비밀키는 `SSHIdentity`의 NIOSSHPrivateKey 안에만 있다).
import SwiftUI
import UIKit

enum HermesKeyRequest {
    /// D3: 새 대화로 보내는 문구. 공개키 한 줄 외의 키 정보는 넣지 않는다.
    static func text(publicKeyLine: String) -> String {
        "이 아이폰의 SSH 공개키를 맥의 `~/.ssh/authorized_keys`에 추가해줘. 이미 같은 줄이 있으면 그대로 두고, `~/.ssh`는 700, 파일은 600 권한을 유지해줘.\n`\(publicKeyLine)`"
    }

    /// 라우팅 없이 새 대화로 보내는 요청(홈 입력창과 같은 경로: 채팅 탭이 열리고 그 화면이 보낸다).
    static func request(publicKeyLine: String) -> HomeSendRequest {
        HomeSendRequest(text: text(publicKeyLine: publicKeyLine), target: .newConversation)
    }
}

/// `등록 확인`: 짧게 접속해 보고 바로 끊는다. 서버 지문 확인(처음·변경)이 필요하면 여기서 묻지 않고
/// 터미널 화면의 시트로 보낸다(같은 시트를 하나만 두려는 선택).
@MainActor
@Observable
final class RegistrationCheck {
    enum Phase: Equatable { case idle, checking, success, failed(String) }
    private(set) var phase: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let makeConnection: @MainActor () -> TerminalConnection
    @ObservationIgnored private let timeout: Duration

    init(timeout: Duration = .seconds(20), makeConnection: @escaping @MainActor () -> TerminalConnection) {
        self.timeout = timeout
        self.makeConnection = makeConnection
    }

    /// 확인을 시작한다. 이미 돌고 있으면 무시한다.
    func start() {
        guard phase != .checking else { return }
        task = Task { await run() }
    }

    /// 진행 중이면 접속을 바로 끊고 `.idle`로 돌아간다(화면을 떠나거나 키를 다시 만들 때).
    func cancel() {
        task?.cancel()
        task = nil
    }

    /// 설정 값을 복사하되 tmux를 끈 임시 설정. 임시 저장소는 바로 지워 UserDefaults에 남지 않는다.
    static func probeSettings(from settings: TerminalSettings) -> TerminalSettings {
        let suite = "hermes.terminal.probe.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        let probe = TerminalSettings(defaults: defaults, serverURL: URL(string: "http://localhost")!)
        probe.host = settings.effectiveHost
        probe.port = settings.port
        probe.user = settings.user
        probe.useTmux = false
        defaults.removePersistentDomain(forName: suite)
        return probe
    }

    func run() async {
        guard phase != .checking else { return }
        phase = .checking
        let c = makeConnection()
        c.open()
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        var result: Phase = .failed(TerminalErrorText.unreachable)
        while clock.now < deadline {
            if Task.isCancelled { result = .idle; break }
            switch c.state {
            case .connected: result = .success
            case .disconnected(let reason): result = .failed(reason ?? TerminalErrorText.unknown)
            case .needsTrust: result = .failed(TerminalErrorText.prefix + "서버 지문 확인 필요 · 터미널에서 먼저 접속")
            case .hostKeyChanged: result = .failed(TerminalErrorText.prefix + "서버 키 변경됨")
            case .idle, .connecting, .reconnecting:
                try? await Task.sleep(for: .milliseconds(100))
                continue
            }
            break
        }
        c.close()
        phase = result
    }
}

struct TerminalKeyView: View {
    @Environment(TerminalSettings.self) private var settings
    @Environment(AppNavigation.self) private var navigation
    @State private var identity: SSHIdentity?
    @State private var loadFailed = false
    @State private var copied = false
    @State private var confirmReset = false
    @State private var resetFailed = false
    @State private var check: RegistrationCheck?

    private var canConnect: Bool {
        !settings.user.trimmingCharacters(in: .whitespaces).isEmpty
            && !settings.effectiveHost.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                if let identity {
                    content(identity)
                } else if loadFailed {
                    Text(TerminalErrorText.prefix + "접속 키를 읽을 수 없음")
                        .foregroundStyle(Theme.warn)
                    Button("키 다시 만들기") { confirmReset = true }
                        .buttonStyle(FilledButtonStyle(kind: .destructive))
                        .padding(.top, 16)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
        .navigationTitle("접속 키")
        .navigationBarTitleDisplayMode(.inline)
        .task { load() }
        .onDisappear { check?.cancel() }
        .sheet(isPresented: $confirmReset) { ResetKeySheet(onConfirm: reset) }
    }

    @ViewBuilder
    private func content(_ identity: SSHIdentity) -> some View {
        Label {
            Text(identity.isSecureEnclave ? "이 아이폰 보안 칩 키" : "이 기기 키").foregroundStyle(Theme.strong)
        } icon: {
            Image(systemName: "shield").foregroundStyle(Theme.accent)
        }
        .font(.system(size: 20, weight: .bold))
        Text(identity.isSecureEnclave
             ? "비밀키는 보안 칩 밖으로 나가지 않음. 맥에는 아래 공개키만 등록."
             : "비밀키는 이 기기 밖으로 나가지 않음. 맥에는 아래 공개키만 등록.")
            .font(.system(size: 14))
            .foregroundStyle(Theme.muted)
            .padding(.top, 6)

        sectionLabel("공개키")
        Text(identity.publicKeyLine)
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(Theme.strong)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.surfaceBorder, lineWidth: 1))
            .accessibilityIdentifier("terminal.key.public")

        HStack(spacing: 10) {
            Button {
                UIPasteboard.general.string = identity.publicKeyLine
                copied = true
                Task { try? await Task.sleep(for: .seconds(2)); copied = false }
            } label: {
                Label(copied ? "복사됨" : "복사", systemImage: copied ? "checkmark" : "doc.on.doc")
            }
            .buttonStyle(FilledButtonStyle(kind: .outline))
            .accessibilityIdentifier("terminal.key.copy")
            ShareLink(item: identity.publicKeyLine) {
                Label("공유", systemImage: "square.and.arrow.up")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.strong)
                    .frame(maxWidth: .infinity, minHeight: 50)
                    .background(Theme.surface, in: Capsule())
                    .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
            }
            .accessibilityIdentifier("terminal.key.share")
        }
        .padding(.top, 12)

        Button {
            navigation.requestSend(HermesKeyRequest.request(publicKeyLine: identity.publicKeyLine))
        } label: {
            Label("Hermes에게 등록 부탁", systemImage: "sparkles")
        }
        .buttonStyle(FilledButtonStyle(kind: .primary))
        .accessibilityIdentifier("terminal.key.askHermes")
        .padding(.top, 12)
        Text("새 대화에서 Hermes가 ~/.ssh/authorized_keys에 이 키를 추가함. 직접 넣어도 됨.")
            .font(.system(size: 13))
            .foregroundStyle(Theme.muted)
            .padding(.top, 8)

        sectionLabel("상태")
        VStack(spacing: 0) {
            Button { runCheck() } label: {
                HStack {
                    Text("등록 확인").foregroundStyle(Theme.strong)
                    Spacer()
                    checkResult
                }
                .frame(minHeight: 48)
                .padding(.horizontal, 16)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canConnect || check?.phase == .checking)
            .accessibilityIdentifier("terminal.key.check")
            Divider().overlay(Theme.hairline)
            Button { confirmReset = true } label: {
                Text("키 다시 만들기")
                    .foregroundStyle(Theme.destructive)
                    .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                    .padding(.horizontal, 16)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("terminal.key.reset")
        }
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.surfaceBorder, lineWidth: 1))
        if !canConnect {
            Text("사용자 이름 필요").font(.system(size: 13)).foregroundStyle(Theme.warn).padding(.top, 8)
        }
        if resetFailed {
            Text("키 다시 만들기 실패").font(.system(size: 13)).foregroundStyle(Theme.warn).padding(.top, 8)
        }
        Text("키를 다시 만들면 맥의 ~/.ssh/authorized_keys에서 이전 키 줄(hermes-iphone)을 직접 지워야 함.")
            .font(.system(size: 13))
            .foregroundStyle(Theme.muted)
            .padding(.top, 8)
    }

    @ViewBuilder
    private var checkResult: some View {
        switch check?.phase ?? .idle {
        case .idle: EmptyView()
        case .checking: ProgressView()
        case .success:
            Label("접속 성공", systemImage: "checkmark").foregroundStyle(Theme.accent)
                .accessibilityIdentifier("terminal.key.success")
        case .failed(let text):
            Text(text).font(.system(size: 13)).foregroundStyle(Theme.warn).multilineTextAlignment(.trailing)
                .accessibilityIdentifier("terminal.key.failure")
        }
    }

    private func sectionLabel(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.label)
            .padding(.top, 22)
            .padding(.bottom, 8)
            .padding(.leading, 4)
    }

    private func load() {
        do {
            identity = try SSHKeyStore.loadOrCreate()
            loadFailed = false
        } catch {
            identity = nil
            loadFailed = true
        }
    }

    private func reset() {
        confirmReset = false
        check?.cancel()
        do {
            try SSHKeyStore.reset()
            check = nil
            resetFailed = false
            load()
        } catch {
            resetFailed = true
        }
    }

    private func runCheck() {
        // tmux 세션을 만들거나 붙지 않도록 tmux를 끈 임시 설정으로 접속한다(저장소에는 남기지 않음).
        let probe = RegistrationCheck.probeSettings(from: settings)
        let c = RegistrationCheck(makeConnection: { TerminalConnection(settings: probe) })
        check = c
        c.start()
    }
}

private struct ResetKeySheet: View {
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 24))
                .foregroundStyle(Theme.warn)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text("키 다시 만들기")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.strong)
            Text("이전 키는 지워지고 새 공개키가 만들어짐. 맥에 등록한 이전 키 줄은 직접 지워야 하고, 새 키는 다시 등록해야 접속됨.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            Button("키 다시 만들기", action: onConfirm)
                .buttonStyle(FilledButtonStyle(kind: .destructive))
                .accessibilityIdentifier("terminal.key.reset.confirm")
                .padding(.top, 20)
            Button("취소") { dismiss() }
                .buttonStyle(FilledButtonStyle(kind: .outline))
                .padding(.top, 10)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .presentationDetents([.height(340)])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(40)
    }
}

// 구현 목적: 터미널 전체 화면(fullScreenCover 내용). 위 막대·터미널 뷰·알약·키보드 버튼·시트를 한 화면에 모은다(시안 3~8·10).
// 설계: 연결 상태는 `TerminalConnection`이 갖고 화면은 보여 주기만 한다. 화면이 내려가면 반드시 `close()`를 부른다.
import SwiftUI
import UIKit

/// 터미널을 여는 길(설정 › 터미널 열기, 도구 카드 메뉴). 앱 환경에 하나 둔다.
@MainActor
@Observable
final class TerminalPresenter {
    var isPresented = false
    private(set) var connection: TerminalConnection?
    private(set) var initialInput: String?

    @ObservationIgnored private let makeConnection: @MainActor () -> TerminalConnection
    /// 사용자 이름·호스트가 채워져 있는가. 아니면 열지 않고 `onSetupRequired`로 설정 화면에 보낸다.
    @ObservationIgnored private let isReady: @MainActor () -> Bool
    @ObservationIgnored var onSetupRequired: @MainActor () -> Void = {}

    init(isReady: @escaping @MainActor () -> Bool = { true },
         makeConnection: @escaping @MainActor () -> TerminalConnection) {
        self.isReady = isReady
        self.makeConnection = makeConnection
    }

    /// 이미 열려 있으면 그대로 둔다. `initialInput`은 연결된 뒤 입력만 한다(실행은 사용자).
    func open(initialInput: String? = nil) {
        guard !isPresented else { return }
        guard isReady() else { onSetupRequired(); return }
        connection = makeConnection()
        self.initialInput = initialInput
        isPresented = true
    }

    /// 앱이 백그라운드로 가거나 돌아올 때 열린 터미널에만 전달한다(D6).
    func scenePhaseLeftActive() { connection?.scenePhaseLeftActive() }
    func scenePhaseBecameActive() { connection?.scenePhaseBecameActive() }

    /// 화면이 내려간 뒤 연결을 정리한다.
    func dismissed() {
        connection?.close()
        connection = nil
        initialInput = nil
    }
}

enum HostDisplay {
    /// 위 막대 제목용: DNS 이름이면 첫 마디만, IP 주소나 한 마디짜리 이름은 그대로.
    static func shortName(_ host: String) -> String {
        if host.contains(":") { return host }  // IPv6
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count > 1, let first = labels.first, !first.isEmpty else { return host }
        if labels.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) { return host }  // IPv4
        return String(first)
    }
}

/// 연결 상태를 위 막대의 점·문구로 바꾼 값.
struct TerminalStatus: Equatable {
    let text: String
    let isWarn: Bool

    init(_ state: TerminalConnection.State) {
        switch state {
        case .idle, .connecting:
            text = "연결 중"; isWarn = false
        case .needsTrust:
            text = "연결 중"; isWarn = true
        case .reconnecting:
            text = "다시 연결 중"; isWarn = false
        case .connected:
            text = "연결됨"; isWarn = false
        case .hostKeyChanged:
            text = "접속 중단됨"; isWarn = true
        case .disconnected(let reason):
            // nil(사용자·앱이 멈춤)도 원격이 끊은 것도 `연결 끊김`, 접속 실패는 그 문구를 그대로 보인다.
            text = reason.flatMap { $0 == TerminalConnection.droppedReason ? nil : $0 } ?? TerminalConnection.droppedReason
            isWarn = true
        }
    }
}

struct TerminalScreen: View {
    let connection: TerminalConnection
    var initialInput: String? = nil

    @Environment(TerminalSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var scheme

    @State private var controller = TerminalHostController()
    @State private var keyboardVisible = false
    @State private var showQuick = false
    @State private var showSettings = false
    @State private var typedInitial = false
    @State private var pasteNotice: String?
    @State private var showSessions = false
    /// 데모(-terminalDemo)는 SSH 없이 가짜 세션 목록을 쓴다.
    @State private var demoSessions: TerminalDemoSessionHost? = TerminalDemo.isEnabled ? TerminalDemoSessionHost() : nil

    private let demoState: TerminalConnection.State? =
        TerminalDemo.isEnabled ? TerminalDemo.state(arguments: ProcessInfo.processInfo.arguments) : nil

    private var state: TerminalConnection.State { demoState ?? connection.state }
    private var sessionHost: TerminalSessionHost { demoSessions ?? connection }
    private var sessionName: String { demoSessions?.sessionName ?? connection.sessionName }
    /// 지금 연결이 tmux로 붙었을 때만 세션 칩·메뉴를 보인다(데모는 설정 값).
    private var showsSessions: Bool { demoSessions != nil ? settings.useTmux : connection.usesTmux }

    var body: some View {
        ZStack(alignment: .top) {
            TerminalTheme.background(scheme).ignoresSafeArea()
            VStack(spacing: 0) {
                topBar
                ZStack {
                    TerminalHostView(controller: controller, connection: connection, fontSize: settings.fontSize,
                                     dark: scheme == .dark, onQuickCommands: { showQuick = true },
                                     canPaste: canPaste, onPaste: pasteTapped)
                        .padding(.horizontal, 8)
                        .accessibilityIdentifier("terminal.view")
                    if case .hostKeyChanged(let stored, let presented) = state {
                        HostKeyChangedView(stored: stored, presented: presented, onClose: closeScreen) {
                            connection.trustAndContinue()
                        }
                        .background(TerminalTheme.background(scheme))
                    }
                }
            }
            if let notice = connection.notice {
                noticePill(notice)
                    .padding(.top, 64)
                    .transition(.opacity)
            } else if let pasteNotice {
                noticePill(pasteNotice, muted: true)
                    .padding(.top, 64)
                    .transition(.opacity)
            }
        }
        .animation(.easeInOut(duration: 0.2), value: pasteNotice)
        .overlay(alignment: .bottomTrailing) { floatingButtons }
        .animation(.easeInOut(duration: 0.2), value: connection.notice)
        .sheet(isPresented: trustBinding) {
            if case .needsTrust(let key) = state {
                TerminalTrustSheet(host: settings.effectiveHost, key: key,
                                   onTrust: { connection.trustAndContinue() },
                                   onCancel: { connection.cancelTrust() })
            }
        }
        .sheet(isPresented: $showQuick) {
            QuickCommandsSheet(onRun: { controller.resetTextInput(); connection.type($0, execute: true) },
                               onInsert: {
                                   controller.resetTextInput()
                                   connection.type($0, execute: false, bracketedPaste: controller.isBracketedPasteEnabled)
                               })
        }
        .sheet(isPresented: $showSessions) {
            TerminalSessionsSheet(model: TerminalSessionsModel(host: sessionHost))
        }
        .sheet(isPresented: $showSettings) {
            // 여기서 바꾼 값은 다음 접속부터 적용된다(현재 연결은 그대로).
            NavigationStack {
                TerminalSettingsView(fromTerminal: true)
                    .toolbar {
                        CancelToolbarItem(label: "닫기", identifier: "terminal.settings.close") { showSettings = false }
                    }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            keyboardVisible = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            keyboardVisible = false
        }
        .task {
            connection.onOutput = { [controller] in controller.feed($0) }
            if demoState != nil {
                controller.feed(TerminalDemo.bytes)
                connection.notice = TerminalDemo.notice(arguments: ProcessInfo.processInfo.arguments)
                if TerminalDemo.opensSessions(arguments: ProcessInfo.processInfo.arguments) { showSessions = true }
            } else {
                connection.open()
            }
            try? await Task.sleep(for: .milliseconds(300))
            if !isHostKeyChanged { controller.showKeyboard() }
        }
        .task(id: state) {
            if isHostKeyChanged { controller.hideKeyboard() }
            typeInitialInputIfConnected()
        }
        .task(id: pasteNotice) {
            guard pasteNotice != nil else { return }
            try? await Task.sleep(for: .seconds(2.5))
            if !Task.isCancelled { pasteNotice = nil }
        }
        .task(id: connection.notice) {
            guard connection.notice != nil, !TerminalDemo.isEnabled else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { connection.notice = nil }
        }
        .preferredColorScheme(TerminalDemo.isEnabled ? TerminalDemo.scheme(arguments: ProcessInfo.processInfo.arguments) : nil)
        .onDisappear { connection.close() }
    }

    // MARK: - 위 막대

    private var topBar: some View {
        HStack(spacing: 12) {
            roundButton("xmark", id: "terminal.close", label: "닫기", action: closeScreen)
            Group {
                if showsSessions { sessionChip } else { hostTitle }
            }
            .frame(maxWidth: .infinity)
            moreMenu
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 8)
    }

    /// tmux를 끈 경우: 호스트 이름 아래 상태.
    private var hostTitle: some View {
        VStack(spacing: 2) {
            Text(HostDisplay.shortName(settings.effectiveHost))
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.strong)
                .lineLimit(1)
            statusLine(TerminalStatus(state).text)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("terminal.status")
        }
    }

    /// tmux를 켠 경우: 세션 이름 ▾ 아래 `<호스트> · <상태>`. 누르면 세션 목록.
    private var sessionChip: some View {
        let status = TerminalStatus(state)
        let host = HostDisplay.shortName(settings.effectiveHost)
        return Button { showSessions = true } label: {
            VStack(spacing: 2) {
                HStack(spacing: 4) {
                    Text(sessionName)
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.muted)
                }
                statusLine("\(host) · \(status.text)")
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("세션 목록")
        .accessibilityValue("\(sessionName), \(host) · \(status.text)")
        .accessibilityIdentifier("terminal.status")
    }

    private func statusLine(_ text: String) -> some View {
        let status = TerminalStatus(state)
        return HStack(spacing: 5) {
            Circle().fill(status.isWarn ? Theme.warn : Theme.accent).frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
    }

    private func roundButton(_ symbol: String, id: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            circleIcon(symbol)
        }
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }

    private func circleIcon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 17, weight: .medium))
            .foregroundStyle(Theme.strong)
            .frame(width: 44, height: 44)
            .background(Theme.surface, in: Circle())
            .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
    }

    private var moreMenu: some View {
        @Bindable var settings = settings
        return Menu {
            if showsSessions {
                Button { showSessions = true } label: {
                    Label("세션", systemImage: "square.stack")
                }
                .accessibilityIdentifier("terminal.more.sessions")
            }
            // 키보드를 내린 상태에서도 붙여넣을 수 있게 메뉴에도 둔다(키 막대 📋와 같은 흐름).
            Button(action: pasteTapped) {
                Label("붙여넣기", systemImage: "doc.on.clipboard")
            }
            .disabled(!canPaste)
            .accessibilityIdentifier("terminal.more.paste")
            Menu {
                Picker("글자 크기", selection: $settings.fontSize) {
                    ForEach(Array(TerminalSettings.fontSizeRange), id: \.self) { Text("\($0)pt").tag($0) }
                }
            } label: {
                Label("글자 크기", systemImage: "textformat.size")
            }
            Button {
                controller.selectText()
            } label: {
                Label("텍스트 선택", systemImage: "text.cursor")
            }
            Button { showSettings = true } label: {
                Label("터미널 설정", systemImage: "slider.horizontal.3")
            }
            .accessibilityIdentifier("terminal.more.settings")
            Button { connection.reconnect() } label: {
                Label("다시 연결", systemImage: "arrow.clockwise")
            }
            Button { connection.close() } label: {
                Label("연결 끊기", systemImage: "bolt.slash")
            }
        } label: {
            circleIcon("ellipsis")
        }
        .accessibilityIdentifier("terminal.more")
        .accessibilityLabel("메뉴")
    }

    // MARK: - 알약·버튼

    private func noticePill(_ text: String, muted: Bool = false) -> some View {
        HStack(spacing: 6) {
            if !muted { Image(systemName: "checkmark.circle.fill").foregroundStyle(Theme.accent) }
            Text(text).foregroundStyle(muted ? Theme.muted : Theme.strong)
        }
        .font(.system(size: 14))
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().stroke(Theme.hairline, lineWidth: 1))
        .shadow(color: .black.opacity(0.12), radius: 9, y: 4)
        .accessibilityIdentifier("terminal.notice")
    }

    /// 키보드를 내렸을 때만 오른쪽 아래에 키보드·⚡ 버튼을 둔다(시안 5).
    @ViewBuilder
    private var floatingButtons: some View {
        if !keyboardVisible, !isHostKeyChanged {
            VStack(spacing: 12) {
                floating("bolt.fill", id: "terminal.quick", label: "자주 쓰는 명령", tint: Theme.accent) { showQuick = true }
                floating("keyboard", id: "terminal.keyboard", label: "키보드", tint: Theme.strong) { controller.showKeyboard() }
            }
            .padding(.trailing, 20)
            .padding(.bottom, 34)
        }
    }

    private func floating(_ symbol: String, id: String, label: String, tint: Color,
                          action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 18, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 44, height: 44)
                .background(Theme.surface, in: Circle())
                .overlay(Circle().stroke(Theme.hairline, lineWidth: 1))
        }
        .accessibilityIdentifier(id)
        .accessibilityLabel(label)
    }

    // MARK: - 동작

    private var isHostKeyChanged: Bool {
        if case .hostKeyChanged = state { return true }
        return false
    }

    private var trustBinding: Binding<Bool> {
        Binding(
            get: { if case .needsTrust = state { return true } else { return false } },
            set: { shown in
                // 아래로 밀어 닫으면 `취소`와 같다(연결을 끊는다).
                if !shown, case .needsTrust = connection.state { connection.cancelTrust() }
            })
    }

    private var canPaste: Bool { TerminalPaste.isAvailable(in: state) }

    /// 탭하기 전에는 `hasStrings`만 본다(붙여넣기 허용 안내를 띄우지 않음). 탭하면 `.string`을 읽어 iOS 안내가 뜰 수 있다.
    private func pasteTapped() {
        guard UIPasteboard.general.hasStrings else { pasteNotice = TerminalPaste.emptyNotice; return }
        let plan = TerminalPaste.plan(UIPasteboard.general.string)
        // 묻지 않고 바로 넣는다(사용자 요청). 여러 줄은 셸이 붙여넣기 모드일 때만 그대로, 아니면 첫 줄만(output이 정함).
        if plan == .empty { pasteNotice = TerminalPaste.emptyNotice } else { sendPaste(plan) }
    }

    private func sendPaste(_ plan: TerminalPaste.Plan) {
        let out = TerminalPaste.output(for: plan, bracketed: controller.isBracketedPasteEnabled)
        if !out.bytes.isEmpty {
            controller.resetTextInput()
            connection.send(out.bytes)
        }
        pasteNotice = out.notice
    }

    private func closeScreen() {
        connection.close()
        dismiss()
    }

    private func typeInitialInputIfConnected() {
        guard case .connected = state, !typedInitial, let text = initialInput else { return }
        typedInitial = true
        connection.type(text, execute: false, bracketedPaste: controller.isBracketedPasteEnabled)
    }
}

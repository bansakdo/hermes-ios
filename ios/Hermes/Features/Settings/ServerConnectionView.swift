// 구현 목적: 설정 › 서버 연결 화면과 연결 정보 바꾸기 시트(설정 정리 2026-11-29). 주소는 기본으로 가리고 눈 아이콘으로 잠깐 보인다.
// 토큰 값은 화면에 다시 보이지 않는다. 시트는 저장 전에 후보 주소·토큰으로 연결을 확인하고, 실패하면 저장할지 묻는다.
// 설계: 후보 확인은 저장된 설정을 바꾸지 않는 일회용 APIClient(FixedServerCredentials)로 한다. 판단은 ConnectionEditModel에 둔다.
import SwiftUI

/// 서버 주소 가리기: `scheme://` + 호스트 앞 3글자 + `•••••` + `:포트`(있을 때만). 경로·쿼리는 보이지 않는다.
/// 호스트가 3글자 이하면 호스트 글자를 하나도 보이지 않는다(3글자를 다 보이면 가린 게 아니다). 해석이 안 되면 `•••••`만.
/// IPv6(`[fd7a::1]`)는 대괄호 안에서 3글자를 세고 대괄호 짝을 맞춘다.
enum ServerAddressMask {
    static let dots = "•••••"

    static func masked(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let c = URLComponents(string: trimmed), let scheme = c.scheme, !scheme.isEmpty,
              var host = c.host, !host.isEmpty else { return dots }
        let bracketed = host.hasPrefix("[") && host.hasSuffix("]") && host.count >= 2
        if bracketed { host = String(host.dropFirst().dropLast()) }
        let head = host.count > 3 ? String(host.prefix(3)) : ""
        let shown = bracketed ? "[\(head)\(dots)]" : "\(head)\(dots)"
        return "\(scheme)://\(shown)" + (c.port.map { ":\($0)" } ?? "")
    }

    static func masked(_ url: URL) -> String { masked(url.absoluteString) }
}

/// 서버 연결 화면의 눈 아이콘 상태. 화면을 떠나면 `hide()`로 다시 가린다.
struct ServerAddressReveal: Equatable {
    private(set) var revealed = false

    mutating func toggle() { revealed.toggle() }
    mutating func hide() { revealed = false }

    func text(_ url: URL) -> String {
        if url == AppSettings.noServerURL { return "없음" }
        return revealed ? url.absoluteString : ServerAddressMask.masked(url)
    }
    var iconName: String { revealed ? "eye.slash" : "eye" }
    var accessibilityLabel: String { revealed ? "주소 가리기" : "주소 보기" }
    /// 주소 글의 VoiceOver 이름: 가렸을 때 `•`를 기호로 하나씩 읽지 않게 한다.
    func accessibilityText(_ url: URL) -> String {
        if url == AppSettings.noServerURL { return "없음" }
        return revealed ? url.absoluteString : "가려진 주소"
    }
}

/// 연결 확인: health와 토큰(대화 목록 요청)을 차례로 본다.
enum ConnectionCheck {
    static func run(_ api: HermesAPI) async throws {
        _ = try await api.health()
        _ = try await api.conversations()
    }

    /// 저장하지 않은 후보 값으로만 요청하는 일회용 클라이언트.
    static func candidate(serverURL: URL, token: String, session: URLSession = APIClient.noStoreSession) -> HermesAPI {
        APIClient(settings: FixedServerCredentials(serverURL: serverURL, token: token), session: session)
    }

    static func reason(_ error: Error) -> String {
        switch error as? APIError {
        case .unauthorized: "토큰 불일치"
        case .unreachable: "서버 연결 불가 · Tailscale 켜짐 확인 필요"
        default: "서버 응답 없음"
        }
    }
}

/// 서버 연결 줄의 상태(첫 화면·서버 연결 화면). `rejected`는 서버가 토큰을 거절함(401):
/// 채팅의 `토큰 확인 필요 · 설정으로 이동` 띠로 들어온 사람이 이유를 알 수 있게 따로 보인다.
enum ConnectionStatus: Equatable {
    case connected, disconnected, checking, rejected

    var text: String {
        switch self {
        case .connected: "● 연결됨"
        default: accessibilityText
        }
    }

    /// VoiceOver용: `●`를 기호 이름으로 읽지 않게 뺀다.
    var accessibilityText: String {
        switch self {
        case .connected: "연결됨"
        case .disconnected: "연결 안 됨"
        case .checking: "확인 중"
        case .rejected: "토큰 거절"
        }
    }

    var color: Color {
        switch self {
        case .connected: Theme.live
        case .disconnected, .rejected: Theme.warn
        case .checking: Theme.muted
        }
    }
}

/// 서버 연결 화면의 `연결 확인`(저장된 주소·토큰). 결과가 없으면 채팅 연결(WS) 상태를 따른다.
/// 저장하면 `reset()`으로 세대를 올려, 저장 전에 시작해 늦게 끝난 결과가 새 상태를 덮지 않게 한다.
@Observable @MainActor
final class ServerCheckModel {
    private enum Result: Equatable {
        case ok
        case failed(reason: String, rejected: Bool)
    }

    private(set) var checking = false
    private var result: Result?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private let check: () async throws -> Void

    init(check: @escaping () async throws -> Void) {
        self.check = check
    }

    func status(fallback: ConnectionState) -> ConnectionStatus {
        if checking { return .checking }
        switch result {
        case .ok: return .connected
        case .failed(_, let rejected): return rejected ? .rejected : .disconnected
        case nil: return SettingsPresentation.status(fallback)
        }
    }

    var failureReason: String? {
        if case .failed(let reason, _) = result { return reason }
        return nil
    }

    func run() async {
        generation += 1
        let mine = generation
        checking = true
        result = nil
        let outcome: Result?
        do {
            try await check()
            outcome = .ok
        } catch is CancellationError {
            outcome = nil
        } catch {
            outcome = .failed(reason: ConnectionCheck.reason(error), rejected: error as? APIError == .unauthorized)
        }
        guard mine == generation else { return }  // 그사이 저장했다: 오래된 결과는 버린다.
        checking = false
        result = outcome
    }

    /// 연결 정보를 저장했거나 화면을 떠남: 진행 중·지난 결과를 모두 버린다.
    func reset() {
        generation += 1
        checking = false
        result = nil
    }
}

/// 연결 정보 바꾸기 시트의 판단. 확인하는 동안 저장된 설정은 그대로이고, 다시 누르면 무시한다.
@Observable @MainActor
final class ConnectionEditModel {
    var urlText: String
    var tokenText = ""
    private(set) var checking = false
    /// 주소 형식·키체인 저장 실패(시트 아래 안내 줄).
    private(set) var error: String?
    /// 연결 실패 알림 본문. nil이면 알림이 없다.
    private(set) var failure: String?

    @ObservationIgnored private var pending: (url: URL, token: String)?
    @ObservationIgnored private let currentToken: String
    @ObservationIgnored private let check: (URL, String) async throws -> Void
    @ObservationIgnored private let save: (URL, String) throws -> Void

    init(currentURL: URL, currentToken: String,
         check: @escaping (URL, String) async throws -> Void,
         save: @escaping (URL, String) throws -> Void) {
        urlText = currentURL == AppSettings.noServerURL ? "" : currentURL.absoluteString  // 주소가 없으면 빈 칸에서 입력
        self.currentToken = currentToken
        self.check = check
        self.save = save
    }

    var canConfirm: Bool { !checking }

    /// 확인에 성공해 저장했으면 true(시트를 닫는다). 실패하면 `failure`에 이유가 있고 아무것도 저장하지 않는다.
    func confirm() async -> Bool {
        guard !checking else { return false }
        error = nil
        failure = nil
        pending = nil
        guard let url = AppSettings.validatedServerURL(urlText) else {
            error = "http:// 또는 https://로 시작하는 주소 필요"
            return false
        }
        let typed = AppSettings.sanitizedToken(tokenText)
        let token = typed.isEmpty ? currentToken : typed
        checking = true
        defer { checking = false }
        do {
            try await check(url, token)
        } catch {
            // 시트를 닫아 취소된 확인은 묻지도 저장하지도 않는다.
            if Task.isCancelled || error is CancellationError { return false }
            pending = (url, token)
            failure = ConnectionCheck.reason(error)
            return false
        }
        if Task.isCancelled { return false }
        return store(url, token)
    }

    /// 실패 알림의 `그래도 저장`. 저장했으면 true.
    func saveAnyway() -> Bool {
        guard let pending else { return false }
        self.pending = nil
        failure = nil
        return store(pending.url, pending.token)
    }

    /// 실패 알림의 `취소`: 입력은 그대로 두고 아무것도 저장하지 않는다.
    func dismissFailure() {
        pending = nil
        failure = nil
    }

    private func store(_ url: URL, _ token: String) -> Bool {
        do {
            try save(url, token)
            return true
        } catch {
            self.error = "토큰 저장 실패"
            return false
        }
    }
}

struct ServerConnectionView: View {
    let api: HermesAPI
    @Environment(AppSettings.self) private var settings
    @Environment(ChatStore.self) private var store
    @Environment(\.scenePhase) private var scenePhase
    @State private var reveal = ServerAddressReveal()
    @State private var checker: ServerCheckModel
    @State private var editing = false

    init(api: HermesAPI) {
        self.api = api
        _checker = State(initialValue: ServerCheckModel(check: { try await ConnectionCheck.run(api) }))
    }

    private var status: ConnectionStatus { checker.status(fallback: store.connection) }

    var body: some View {
        Form {
            Section {
                HStack {
                    Text("상태").foregroundStyle(Theme.strong)
                    Spacer()
                    Text(status.text).foregroundStyle(status.color)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("상태, \(status.accessibilityText)")
                .accessibilityIdentifier("serverConnection.status")
                Button {
                    Task { await checker.run() }
                } label: {
                    HStack {
                        Text("연결 확인")
                        Spacer()
                        if checker.checking { ProgressView() }
                    }
                }
                .disabled(checker.checking)
                .accessibilityIdentifier("serverConnection.check")
            } footer: {
                if let reason = checker.failureReason {
                    Text(reason).foregroundStyle(Theme.warn)
                }
            }
            .listRowBackground(Theme.surface)

            Section {
                HStack(spacing: 8) {
                    Text("서버 주소").foregroundStyle(Theme.strong)
                    Spacer(minLength: 8)
                    Text(reveal.text(settings.serverURL))
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(reveal.revealed ? 3 : 1)
                        .multilineTextAlignment(.trailing)
                        .textSelection(.enabled)
                        .accessibilityLabel(reveal.accessibilityText(settings.serverURL))
                        .accessibilityIdentifier("serverConnection.address")
                    Button {
                        reveal.toggle()
                    } label: {
                        Image(systemName: reveal.iconName)
                            .foregroundStyle(Theme.muted)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(reveal.accessibilityLabel)
                    .accessibilityIdentifier("serverConnection.reveal")
                }
                HStack {
                    Text("토큰").foregroundStyle(Theme.strong)
                    Spacer()
                    Text(SettingsPresentation.tokenText(settings.token)).foregroundStyle(Theme.muted)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("serverConnection.token")
                Button("연결 정보 바꾸기") { editing = true }
                    .accessibilityIdentifier("serverConnection.change")
            } header: {
                Text("연결 정보")
            } footer: {
                Text("토큰은 키체인에만 저장, 화면에 다시 보이지 않음. 주소는 눈 아이콘으로 잠깐 보기.")
            }
            .listRowBackground(Theme.surface)
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("서버 연결")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            reveal.hide()
            checker.reset()
        }
        // 앱 전환기 스냅숏에 전체 주소가 남지 않게 한다.
        .onChange(of: scenePhase) { _, phase in if phase != .active { reveal.hide() } }
        .sheet(isPresented: $editing) { editSheet }
    }

    private var editSheet: some View {
        let settings = settings
        let store = store
        return ConnectionEditSheet(
            currentURL: settings.serverURL, currentToken: settings.token,
            check: { url, token in try await ConnectionCheck.run(ConnectionCheck.candidate(serverURL: url, token: token)) },
            save: { url, token in
                let changed = url != settings.serverURL || AppSettings.sanitizedToken(token) != settings.token
                try settings.save(serverURL: url, token: token)
                if changed { Task { await store.reconnect() } }
            },
            onSaved: { checker.reset() })
    }
}

/// 연결 정보 바꾸기 시트: ✕ / 제목 / ✓. 확인하는 동안 ✓는 진행 표시다.
struct ConnectionEditSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: ConnectionEditModel
    @State private var confirmTask: Task<Void, Never>?
    private let onSaved: () -> Void

    init(currentURL: URL, currentToken: String,
         check: @escaping (URL, String) async throws -> Void,
         save: @escaping (URL, String) throws -> Void,
         onSaved: @escaping () -> Void) {
        _model = State(initialValue: ConnectionEditModel(currentURL: currentURL, currentToken: currentToken, check: check, save: save))
        self.onSaved = onSaved
    }

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            Form {
                Section("서버 주소") {
                    TextField("서버 주소", text: $model.urlText)
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.strong)
                        .disabled(model.checking)  // 확인은 ✓를 누른 순간의 값으로 한다.
                        .accessibilityIdentifier("connectionEdit.url")
                }
                .listRowBackground(Theme.surface)
                Section {
                    SecureField("비워 두면 지금 토큰 그대로", text: $model.tokenText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .foregroundStyle(Theme.strong)
                        .disabled(model.checking)
                        .accessibilityIdentifier("connectionEdit.token")
                } header: {
                    Text("새 토큰")
                } footer: {
                    if let error = model.error {
                        Text(error).foregroundStyle(Theme.warn)
                    } else {
                        Text("저장 전에 연결을 확인하고, 실패하면 저장하지 않음.")
                    }
                }
                .listRowBackground(Theme.surface)
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .navigationTitle("연결 정보 바꾸기")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(identifier: "connectionEdit.cancel") {
                    confirmTask?.cancel()
                    dismiss()
                }
                ToolbarItem(placement: .confirmationAction) {
                    if model.checking {
                        ProgressView().controlSize(.small).accessibilityIdentifier("connectionEdit.save")
                    } else {
                        ConfirmToolbarButton { confirm() }
                            .accessibilityIdentifier("connectionEdit.save")
                    }
                }
            }
            .alert("연결 실패", isPresented: Binding(get: { model.failure != nil }, set: { _ in })) {
                Button("그래도 저장") { if model.saveAnyway() { finish() } }
                Button("취소", role: .cancel) { model.dismissFailure() }
            } message: {
                Text(model.failure ?? "")
            }
        }
        .interactiveDismissDisabled(model.checking)
        .onDisappear { confirmTask?.cancel() }
    }

    private func confirm() {
        guard model.canConfirm, confirmTask == nil else { return }
        confirmTask = Task {
            let saved = await model.confirm()
            confirmTask = nil
            if saved { finish() }
        }
    }

    private func finish() {
        onSaved()
        dismiss()
    }
}

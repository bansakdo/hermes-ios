// 구현 목적: 세션 목록 시트(설계 2026-11-30, 시안 Sessions). 맥의 tmux 세션을 보고, 옮겨 가고, 만들고, 이름을 바꾸고, 끝낸다.
// 설계: 시트 상태는 `TerminalSessionsModel`이 갖고, tmux 명령은 `TerminalSessionHost`(실제로는 `TerminalConnection`의 별도 exec 채널)로 보낸다.
// 이동은 연결을 끊지 않는 `switch-client`를 먼저 하고, 안 되면 다시 접속해 `new-session -A`로 붙는다.
import SwiftUI

/// 세션 시트가 쓰는 연결 쪽 기능. 테스트·데모는 가짜를 끼운다.
@MainActor
protocol TerminalSessionHost: AnyObject {
    var sessionName: String { get }
    var sessionID: String? { get }
    /// 지금 세션을 만든 시각(ID와 함께 같은 세션인지 확인). 모르면 nil.
    var sessionCreated: Int? { get }
    /// exec 채널을 쓸 수 있는 상태(연결됨).
    var isConnected: Bool { get }
    func runTmux(_ command: String) async throws -> SSHExecResult
    /// 연결을 끊지 않고 옮긴다(ID를 알면 ID로). 안 되면 false.
    func switchInPlace(to name: String, id: String?) async -> Bool
    /// 다시 접속해 `name`에 붙는다. 사용자가 연결을 끊었거나 화면을 닫았으면 아무것도 하지 않는다.
    func reattach(to name: String)
    func noteCurrentSession(_ session: TmuxSession)
    func currentSessionRenamed(to name: String)
}

extension TerminalConnection: TerminalSessionHost {}

@MainActor
@Observable
final class TerminalSessionsModel {
    enum Phase: Equatable { case loading, loaded, failed }
    /// 동작 뒤 시트를 닫을지.
    enum Outcome: Equatable { case stay, dismiss }

    static let loadFailedText = "세션 목록을 불러오지 못함"

    private(set) var phase: Phase = .loading
    private(set) var sessions: [TmuxSession] = []
    /// 이동·만들기·이름 바꾸기·끝내기가 도는 중.
    private(set) var busy = false
    /// 동작 중인 줄(진행 표시를 그 줄에 보임). 만들기는 nil.
    private(set) var busyName: String?
    /// 만들기·이름 바꾸기·끝내기·이동 실패 문구(명사형).
    private(set) var actionError: String?
    /// 시트가 아직 떠 있는가. 닫힌 뒤 늦게 끝난 동작은 시트를 닫지 않는다(다시 연 시트를 닫지 않게).
    var isActive = true

    @ObservationIgnored private let host: TerminalSessionHost
    @ObservationIgnored private let now: () -> Date
    /// 목록 읽기 세대. 겹쳐 돈 읽기 중 늦게 온 오래된 결과는 버린다.
    @ObservationIgnored private var loadGeneration = 0

    init(host: TerminalSessionHost, now: @escaping () -> Date = Date.init) {
        self.host = host
        self.now = now
    }

    var current: String { host.sessionName }
    /// 지금 세션을 맨 위에(서버에 없어도 한 줄), 나머지는 최근 순.
    var rows: [TmuxSession] { TmuxSessionList.rows(sessions, current: current, now: now()) }
    var names: [String] { rows.map(\.name) }
    var defaultNewName: String { TmuxSessionName.defaultNewName(existing: names) }

    func detail(_ session: TmuxSession) -> String {
        TmuxSessionText.detail(session, isCurrent: session.name == current, now: now())
    }

    /// 서버에 없는 지금 세션을 대신 보인 줄(ID 없음)은 끝낼 수 없다.
    func canKill(_ session: TmuxSession) -> Bool { !session.id.isEmpty }

    func validateNew(_ raw: String) -> TmuxSessionName.Validation {
        TmuxSessionName.validate(raw, existing: names)
    }

    func validateRename(_ raw: String, from old: String) -> TmuxSessionName.Validation {
        TmuxSessionName.validate(raw, existing: names, renaming: old)
    }

    /// 처음·다시 시도 때만 `불러오는 중`을 보이고, 동작 뒤 다시 읽을 때는 목록을 그대로 둔다.
    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        if sessions.isEmpty || phase == .failed { phase = .loading }
        let parsed: Result<[TmuxSession], TmuxSessionListError>
        do {
            parsed = TmuxSessionList.parse(try await host.runTmux(TmuxCommand.list))
        } catch {
            parsed = .failure(.commandFailed)
        }
        guard generation == loadGeneration else { return }
        switch parsed {
        case .success(let list):
            sessions = list
            if let mine = TmuxSessionList.resolveCurrent(name: host.sessionName, id: host.sessionID,
                                                             created: host.sessionCreated, in: list) {
                host.noteCurrentSession(mine)
            }
            phase = .loaded
        case .failure:
            phase = .failed
        }
    }

    /// 누른 세션으로 옮긴다. 지금 세션이면 닫기만 한다.
    func select(_ name: String) async -> Outcome {
        guard !busy else { return .stay }
        guard name != current else { return .dismiss }
        begin(name)
        defer { end() }
        return await move(to: name) ? .dismiss : .stay
    }

    func create(_ raw: String) async -> Outcome {
        guard !busy, case .valid(let name) = validateNew(raw) else { return .stay }
        begin(nil)
        defer { end() }
        guard await succeeded(TmuxCommand.create(name)) else {
            actionError = "세션 만들기 실패"
            return .stay
        }
        return await move(to: name) ? .dismiss : .stay
    }

    func rename(_ old: String, to raw: String) async {
        // 원문을 그대로 두고 저장하면(맥에서 만든 `a.b` 등) 정리된 이름으로 바꾸지 않는다.
        guard !busy, raw.trimmingCharacters(in: .whitespaces) != old,
              case .valid(let name) = validateRename(raw, from: old), name != old else { return }
        begin(old)
        defer { end() }
        guard await succeeded(TmuxCommand.rename(old, id: id(of: old), to: name)) else {
            actionError = "이름 바꾸기 실패"
            return
        }
        if old == current { host.currentSessionRenamed(to: name) }
        await load()
    }

    /// 다른 세션은 끝내고 목록을 다시 읽는다. 지금 세션이면 먼저 옮겨 간 뒤 끝낸다
    /// (남은 것 중 가장 최근 세션, 없으면 `hermes`). 제자리 이동이 안 되면 끝내고 다시 접속한다.
    /// 끝내지 못했으면 `세션 끝내기 실패`를 보이고 시트에 머문다(다시 접속하지 않음).
    func kill(_ name: String) async -> Outcome {
        guard !busy else { return .stay }
        guard let id = id(of: name) else { return .stay }   // 서버에 없는 줄
        begin(name)
        defer { end() }
        guard name == current else {
            if !(await succeeded(TmuxCommand.kill(name, id: id))) { actionError = "세션 끝내기 실패" }
            await load()
            return .stay
        }
        let next = TmuxSessionChoice.next(afterKilling: name, in: sessions)
        var target = next ?? TmuxSessionName.fallback
        if target != name {
            if next == nil, !(await succeeded(TmuxCommand.ensure(target))) {
                actionError = "세션 끝내기 실패"
                return .stay
            }
            if await host.switchInPlace(to: target, id: next.flatMap { self.id(of: $0) }) {
                if !(await succeeded(TmuxCommand.kill(name, id: id))) { actionError = "세션 끝내기 실패" }
                await load()
                return .stay
            }
        }
        // 이 연결의 클라이언트가 붙은 세션을 끝내면 연결이 끊기므로, 끝낸 뒤 새로 붙는다(`hermes`면 새로 만들어짐).
        guard await killDroppingClient(name, id: id) else {
            actionError = "세션 끝내기 실패"
            await load()
            return .stay
        }
        if !TmuxSessionName.canReattach(target) { target = TmuxSessionName.fallback }
        host.reattach(to: target)
        return .dismiss
    }

    // MARK: - 내부

    private func begin(_ name: String?) {
        busy = true
        busyName = name
        actionError = nil
    }

    private func end() {
        busy = false
        busyName = nil
    }

    private func id(of name: String) -> String? {
        sessions.first { $0.name == name }?.id
    }

    /// 제자리 이동, 안 되면 다시 접속. 다시 접속으로 붙을 수 없는 이름이면 실패 문구를 보이고 false.
    private func move(to name: String) async -> Bool {
        if await host.switchInPlace(to: name, id: id(of: name)) { return true }
        guard TmuxSessionName.canReattach(name) else {
            actionError = "세션 이동 실패"
            return false
        }
        host.reattach(to: name)
        return true
    }

    private func succeeded(_ command: String) async -> Bool {
        (try? await host.runTmux(command))?.succeeded == true
    }

    /// 지금 클라이언트가 붙은 세션을 끝낸다. 성공했거나, 끝나면서 클라이언트·연결이 떨어져 결과 없이 닫혔으면 true.
    /// 처음부터 연결이 없거나, tmux가 실패 코드를 돌려줬거나, 시간 초과면 false.
    private func killDroppingClient(_ name: String, id: String) async -> Bool {
        guard host.isConnected else { return false }
        do {
            let result = try await host.runTmux(TmuxCommand.kill(name, id: id))
            return result.succeeded || result.exitStatus == nil
        } catch let error as SSHTransportError {
            return error == .closed
        } catch {
            return false
        }
    }
}

/// 시안 Sessions: 반 높이 시트. ✕ / 세션 / ＋, 줄을 누르면 이동, 길게 누르면 이름 바꾸기, 밀면 끝내기(확인 후).
struct TerminalSessionsSheet: View {
    @State var model: TerminalSessionsModel
    @Environment(\.dismiss) private var dismiss

    @State private var showNew = false
    @State private var newName = ""
    @State private var renaming: String?
    @State private var renameText = ""
    @State private var confirmKill: String?

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("세션")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    CancelToolbarItem(label: "닫기", identifier: "terminal.sessions.close") { dismiss() }
                    ToolbarItem(placement: .primaryAction) {
                        if model.busy, model.busyName == nil {
                            // 만들기 중: ＋ 자리에 진행 표시.
                            ProgressView()
                                .accessibilityLabel("만드는 중")
                                .accessibilityIdentifier("terminal.sessions.progress")
                        } else {
                            Button {
                                newName = model.defaultNewName
                                showNew = true
                            } label: {
                                Image(systemName: "plus").foregroundStyle(Theme.accent)
                            }
                            .disabled(model.phase != .loaded || model.busy)
                            .accessibilityLabel("새 세션")
                            .accessibilityIdentifier("terminal.sessions.new")
                        }
                    }
                }
                .background(Theme.surface)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(40)
        .accessibilityIdentifier("terminal.sessions.sheet")
        .task { await model.load() }
        .onDisappear { model.isActive = false }
        .alert("새 세션", isPresented: $showNew) {
            TextField("세션 이름", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("만들기") { submitNew() }
                .disabled(model.validateNew(newName).message != nil)
            Button("취소", role: .cancel) {}
        } message: {
            if let message = model.validateNew(newName).message { Text(message) }
        }
        .alert("이름 바꾸기", isPresented: renameBinding) {
            TextField("세션 이름", text: $renameText)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("저장") { submitRename() }
                .disabled(renameValidation.message != nil)
            Button("취소", role: .cancel) { renaming = nil }
        } message: {
            if let message = renameValidation.message { Text(message) }
        }
        .alert("세션 끝내기", isPresented: killBinding, presenting: confirmKill) { name in
            Button("끝내기", role: .destructive) {
                Task { finish(await model.kill(name)) }
            }
            Button("취소", role: .cancel) {}
        } message: { name in
            Text("\(name) 세션과 그 안의 창을 모두 닫음")
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.phase {
        case .loading:
            VStack(spacing: 10) {
                ProgressView()
                Text("불러오는 중").font(.system(size: 14)).foregroundStyle(Theme.muted)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("terminal.sessions.loading")
        case .failed:
            VStack(spacing: 14) {
                Text(TerminalSessionsModel.loadFailedText)
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.warn)
                    .multilineTextAlignment(.center)
                Button("다시 시도") { Task { await model.load() } }
                    .buttonStyle(FilledButtonStyle(kind: .outline))
                    .frame(maxWidth: 220)
                    .accessibilityIdentifier("terminal.sessions.retry")
            }
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .accessibilityIdentifier("terminal.sessions.failed")
        case .loaded:
            List {
                Section {
                    ForEach(model.rows) { session in
                        row(session)
                            .listRowBackground(session.name == model.current ? Theme.accent.opacity(0.08) : Theme.bg)
                            .listRowSeparatorTint(Theme.hairline)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                // 서버에 없는 지금 세션을 대신 보인 줄은 끝낼 수 없다.
                                if model.canKill(session) {
                                    Button { confirmKill = session.name } label: {
                                        Label("끝내기", systemImage: "xmark.circle")
                                    }
                                    .tint(Theme.destructive)
                                }
                            }
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 6) {
                        if let error = model.actionError {
                            Text(error).foregroundStyle(Theme.warn).accessibilityIdentifier("terminal.sessions.error")
                        }
                        Text("누르면 그 세션으로 이동. 길게 누르면 이름 바꾸기. 밀어서 끝내기(확인 후). 맥에서 만든 tmux 세션도 함께 보임.")
                            .foregroundStyle(Theme.muted)
                    }
                    .font(.system(size: 12))
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .disabled(model.busy)
        }
    }

    private func row(_ session: TmuxSession) -> some View {
        let isCurrent = session.name == model.current
        return HStack(spacing: 12) {
            Circle()
                .fill(isCurrent ? Theme.accent : .clear)
                .frame(width: 8, height: 8)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(session.name)
                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                Text(model.detail(session))
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if model.busyName == session.name {
                ProgressView()
                    .accessibilityLabel("진행 중")
                    .accessibilityIdentifier("terminal.sessions.row.progress")
            } else if isCurrent {
                Image(systemName: "checkmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .onTapGesture { Task { finish(await model.select(session.name)) } }
        .onLongPressGesture { startRename(session.name) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAddTraits(isCurrent ? .isSelected : [])
        .accessibilityIdentifier("terminal.sessions.row.\(session.name)")
        .accessibilityAction(named: "이름 바꾸기") { startRename(session.name) }
        .accessibilityAction(named: "끝내기") { if model.canKill(session) { confirmKill = session.name } }
    }

    /// 동작이 끝나 닫아야 하면 닫는다. 그새 이 시트가 닫혔으면(다시 연 시트일 수 있음) 건드리지 않는다.
    private func finish(_ outcome: TerminalSessionsModel.Outcome) {
        if outcome == .dismiss, model.isActive { dismiss() }
    }

    // MARK: - 알림창

    private var renameValidation: TmuxSessionName.Validation {
        guard let renaming else { return .empty }
        return model.validateRename(renameText, from: renaming)
    }

    private var renameBinding: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var killBinding: Binding<Bool> {
        Binding(get: { confirmKill != nil }, set: { if !$0 { confirmKill = nil } })
    }

    private func startRename(_ name: String) {
        renameText = name
        renaming = name
    }

    private func submitNew() {
        let raw = newName
        // 알림창은 누르면 닫히므로, 저장할 수 없는 이름이면 문구와 함께 다시 띄운다.
        guard model.validateNew(raw).message == nil else {
            Task { @MainActor in showNew = true }
            return
        }
        Task { finish(await model.create(raw)) }
    }

    private func submitRename() {
        guard let old = renaming else { return }
        let raw = renameText
        guard model.validateRename(raw, from: old).message == nil else {
            Task { @MainActor in renaming = old }
            return
        }
        renaming = nil
        Task { await model.rename(old, to: raw) }
    }
}

/// D12 데모: SSH 없이 세션 시트를 띄우는 가짜 연결(스크린샷용). 목록은 시안의 네 줄이다.
@MainActor
@Observable
final class TerminalDemoSessionHost: TerminalSessionHost {
    private(set) var sessionName = TmuxSessionName.fallback
    private(set) var sessionID: String?
    var sessionCreated: Int? { nil }
    @ObservationIgnored private let started = Date()

    func runTmux(_ command: String) async throws -> SSHExecResult {
        guard command == TmuxCommand.list else { return SSHExecResult(stdout: "", stderr: "", exitStatus: 0) }
        let t = started.timeIntervalSince1970
        let lines = [
            ("$0", "hermes", 2, t - 20, 1),
            ("$1", "build", 1, t - 180, 0),
            ("$2", "logs", 1, t - 86_400, 1),
            ("$3", "notes", 3, t - 2 * 86_400, 0),
        ].map { "\($0.0)\t\($0.1)\t\($0.2)\t\(Int($0.3))\t\($0.4)" }
        return SSHExecResult(stdout: lines.joined(separator: "\n") + "\n", stderr: "", exitStatus: 0)
    }

    var isConnected: Bool { true }

    func switchInPlace(to name: String, id: String?) async -> Bool {
        sessionName = name
        sessionID = id
        return true
    }

    func reattach(to name: String) { sessionName = name }
    func noteCurrentSession(_ session: TmuxSession) { sessionName = session.name; sessionID = session.id }
    func currentSessionRenamed(to name: String) { sessionName = name }
}

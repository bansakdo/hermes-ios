// 구현 목적: MCP 서버 추가(시안 AddMcp). ✕ `MCP 서버 추가` ✓, 세그먼트 주소형/명령형.
// 흐름: 주소형 ✓ → 바로 저장. 명령형 ✓ → ConfirmCommandSheet → 저장. 저장 결과는 부모가 받아 상세로 이동한다.
// 비밀(토큰·env 값)은 SecureField로만 받고 화면에 다시 보이지 않는다.
import SwiftUI

struct AddMcpView: View {
    let api: ToolConnectionsAPI
    let profile: String
    let profileLabel: String
    let onCancel: () -> Void
    /// (보낸 이름, 결과). 결과의 server는 서버가 상세를 못 읽으면 nil이라 이름을 따로 넘긴다.
    let onCreated: (String, McpCreateResult) -> Void

    @State private var form = AddMcpForm()
    @State private var confirming = false
    @State private var saving = false
    @State private var failure: String?
    @State private var showValidation = false

    static let stdioNote = "저장하면 꺼진 상태로 추가 후 연결 시험. 시험이 통과하면 켜기 가능."

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Picker("종류", selection: $form.transport) {
                    Text("주소형").tag(McpTransport.http)
                    Text("명령형").tag(McpTransport.stdio)
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("tools.addMcp.transport")

                VStack(spacing: 0) {
                    field("이름") {
                        TextField("my-server", text: $form.name)
                            .accessibilityIdentifier("tools.addMcp.name")
                    }
                    if form.transport == .http { httpFields } else { stdioFields }
                }
                .themeCard()

                if form.transport == .stdio {
                    Text(Self.stdioNote)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                }
                if let message = failure ?? (showValidation ? form.validationError : nil) {
                    Label(message, systemImage: "exclamationmark.circle")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.warn)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("tools.addMcp.error")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .navigationTitle("MCP 서버 추가")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            CancelToolbarItem(identifier: "tools.addMcp.cancel", disabled: saving) { onCancel() }
            ConfirmToolbarItem(identifier: "tools.addMcp.save", disabled: saving) { submit() }
        }
        .overlay { if saving { ProgressView().controlSize(.large) } }
        .interactiveDismissDisabled(saving)
        .onChange(of: form) { failure = nil }
        .sheet(isPresented: $confirming) {
            ConfirmCommandSheet(commandLine: form.commandLine, envKeys: form.envKeys, profileLabel: profileLabel) {
                confirming = false
                Task { await save() }
            }
        }
    }

    // MARK: 입력 칸

    @ViewBuilder private var httpFields: some View {
        divider
        field("주소") {
            TextField("https://", text: $form.url)
                .keyboardType(.URL)
                .accessibilityIdentifier("tools.addMcp.url")
        }
        divider
        field("토큰 (선택)") {
            SecureField("Bearer 토큰", text: $form.token)
                .accessibilityIdentifier("tools.addMcp.token")
        }
    }

    @ViewBuilder private var stdioFields: some View {
        divider
        field("명령") {
            TextField("npx", text: $form.command)
                .font(.system(size: 16, design: .monospaced))
                .accessibilityIdentifier("tools.addMcp.command")
        }
        divider
        field("인자 (한 줄에 하나)") {
            TextField("-y", text: $form.argsText, axis: .vertical)
                .lineLimit(3...8)
                .font(.system(size: 15, design: .monospaced))
                .accessibilityIdentifier("tools.addMcp.args")
        }
        divider
        VStack(alignment: .leading, spacing: 8) {
            Text("환경 변수")
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
            ForEach($form.envRows) { $row in
                HStack(spacing: 8) {
                    TextField("KEY", text: $row.key)
                        .font(.system(size: 15, design: .monospaced))
                        .frame(maxWidth: 130)
                    Text("=").foregroundStyle(Theme.muted)
                    SecureField("값", text: $row.value)
                    Button {
                        form.envRows.removeAll { $0.id == row.id }
                    } label: {
                        Image(systemName: "minus.circle").foregroundStyle(Theme.muted)
                    }
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("변수 빼기")
                }
            }
            Button("＋ 변수 추가") { form.envRows.append(AddMcpForm.EnvRow()) }
                .font(.system(size: 14))
                .foregroundStyle(Theme.accent)
                .frame(minHeight: 44)
                .disabled(form.envRows.count >= AddMcpForm.maxEnv)
                .accessibilityIdentifier("tools.addMcp.addEnv")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var divider: some View { Divider().overlay(Theme.hairline).padding(.leading, 14) }

    private func field<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
            content()
                .font(.system(size: 16))
                .foregroundStyle(Theme.strong)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 저장

    private func submit() {
        failure = nil
        guard form.validationError == nil else {
            showValidation = true
            return
        }
        if form.transport == .stdio {
            confirming = true
        } else {
            Task { await save() }
        }
    }

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        do {
            let request = form.request()
            let result = try await api.addMcpServer(profile: profile, request)
            onCreated(request.name, result)
        } catch APIError.toolConflict(let code) where code == "exists" || code == "plugin_owned" {
            failure = "저장 실패 · 같은 이름 있음"
        } catch APIError.badRequest {
            // 서버 사유는 영문 코드·검증 원문이라 그대로 보이지 않는다.
            failure = "저장 실패 · 입력 확인 필요"
        } catch {
            failure = "저장 실패"
        }
    }
}

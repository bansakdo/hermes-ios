// 구현 목적: MCP 서버 상세(시안 McpDetail). 상태 줄 + 켜기 스위치(라벨 숨김), 주소·명령·인증, 도구 고르기, 연결 시험, 삭제.
// 설계: 상태는 McpDetailModel이 서버 응답으로만 바꾼다(실패하면 스위치·체크가 되돌아감).
// 토큰·env 값은 서버가 보내지 않는다 — 토큰은 `••••••••`, env는 이름만. 빨강은 삭제 버튼뿐.
import SwiftUI

struct McpDetailView: View {
    let onChange: (McpSummary) -> Void
    let onDelete: () -> Void
    @State private var model: McpDetailModel
    @State private var showAllTools = false
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    /// 처음 보일 도구 행 수(나머지는 `외 N개`로 접는다).
    static let collapsedToolCount = 5

    init(api: ToolConnectionsAPI, profile: String, name: String, initialTest: McpTestResult? = nil,
         onChange: @escaping (McpSummary) -> Void, onDelete: @escaping () -> Void) {
        self.onChange = onChange
        self.onDelete = onDelete
        _model = State(initialValue: McpDetailModel(api: api, profile: profile, name: name, initialTest: initialTest))
    }

    var body: some View {
        Group {
            if let detail = model.detail {
                content(detail)
            } else if model.loadFailed {
                ContentUnavailableView {
                    Label("불러오기 실패", systemImage: "wifi.exclamationmark")
                } actions: {
                    Button("다시 불러오기") { Task { await model.load() } }
                        .buttonStyle(SecondaryCapsuleButtonStyle())
                }
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .navigationTitle(model.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await model.load() }
        .onChange(of: model.summary) { _, summary in
            if let summary { onChange(summary) }
        }
        .confirmationDialog("\(model.name) 삭제", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                Task {
                    if await model.delete() {
                        onDelete()
                        dismiss()
                    }
                }
            }
        }
    }

    private func content(_ d: McpDetail) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard(d)
                if let notice = model.notice { noticeLine(notice) }
                toolsSection
                Button {
                    Task { await model.runTest() }
                } label: {
                    Text("연결 시험").frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .disabled(model.busy)
                .accessibilityIdentifier("tools.mcpDetail.test")
                if model.canDelete {
                    Button {
                        confirmDelete = true
                    } label: {
                        Text("삭제").frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .foregroundStyle(Theme.destructive)
                    .disabled(model.busy)
                    .accessibilityIdentifier("tools.mcpDetail.delete")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .refreshable { await model.load() }
    }

    // MARK: 머리 카드

    private func headerCard(_ d: McpDetail) -> some View {
        let summary = model.summary
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                if let summary, let dot = ToolPresentation.dot(summary) {
                    Circle().fill(dot.color).frame(width: 10, height: 10).accessibilityHidden(true)
                }
                Text(summary.map(ToolPresentation.statusLine) ?? "")
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.strong)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // 라벨은 숨긴다: 옆 상태 줄(`꺼짐` 등)과 엇갈려 보이지 않게. 보이스오버에는 `켜기`로 읽힌다.
                Toggle("켜기", isOn: Binding(get: { model.pendingEnabled ?? d.enabled },
                                             set: { on in Task { await model.setEnabled(on) } }))
                    .labelsHidden()
                    .fixedSize()
                    .tint(Theme.connected)
                    .disabled(model.busy)
                    .accessibilityIdentifier("tools.mcpDetail.enabled")
            }
            VStack(alignment: .leading, spacing: 2) {
                ForEach(infoLines(d), id: \.self) { Text($0) }
            }
            .font(.system(size: 13))
            .foregroundStyle(Theme.muted)
            .textSelection(.enabled)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
    }

    private func infoLines(_ d: McpDetail) -> [String] {
        var lines: [String] = []
        if d.transport == .http {
            lines.append("주소형 · \(d.url ?? "")")
        } else {
            lines.append("명령형 · \(AddMcpForm.commandLine(command: d.command ?? "", args: d.args))")
            if !d.envKeys.isEmpty { lines.append("환경 변수 · \(d.envKeys.joined(separator: ", "))") }
        }
        switch d.auth {
        case "bearer": lines.append("인증 · 토큰 ••••••••")
        case "oauth" where d.status == .needsLogin: lines.append("맥에서 로그인 필요")
        default: break
        }
        if d.source == "plugin" { lines.append("\(d.plugin ?? "플러그인")이 추가") }
        return lines
    }

    private func noticeLine(_ notice: String) -> some View {
        let good = notice == "연결 시험 통과"
        return VStack(alignment: .leading, spacing: 2) {
            Label(notice, systemImage: good ? "checkmark.circle" : "exclamationmark.circle")
                .foregroundStyle(good ? Theme.connected : Theme.warn)
            if let error = model.testResult?.error, notice == "연결 실패", !error.isEmpty {
                Text(error).foregroundStyle(Theme.muted).lineLimit(3)
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 4)
        .accessibilityIdentifier("tools.mcpDetail.notice")
    }

    // MARK: 도구

    @ViewBuilder private var toolsSection: some View {
        let tools = model.tools
        HStack(alignment: .firstTextBaseline) {
            Text("도구 · 켠 것만 Hermes가 사용")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
            Spacer()
            if !tools.isEmpty {
                Button("모두 선택") { Task { await model.selectAll() } }
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
                    .disabled(model.busy || model.included.count == tools.count)
                    .accessibilityIdentifier("tools.mcpDetail.selectAll")
            }
        }
        .padding(.horizontal, 4)
        if tools.isEmpty {
            Text("연결되면 도구 목록 표시")
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity, minHeight: 52)
                .themeCard()
        } else {
            let visible = showAllTools ? tools : Array(tools.prefix(Self.collapsedToolCount))
            VStack(spacing: 0) {
                ForEach(Array(visible.enumerated()), id: \.element.name) { index, tool in
                    if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 14) }
                    toolRow(tool)
                }
                if tools.count > visible.count {
                    Divider().overlay(Theme.hairline).padding(.leading, 14)
                    Button {
                        showAllTools = true
                    } label: {
                        Text("외 \(tools.count - visible.count)개")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, 14)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tools.mcpDetail.more")
                }
            }
            .themeCard()
        }
    }

    private func toolRow(_ tool: McpTool) -> some View {
        let on = model.included.contains(tool.name)
        return Button {
            Task { await model.toggleTool(tool.name) }
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(tool.name)
                        .font(.system(size: 15, design: .monospaced))
                        .foregroundStyle(on ? Theme.strong : Theme.muted)
                    if !tool.description.isEmpty {
                        Text(tool.description)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(2)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: on ? "checkmark" : "circle")
                    .font(.system(size: 16, weight: on ? .semibold : .regular))
                    .foregroundStyle(on ? Theme.connected : Theme.muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(model.busy)
        .accessibilityAddTraits(on ? .isSelected : [])
        .accessibilityIdentifier("tools.mcpDetail.tool.\(tool.name)")
    }
}

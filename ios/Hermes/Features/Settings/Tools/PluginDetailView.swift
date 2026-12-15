// 구현 목적: 플러그인 상세(스펙 iOS PluginDetail, McpDetail 꼴에 맞춤). 출처·버전 + `켜짐` 스위치, 설명, `필요한 키`, 적용 시점, 삭제.
// 설계: 상태는 PluginDetailModel이 서버 응답으로만 바꾼다(실패하면 스위치가 되돌아감). hermes-app(protected)은 스위치 대신
// `이 앱의 서버 (끌 수 없음)` 문구. 키 값은 SecureField로만 받고 다시 보이지 않는다(이름과 설정됨/없음만). 빨강은 삭제 버튼뿐.
import SwiftUI

struct PluginDetailView: View {
    let onChange: (PluginItem) -> Void
    let onToggled: (PluginItem, PluginActivation?) -> Void
    let onRemoved: (PluginActivation?) -> Void
    @State private var model: PluginDetailModel
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    init(api: ToolConnectionsAPI, profile: String, item: PluginItem,
         onChange: @escaping (PluginItem) -> Void,
         onToggled: @escaping (PluginItem, PluginActivation?) -> Void,
         onRemoved: @escaping (PluginActivation?) -> Void) {
        self.onChange = onChange
        self.onToggled = onToggled
        self.onRemoved = onRemoved
        _model = State(initialValue: PluginDetailModel(api: api, profile: profile, item: item))
    }

    var body: some View {
        let item = model.item
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard(item)
                if let notice = model.notice { noticeLine(notice) }
                if let activation = model.activation {
                    Text(ToolPresentation.activationText(activation))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("tools.pluginDetail.activation")
                }
                if !item.env.isEmpty { keysSection(item) }
                if model.canRemove {
                    Button {
                        confirmDelete = true
                    } label: {
                        Text("삭제").frame(maxWidth: .infinity, minHeight: 48)
                    }
                    .foregroundStyle(Theme.destructive)
                    .disabled(model.busy)
                    .accessibilityIdentifier("tools.pluginDetail.delete")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .navigationTitle(item.name)
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: model.item) { _, item in onChange(item) }
        .confirmationDialog("\(item.name) 삭제", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("삭제", role: .destructive) {
                Task {
                    if let activation = await model.remove() {
                        onRemoved(activation)
                        dismiss()
                    }
                }
            }
        }
    }

    // MARK: 머리 카드

    private func headerCard(_ item: PluginItem) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(Self.sourceLine(item))
                    .font(.system(size: 15))
                    .foregroundStyle(Theme.strong)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if model.canToggle {
                    // 라벨은 숨긴다(MCP 상세와 같게): 보이스오버에는 `켜기`로 읽힌다.
                    Toggle("켜기", isOn: Binding(get: { model.pendingEnabled ?? model.isEnabled },
                                                 set: { on in
                                                     Task {
                                                         if await model.setEnabled(on) {
                                                             onToggled(model.item, model.activation)
                                                         }
                                                     }
                                                 }))
                        .labelsHidden()
                        .fixedSize()
                        .tint(Theme.connected)
                        .disabled(model.busy)
                        .accessibilityIdentifier("tools.pluginDetail.enabled")
                }
            }
            if item.protected {
                Text("이 앱의 서버 (끌 수 없음)")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("tools.pluginDetail.protected")
            }
            if let description = ToolPresentation.present(item.description) {
                Text(description)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
    }

    /// `<출처> · v<버전>`(버전 없으면 출처만).
    static func sourceLine(_ item: PluginItem) -> String {
        let source = ToolPresentation.sourceLabel(item.source)
        guard let version = ToolPresentation.present(item.version) else { return source }
        return "\(source) · \(version.hasPrefix("v") ? version : "v" + version)"
    }

    private func noticeLine(_ notice: String) -> some View {
        let failed = notice.hasSuffix("실패")
        return Label(notice, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
            .font(.system(size: 13))
            .foregroundStyle(failed ? Theme.warn : Theme.connected)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("tools.pluginDetail.notice")
    }

    // MARK: 필요한 키

    @ViewBuilder private func keysSection(_ item: PluginItem) -> some View {
        Text("필요한 키")
            .font(.system(size: 13))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 4)
        VStack(spacing: 0) {
            ForEach(Array(item.env.enumerated()), id: \.element.name) { index, spec in
                if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 14) }
                keyRow(spec, editable: !item.protected && !spec.set)
            }
        }
        .themeCard()
        if !item.protected, item.env.contains(where: { !$0.set }) {
            Text(PluginCatalogModel.keysNote)
                .font(.system(size: 12))
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 4)
            Button {
                Task { await model.saveKeys() }
            } label: {
                Label("저장", systemImage: "checkmark").frame(maxWidth: .infinity, minHeight: 48)
            }
            .buttonStyle(SecondaryCapsuleButtonStyle())
            .disabled(model.busy || !model.hasKeyDrafts)
            .accessibilityIdentifier("tools.pluginDetail.saveKeys")
        }
    }

    private func keyRow(_ spec: PluginEnvSpec, editable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline) {
                Text(spec.name)
                    .font(.system(size: 15, design: .monospaced))
                    .foregroundStyle(Theme.strong)
                    .textSelection(.enabled)
                Spacer(minLength: 8)
                Text(spec.set ? "설정됨" : "없음")
                    .font(.system(size: 13))
                    .foregroundStyle(spec.set ? Theme.connected : Theme.warn)
            }
            if let description = ToolPresentation.present(spec.description) {
                Text(description)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
            }
            if let raw = ToolPresentation.present(spec.url), let url = URL(string: raw),
               url.scheme == "https" || url.scheme == "http" {
                Link("키 발급 페이지", destination: url)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
            }
            if editable {
                SecureField("값", text: Binding(get: { model.keyDrafts[spec.name] ?? "" },
                                               set: { model.keyDrafts[spec.name] = $0 }))
                    .font(.system(size: 16))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .frame(minHeight: 44)
                    .accessibilityLabel("\(spec.name) 값")
                    .accessibilityIdentifier("tools.pluginDetail.key.\(spec.name)")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

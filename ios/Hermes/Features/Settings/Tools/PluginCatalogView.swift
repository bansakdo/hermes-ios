// 구현 목적: 플러그인 카탈로그(시안 Catalog). ✕ `플러그인 카탈로그` + 검색, `공식 카탈로그 N개 중 M개`, 행(이름·설명·버전·설치),
// 펼친 행(필요한 키 SecureField, 저장 안내, 설치 뒤 적용, 설치), 맨 아래 카탈로그 밖 안내.
// 설계: 검색은 `.task(id: query)`로 — 입력이 바뀌면 앞 검색을 취소하고 모델이 300ms 기다린 뒤 한 번만 부른다.
// 설치 결과는 부모가 받아 목록 위 배너로 보인다. 키 값은 SecureField로만 받는다.
import SwiftUI

struct PluginCatalogView: View {
    let onClose: () -> Void
    /// (설치한 카탈로그 항목, 결과). 결과의 plugin은 nil일 수 있다.
    let onInstalled: (CatalogEntry, PluginInstallResult) -> Void
    @State private var model: PluginCatalogModel
    @State private var didLoad = false

    /// `focus`: 열 때 그 이름으로 검색하고 그 행을 펼쳐 둔다(도구 연결 › 미설치 행에서 열 때).
    init(api: ToolConnectionsAPI, profile: String, focus: String? = nil, onClose: @escaping () -> Void,
         onInstalled: @escaping (CatalogEntry, PluginInstallResult) -> Void) {
        self.onClose = onClose
        self.onInstalled = onInstalled
        let model = PluginCatalogModel(api: api, profile: profile)
        if let focus {
            model.query = focus
            model.expanded = focus
        }
        _model = State(initialValue: model)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let page = model.page {
                    Text("공식 카탈로그 \(page.total.formatted())개 중 \(page.entries.count)개")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("tools.catalog.count")
                    if let notice = model.notice { noticeLine(notice) }
                    if !page.entries.isEmpty { list(page.entries) }
                } else if model.loadFailed {
                    ContentUnavailableView {
                        Label("불러오기 실패", systemImage: "wifi.exclamationmark")
                    } actions: {
                        Button("다시 불러오기") { Task { await model.search(immediately: true) } }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                    }
                    .frame(maxWidth: .infinity, minHeight: 240)
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 240)
                }
                Text(PluginCatalogModel.outsideNote)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 4)
                    .accessibilityIdentifier("tools.catalog.outsideNote")
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .navigationTitle("플러그인 카탈로그")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $model.query, placement: .navigationBarDrawer(displayMode: .always))
        .textInputAutocapitalization(.never)
        .autocorrectionDisabled()
        .toolbar {
            CancelToolbarItem(label: "닫기", identifier: "tools.sheet.close", disabled: model.installing != nil,
                              action: onClose)
        }
        .interactiveDismissDisabled(model.installing != nil)
        .task(id: model.query) {
            let first = !didLoad
            didLoad = true
            await model.search(immediately: first)
        }
    }

    private func noticeLine(_ notice: String) -> some View {
        let failed = notice.hasSuffix("실패")
        return Label(notice, systemImage: failed ? "exclamationmark.circle" : "checkmark.circle")
            .font(.system(size: 13))
            .foregroundStyle(failed ? Theme.warn : Theme.connected)
            .padding(.horizontal, 4)
            .accessibilityIdentifier("tools.catalog.notice")
    }

    private func list(_ entries: [CatalogEntry]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(entries.enumerated()), id: \.element.name) { index, entry in
                if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 14) }
                if model.expanded == entry.name {
                    expandedRow(entry)
                } else {
                    row(entry)
                }
            }
        }
        .themeCard()
    }

    // MARK: 행

    /// `<설명> · v<버전>`, 재시작이 필요한 것은 ` · 재시작 필요`(시안).
    static func subtitle(_ e: CatalogEntry) -> String {
        var parts: [String] = []
        if let d = ToolPresentation.present(e.description) { parts.append(d) }
        if let v = ToolPresentation.present(e.version) { parts.append(v.hasPrefix("v") ? v : "v" + v) }
        if e.expectedActivation == .restart { parts.append("재시작 필요") }
        return parts.joined(separator: " · ")
    }

    private func titleBlock(_ entry: CatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(entry.name)
                .font(.system(size: 16))
                .foregroundStyle(Theme.strong)
                .lineLimit(1)
            let sub = Self.subtitle(entry)
            if !sub.isEmpty {
                Text(sub)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ entry: CatalogEntry) -> some View {
        HStack(spacing: 12) {
            Button {
                withAnimation { model.expanded = entry.name }
            } label: {
                titleBlock(entry).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(entry.installed)
            trailing(entry)
        }
        .padding(14)
        .frame(minHeight: 44)
        .accessibilityIdentifier("tools.catalog.\(entry.name)")
    }

    @ViewBuilder private func trailing(_ entry: CatalogEntry) -> some View {
        if entry.installed {
            Text("설치됨")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
        } else if model.installing == entry.name {
            ProgressView().frame(minWidth: 44, minHeight: 32)
        } else {
            Button("설치") {
                // 넣어야 할 키가 있으면 펼쳐서 받고, 없으면 바로 설치.
                if entry.requiresEnv.isEmpty {
                    Task { await install(entry) }
                } else {
                    withAnimation { model.expanded = entry.name }
                }
            }
            .font(.system(size: 14, weight: .medium))
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 14)
            .frame(minHeight: 32)
            .background(Theme.chip, in: Capsule())
            .frame(minHeight: 44)
            .disabled(model.installing != nil)
            .accessibilityIdentifier("tools.catalog.install.\(entry.name)")
        }
    }

    private func expandedRow(_ entry: CatalogEntry) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation { model.expanded = nil }
            } label: {
                titleBlock(entry).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if !entry.requiresEnv.isEmpty {
                Text("필요한 키")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.warn)
                ForEach(entry.requiresEnv, id: \.self) { key in
                    keyField(entry, key: key)
                }
                Text(PluginCatalogModel.keysNote)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
            }
            Text("설치 뒤 적용: \(ToolPresentation.activationText(entry.expectedActivation))")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
            Button {
                Task { await install(entry) }
            } label: {
                Group {
                    if model.installing == entry.name {
                        ProgressView().tint(Theme.onPrimary)
                    } else {
                        Text("설치")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryCapsuleButtonStyle())
            .disabled(!model.canInstall(entry))
            .accessibilityIdentifier("tools.catalog.installExpanded")
        }
        .padding(14)
    }

    private func keyField(_ entry: CatalogEntry, key: String) -> some View {
        let missing = entry.missingEnv.contains(key)
        return VStack(alignment: .leading, spacing: 4) {
            Text(missing ? key : "\(key) · 설정됨")
                .font(.system(size: 12, design: .monospaced))
                .foregroundStyle(Theme.muted)
            SecureField(missing ? "값" : "바꿀 때만 입력",
                        text: Binding(get: { model.keyDrafts[entry.name]?[key] ?? "" },
                                      set: { model.keyDrafts[entry.name, default: [:]][key] = $0 }))
                .font(.system(size: 16))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(Theme.chip, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityLabel("\(key) 값")
                .accessibilityIdentifier("tools.catalog.key.\(key)")
        }
    }

    private func install(_ entry: CatalogEntry) async {
        if let result = await model.install(entry) { onInstalled(entry, result) }
    }
}

// 구현 목적: 설정 › 도구 연결 목록(시안 Main/Plugins). 프로필 메뉴, MCP 서버/플러그인 세그먼트, 행(이름·부제·점·›), 적용 배너.
// 플러그인 쪽은 거르기 칩(전체·설치됨·번들·미설치), 검색칸, 전체에서 접는 구역(설치됨 펼침·번들 접힘)을 둔다.
// 설계: 행에 토글 없음(사용자 결정 2026-12-12) — 켜고 끄기는 상세에서. 상세·추가 화면은
// `mcpDestination`·`pluginDestination`·`addSheet`가 이어 준다.
import SwiftUI

struct ToolConnectionsView: View {
    let api: ToolConnectionsAPI
    @State private var store: ToolsStore
    @State private var sheet: ToolAddSheet?
    /// 추가 시트가 닫힌 뒤 열 상세(시트가 닫히기 전에 밀면 이동이 씹힌다).
    @State private var pendingCreated: CreatedMcp?
    @State private var created: CreatedMcp?

    init(api: ToolConnectionsAPI) {
        self.api = api
        _store = State(initialValue: ToolsStore(api: api))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                profileRow
                Picker("목록", selection: $store.segment) {
                    ForEach(ToolSegment.allCases, id: \.self) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("tools.segment")
                if let banner = store.banner {
                    ToolBanner(text: banner)
                }
                content
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.immediately)
        .background(Theme.bg)
        .navigationTitle("도구 연결")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { sheet = store.segment == .mcp ? .mcp : .catalog(focus: nil) } label: { Image(systemName: "plus") }
                    .disabled(!store.loaded)
                    .accessibilityLabel(store.segment == .mcp ? "MCP 서버 추가" : "플러그인 카탈로그")
                    .accessibilityIdentifier("tools.add")
            }
        }
        .sheet(item: $sheet, onDismiss: {
            created = pendingCreated
            pendingCreated = nil
        }) { addSheet($0) }
        .navigationDestination(item: $created) { c in
            mcpDetail(name: c.name, initialTest: c.test)
        }
        .task {
            await store.refresh()
            if let hermes = api as? HermesAPI, let list = try? await hermes.profiles() {
                await store.setProfiles(list)
            }
        }
        .refreshable {
            await store.refresh()
            if store.segment == .plugins, store.pluginFilter == .notInstalled {
                await store.searchCatalog(immediately: true)
            }
        }
        .animation(.default, value: store.banner)
    }

    // MARK: 프로필

    private var profileRow: some View {
        HStack(spacing: 8) {
            Text("프로필")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
            Menu {
                Picker("프로필", selection: Binding(get: { store.profile },
                                                  set: { name in Task { await store.select(profile: name) } })) {
                    ForEach(store.profiles) { Text(ToolPresentation.profileLabel($0)).tag($0.name) }
                }
            } label: {
                HStack(spacing: 4) {
                    Text(store.currentProfileLabel)
                    Image(systemName: "chevron.down").font(.system(size: 11, weight: .semibold))
                }
                .font(.system(size: 14))
                .foregroundStyle(Theme.strong)
                .padding(.horizontal, 12)
                .frame(minHeight: 32)
                .background(Theme.chip, in: Capsule())
                .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
            }
            .disabled(store.profiles.count < 2)
            .accessibilityIdentifier("tools.profile")
        }
    }

    // MARK: 목록

    @ViewBuilder private var content: some View {
        if !store.loaded {
            Group {
                if store.loadFailed {
                    ContentUnavailableView {
                        Label("불러오기 실패", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("서버 연결 확인 필요")
                    } actions: {
                        Button("다시 불러오기") { Task { await store.refresh() } }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                    }
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, minHeight: 240)
        } else if store.segment == .mcp {
            mcpList
        } else {
            pluginList
        }
    }

    @ViewBuilder private var mcpList: some View {
        if store.appChatsUseMcp == "none" {
            Label(ToolPresentation.noMcpInAppChats, systemImage: "info.circle")
                .font(.system(size: 13))
                .foregroundStyle(Theme.warn)
                .accessibilityIdentifier("tools.noMcpInAppChats")
        }
        if store.servers.isEmpty {
            emptyCard("MCP 서버 없음")
        } else {
            card(store.servers, id: \.name) { s in
                NavigationLink { mcpDestination(s) } label: {
                    ToolRow(name: s.name, subtitle: ToolPresentation.subtitle(s), dot: ToolPresentation.dot(s),
                            showsDotSlot: true, off: !s.enabled)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("tools.mcp.\(s.name)")
            }
        }
        Text(ToolPresentation.mcpFootnote)
            .font(.system(size: 12))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 4)
    }

    // MARK: 플러그인 목록(거르기·검색·접는 구역)

    @ViewBuilder private var pluginList: some View {
        pluginFilterBar
        PluginSearchField(text: $store.pluginQuery,
                          prompt: store.pluginFilter == .notInstalled ? "공식 카탈로그 검색" : "플러그인 검색")
        switch store.pluginFilter {
        case .all:
            if store.plugins.isEmpty || (store.isSearching && store.visiblePlugins.isEmpty) {
                emptyCard(ToolPresentation.pluginEmptyText(filter: .all, query: store.pluginQuery))
            } else {
                ForEach(PluginSection.allCases, id: \.self) { section in
                    let items = store.plugins(in: section)
                    if !items.isEmpty { pluginSection(section, items: items) }
                }
            }
        case .installed, .bundled:
            let items = store.visiblePlugins
            if items.isEmpty {
                emptyCard(ToolPresentation.pluginEmptyText(filter: store.pluginFilter, query: store.pluginQuery))
            } else {
                pluginCard(items)
            }
        case .notInstalled:
            notInstalledList
        }
    }

    private var pluginFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(PluginFilter.allCases, id: \.self) { filter in
                    let selected = store.pluginFilter == filter
                    let count = store.chipCount(filter)
                    Button { store.pluginFilter = filter } label: {
                        InboxChipLabel(selected: selected) {
                            Text(filter.title)
                            if let count {
                                Text("\(count)").foregroundStyle(selected ? Theme.onPrimary.opacity(0.8) : Theme.muted)
                            }
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(count.map { "\(filter.title) \($0)개" } ?? filter.title)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
                    .accessibilityIdentifier("tools.pluginFilter.\(filter.rawValue)")
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollClipDisabled()
    }

    /// `설치됨 N개 ⌄` 머리 줄(누르면 접고 펼침) + 펼쳤으면 카드. N은 검색에 맞는 수(칩 옆 수는 검색과 상관없는 전체 수).
    private func pluginSection(_ section: PluginSection, items: [PluginItem]) -> some View {
        let expanded = store.isExpanded(section)
        // 머리 줄은 44pt 높이라 그 자체가 카드와의 간격이 된다.
        return VStack(alignment: .leading, spacing: 0) {
        Button {
            withAnimation(.snappy(duration: 0.25)) { store.toggle(section) }
        } label: {
            HStack(spacing: 6) {
                Text("\(section.title) \(items.count)개")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .rotationEffect(.degrees(expanded ? 90 : 0))
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(section.title) \(items.count)개")
        .accessibilityValue(expanded ? "펼침" : "접힘")
        .accessibilityHint(expanded ? "접기" : "펼치기")
        .accessibilityIdentifier("tools.pluginSection.\(section.rawValue)")
        if expanded { pluginCard(items) }
        }
    }

    private func pluginCard(_ items: [PluginItem]) -> some View {
        card(items, id: \.key) { p in
            NavigationLink { pluginDestination(p) } label: {
                ToolRow(name: p.name, subtitle: ToolPresentation.subtitle(p), dot: nil, showsDotSlot: false,
                        off: ToolPresentation.isOff(p))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("tools.plugin.\(p.key)")
        }
    }

    /// 미설치: 공식 카탈로그에서 아직 설치하지 않은 것. 행을 누르면 카탈로그 시트가 그 항목을 펼친 채 열린다(설치는 거기서).
    @ViewBuilder private var notInstalledList: some View {
        // Group은 꾸밈을 자식마다 붙이므로(.task가 여러 번 돈다) VStack으로 묶는다.
        VStack(alignment: .leading, spacing: 14) {
            if store.catalogFailed {
                // 지금 검색어로 못 받았으면 앞 검색어 결과 대신 실패를 보인다.
                ContentUnavailableView {
                    Label("불러오기 실패", systemImage: "wifi.exclamationmark")
                } description: {
                    Text("서버 연결 확인 필요")
                } actions: {
                    Button("다시 불러오기") { Task { await store.searchCatalog(immediately: true) } }
                        .buttonStyle(SecondaryCapsuleButtonStyle())
                }
                .frame(maxWidth: .infinity, minHeight: 240)
                .accessibilityIdentifier("tools.uninstalled.failed")
            } else if store.catalogIsCurrent {
                let entries = store.notInstalledEntries
                if let total = store.catalogTotal {
                    Text(ToolPresentation.notInstalledCountText(shown: entries.count, fetched: store.catalogFetchedCount,
                                                                total: total))
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("tools.uninstalled.count")
                }
                if entries.isEmpty {
                    emptyCard(ToolPresentation.pluginEmptyText(filter: .notInstalled, query: store.pluginQuery))
                } else {
                    card(entries, id: \.name) { e in
                        Button { sheet = .catalog(focus: e.name) } label: { UninstalledRow(entry: e) }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("tools.uninstalled.\(e.name)")
                    }
                }
                Text(PluginCatalogModel.outsideNote)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 4)
            } else {
                // 처음 불러오는 중이거나, 검색어가 바뀌어 새 결과를 기다리는 중.
                ProgressView().frame(maxWidth: .infinity, minHeight: 240)
            }
        }
        // 들어올 때·다시 들어올 때·프로필이 바뀔 때는 바로, 머무는 동안 입력하면 300ms 뒤 한 번만 찾는다.
        .task(id: CatalogSearchKey(profile: store.profile, query: store.pluginQuery)) {
            await store.searchCatalogForCurrentQuery()
        }
        .onDisappear { store.leaveNotInstalled() }
    }

    private func card<Item, ID: Hashable, Row: View>(_ items: [Item], id: KeyPath<Item, ID>,
                                                     @ViewBuilder row: @escaping (Item) -> Row) -> some View {
        let firstID = items.first?[keyPath: id]
        return VStack(spacing: 0) {
            // 서버 이름·플러그인 키로 행을 구분한다(순서가 바뀌어도 행 정체성이 유지되게).
            ForEach(items, id: id) { item in
                if item[keyPath: id] != firstID { Divider().overlay(Theme.hairline).padding(.leading, 14) }
                row(item)
            }
        }
        .themeCard()
    }

    private func emptyCard(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 15))
            .foregroundStyle(Theme.muted)
            .frame(maxWidth: .infinity, minHeight: 66)
            .themeCard()
    }

    // MARK: 상세·추가 화면

    private func mcpDestination(_ s: McpSummary) -> some View {
        mcpDetail(name: s.name, initialTest: nil)
    }

    private func mcpDetail(name: String, initialTest: McpTestResult?) -> some View {
        McpDetailView(api: api, profile: store.profile, name: name, initialTest: initialTest,
                      onChange: { store.replace($0) },
                      onDelete: {
                          store.removed(server: name)
                          store.showBanner("\(name) 삭제됨")
                      })
    }

    private func pluginDestination(_ p: PluginItem) -> some View {
        PluginDetailView(api: api, profile: store.profile, item: p,
                         onChange: { store.replace($0) },
                         onToggled: { item, activation in
                             store.showBanner(ToolPresentation.banner(name: item.name,
                                                                      enabled: item.status == "enabled",
                                                                      activation: activation))
                         },
                         onRemoved: { activation in
                             store.removed(plugin: p.key)
                             store.showBanner(ToolPresentation.removedBanner(name: p.name, activation: activation))
                         })
    }

    /// `.mcp` → AddMcpView, `.catalog` → PluginCatalogView. 설치하면 시트를 닫고 목록 위 배너로 결과를 보인다.
    @ViewBuilder private func addSheet(_ kind: ToolAddSheet) -> some View {
        NavigationStack {
            switch kind {
            case .mcp:
                AddMcpView(api: api, profile: store.profile, profileLabel: store.currentProfileLabel,
                           onCancel: { sheet = nil },
                           onCreated: { name, result in
                               pendingCreated = CreatedMcp(name: result.server?.name ?? name, test: result.test)
                               sheet = nil
                               Task { await store.refresh() }
                           })
            case .catalog(let focus):
                PluginCatalogView(api: api, profile: store.profile, focus: focus,
                                  onClose: { sheet = nil },
                                  onInstalled: { entry, result in
                                      sheet = nil
                                      store.showBanner(ToolPresentation.installedBanner(entry: entry, result: result))
                                      Task {
                                          await store.refresh()
                                          // 미설치 목록에서 방금 설치한 것을 뺀다.
                                          if store.catalog.page != nil { await store.searchCatalog(immediately: true) }
                                      }
                                  })
            }
        }
    }
}

/// `.catalog(focus:)`의 focus는 열 때 검색하고 펼쳐 둘 카탈로그 이름(미설치 행에서 열 때).
enum ToolAddSheet: Identifiable, Hashable {
    case mcp
    case catalog(focus: String?)

    var id: String {
        switch self {
        case .mcp: "mcp"
        case .catalog(let focus): "catalog:\(focus ?? "")"
        }
    }
}

/// 미설치 카탈로그 검색을 다시 부를 때를 정하는 값.
private struct CatalogSearchKey: Equatable {
    let profile: String
    let query: String
}

/// 방금 추가한 MCP 서버의 상세로 갈 때 쓰는 값(생성 응답의 시험 결과를 함께 넘긴다).
struct CreatedMcp: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let test: McpTestResult?

    static func == (a: CreatedMcp, b: CreatedMcp) -> Bool { a.id == b.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

/// 목록 한 줄: 상태 점(MCP만), 이름, 부제, ›. 꺼진 것은 이름을 흐리게.
private struct ToolRow: View {
    let name: String
    let subtitle: String
    let dot: ToolDot?
    let showsDotSlot: Bool
    let off: Bool

    var body: some View {
        HStack(spacing: 12) {
            if showsDotSlot {
                Circle()
                    .fill(dot?.color ?? Color.clear)
                    .frame(width: 10, height: 10)
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(name)
                    .font(.system(size: 16))
                    .foregroundStyle(off ? Theme.muted : Theme.strong)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(dot == .warn ? Theme.warn : Theme.muted)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.muted)
        }
        .padding(14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// 미설치 한 줄: 이름, 설명·버전, `설치` 표시(누르면 행 전체가 카탈로그 시트를 연다).
private struct UninstalledRow: View {
    let entry: CatalogEntry

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.name)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                let sub = PluginCatalogView.subtitle(entry)
                if !sub.isEmpty {
                    Text(sub)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 0)
            Text("설치")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Theme.strong)
                .padding(.horizontal, 14)
                .frame(minHeight: 32)
                .background(Theme.chip, in: Capsule())
        }
        .padding(14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityHint("설치 화면 열기")
    }
}

/// 목록 안 검색칸(돋보기·지우기). 시안의 칩 바탕 둥근 칸.
private struct PluginSearchField: View {
    @Binding var text: String
    let prompt: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 15))
                .foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            TextField(prompt, text: $text)
                .font(.system(size: 16))
                .foregroundStyle(Theme.text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .submitLabel(.search)
                .accessibilityIdentifier("tools.pluginSearch")
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 16))
                        .foregroundStyle(Theme.muted)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("검색어 지우기")
                .accessibilityIdentifier("tools.pluginSearch.clear")
            }
        }
        .padding(.leading, 12)
        .frame(minHeight: 44)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

/// 적용 배너: `<이름> 켜짐 · <적용 문구>`.
private struct ToolBanner: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.toast, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .transition(.opacity)
            .accessibilityIdentifier("tools.banner")
    }
}

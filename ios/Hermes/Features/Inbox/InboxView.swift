// 구현 목적: 편지함 탭. 열린 프롬프트는 위에서 바로 응답하고, 나머지는 시간순으로 보여 준다. 상세에서 대화로 이어 간다.
// 검색칸·칩(전체·안 읽음·확인 필요·오류 분석·작업 결과)·작업별 메뉴로 거르고, 행 둘째 줄은 요약 한 줄(InboxSummary).
// 행을 밀면 읽음·안 읽음(앞쪽)과 삭제(뒤쪽, 끝까지 밀면 바로). 길게 누르면 선택 모드(지금 거른 목록 안에서 고르고 한 번에 처리).
// 답을 기다리는 승인·질문은 지우지 않는다(삭제 스와이프 없음, 일괄 삭제에서 빠지고 `확인 필요 항목 N개 제외`).
// 연달아 온 같은 알림은 `N회` 배지가 붙은 한 줄로 묶는다(InboxGrouping). 누르면 묶음 상세, 밀기·선택은 묶음 전체에.
import SwiftUI
import UIKit

struct InboxView: View {
    @Environment(InboxStore.self) private var inbox
    @Environment(JobsStore.self) private var jobs
    @Environment(AppSettings.self) private var settings
    @Environment(AppNavigation.self) private var navigation
    /// 검색칸 글. 거르기에는 잠깐(150ms) 멈춘 뒤의 `appliedQuery`를 쓴다(빠르게 칠 때 매 글자 본문 검색을 피한다).
    @State private var query = ""
    @State private var appliedQuery = ""
    @State private var searchMemo = InboxSearchMemo()
    /// 작업별로 고른 작업 id. 앱을 다시 열면 풀린다(칩만 기억한다).
    @State private var jobFilter: String?
    @State private var selecting = false
    @State private var selection = InboxSelection()
    @State private var confirmingBulkDelete = false
    /// 묶음 삭제 확인(2개 이상을 밀어서 지울 때).
    @State private var groupDelete: InboxGroupDeletion?

    private var chip: InboxChip { InboxChip(rawValue: settings.inboxChip) ?? .all }
    private var searching: Bool { !InboxFilter.normalized(appliedQuery).isEmpty }

    /// 작업 이름: 작업 목록에서 찾는다. 이름이 비었거나 모르는 작업이면 nil(부르는 쪽이 항목 제목으로 대신한다).
    private func jobName(_ id: String) -> String? {
        jobs.jobs.first { $0.id == id }.map(\.name).flatMap { $0.isEmpty ? nil : $0 }
    }

    var body: some View {
        @Bindable var navigation = navigation
        let isOpen = inbox.isOpen
        let shown = searchMemo.apply(inbox.items, chip: chip, job: jobFilter, query: appliedQuery, isOpen: isOpen)
        let open = shown.filter(isOpen)
        let other = InboxGrouping.group(shown.filter { !isOpen($0) })
        let shownIds = shown.map(\.id)
        NavigationStack(path: $navigation.inboxPath) {
            List {
                if inbox.loaded && !inbox.items.isEmpty {
                    Section {
                        filterBar()
                            .listRowInsets(EdgeInsets())
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                    .listSectionSpacing(4)
                }
                if !open.isEmpty {
                    Section {
                        ForEach(open) { item in
                            if selecting {
                                selectableRow(InboxEntry(item))
                            } else if let prompt = inbox.prompt(item.prompt?.id ?? "") ?? item.prompt {
                                // 카드 안 버튼을 잘못 누르지 않게 길게 누르기는 붙이지 않는다(선택은 `전체 선택`·선택 모드에서).
                                PromptCard(prompt: prompt)
                                    .listRowInsets(.init(top: 6, leading: 12, bottom: 6, trailing: 12))
                                    .listRowBackground(Color.clear)
                                    .swipeActions(edge: .leading, allowsFullSwipe: true) { readSwipe(InboxEntry(item)) }
                                    .accessibilityAction(named: InboxBatchAction.toggle(for: item).title) {
                                        Task { await inbox.toggleRead(item.id) }
                                    }
                            }
                        }
                    } header: {
                        SectionLabel("응답 대기 중")
                    }
                }
                if !other.isEmpty {
                    Section {
                        ForEach(other) { entry in
                            if selecting {
                                selectableRow(entry)
                            } else {
                                linkRow(entry)
                            }
                        }
                    }
                }
                if searching && !shown.isEmpty {
                    Section {
                        Text(InboxFilter.resultCountText(chip: chip, count: shown.count))
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .frame(maxWidth: .infinity)
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                            .accessibilityIdentifier("inbox.resultCount")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .overlay {
                if !inbox.loaded {
                    if inbox.loadFailed {
                        ContentUnavailableView("불러오기 실패", systemImage: "wifi.exclamationmark",
                                               description: Text("당겨서 다시 시도 필요"))
                    } else {
                        ProgressView()
                    }
                } else if shown.isEmpty {
                    ContentUnavailableView(
                        InboxFilter.emptyText(chip: chip, job: jobFilter, query: appliedQuery, totalItems: inbox.items.count),
                        systemImage: inbox.items.isEmpty ? "tray" : (searching ? "magnifyingglass" : "line.3.horizontal.decrease"))
                        .accessibilityIdentifier("inbox.empty")
                }
            }
            // 위쪽 inset은 검색칸이 있는 내비게이션 막대 뒤로 들어가 보이지 않아, 탭 막대 바로 위 띠로 띄운다.
            .overlay(alignment: .bottom) {
                InboxNoticeBanner().padding(.horizontal, 16).padding(.bottom, 12)
                    .animation(.easeOut(duration: 0.2), value: inbox.noticeSeq)
                    .animation(.easeOut(duration: 0.2), value: inbox.notice == nil)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { selectionBar() }
            }
            .sheet(isPresented: $confirmingBulkDelete) {
                let ids = deletableSelection.map(\.id)
                DeleteConfirmationSheet(title: InboxSelection.deleteTitle(ids.count), name: nil,
                                        message: InboxSelection.deleteMessage) { runBulk(.delete) }
            }
            .sheet(item: $groupDelete) { deletion in
                DeleteConfirmationSheet(title: InboxSelection.deleteTitle(deletion.ids.count), name: nil,
                                        message: InboxSelection.deleteMessage) {
                    Task { await inbox.delete(deletion.ids) }
                }
            }
            .toolbar(selecting ? .hidden : .automatic, for: .tabBar)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        let all = selection.allSelected(shown)
                        Button(all ? "전체 해제" : "전체 선택") {
                            if all { selection.clear() } else { selection.selectAll(shown) }
                        }
                        .tint(Theme.primary)
                        .accessibilityIdentifier("inbox.selectAll")
                    }
                    ConfirmToolbarItem(placement: .topBarTrailing, label: "완료", identifier: "inbox.selectDone") { endSelecting() }
                }
            }
            .sensoryFeedback(.selection, trigger: selecting) { _, now in now }
            .onChange(of: shownIds) { _, ids in
                guard selecting else { return }
                if inbox.items.isEmpty { endSelecting() } else { selection.ids.formIntersection(ids) }
            }
            .onChange(of: navigation.tab) { _, tab in if tab != .inbox { endSelecting() } }
            .onChange(of: navigation.inboxPath) { _, path in if !path.isEmpty { endSelecting() } }
            .navigationTitle(selecting ? InboxSelection.title(selection.count) : "편지함")
            .searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "검색")
            .task(id: query) {
                // 지우면 바로, 치는 중이면 잠깐 멈춘 뒤에, 한글 조합 중이면 더 기다렸다가 거른다(그동안은 지난 결과).
                // 새 글자가 오면 이 작업은 취소된다.
                let delay = InboxFilter.applyDelay(for: query)
                if delay > .zero {
                    try? await Task.sleep(for: delay)
                    if Task.isCancelled { return }
                }
                appliedQuery = query
            }
            .navigationDestination(for: InboxRoute.self) { route in
                switch route {
                case .item(let id): InboxDetailView(itemId: id)
                case .group(let group): InboxGroupDetailView(route: group)
                }
            }
            .refreshable { await refreshAll() }
            .task { await refreshAll() }
        }
    }

    /// 편지함과 함께 작업 목록도 받는다(작업 이름은 요약 줄·작업별 메뉴에 쓴다). 작업 목록 실패는 화면에 드러내지 않는다.
    private func refreshAll() async {
        async let i: Void = inbox.refresh()
        async let j: Void = jobs.refresh()
        _ = await (i, j)
    }

    // MARK: 행·선택

    /// 보통 행: 누르면 상세(묶음이면 묶음 상세), 밀면 읽음 전환·삭제, 길게 누르면 선택 모드. VoiceOver는 같은 동작을 사용자 지정 동작으로.
    /// 묶음은 읽음·삭제·선택이 묶음 전체에 적용되고, 2개 이상 삭제는 확인 시트를 거친다.
    private func linkRow(_ entry: InboxEntry) -> some View {
        let deletable = InboxGrouping.deletableIds(entry, canDelete: inbox.canDelete)
        let confirm = InboxGrouping.deleteNeedsConfirmation(deletable.count)
        return NavigationLink(value: InboxRoute.for(entry, chip: chip, job: jobFilter, query: appliedQuery)) {
            InboxRow(entry: entry, jobName: entry.latest.sourceJob.flatMap(jobName), query: appliedQuery)
        }
        .listRowBackground(Theme.surface)
        .accessibilityIdentifier("inbox.row")
        .swipeActions(edge: .leading, allowsFullSwipe: true) { readSwipe(entry) }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            if !deletable.isEmpty {
                // 확인을 거칠 때는 destructive 역할을 쓰지 않는다(행이 먼저 사라지는 애니메이션을 막는다).
                Button(role: confirm ? nil : .destructive) {
                    requestDelete(deletable)
                } label: {
                    Label(InboxBatchAction.delete.title, systemImage: InboxBatchAction.delete.systemImage)
                }
                .tint(Theme.destructive)
                .accessibilityIdentifier("inbox.swipe.delete")
            }
        }
        // 동시 제스처로 붙여야 행을 누르는 탭(상세 열기)이 막히지 않는다.
        .simultaneousGesture(LongPressGesture(minimumDuration: 0.45).onEnded { _ in beginSelecting(entry) })
        .accessibilityAction(named: InboxBatchAction.toggle(for: entry.items).title) {
            Task { await inbox.toggleRead(entry.ids) }
        }
        .accessibilityActions {
            if !deletable.isEmpty {
                Button(InboxBatchAction.delete.title) { requestDelete(deletable) }
            }
            Button("선택") { beginSelecting(entry) }
        }
    }

    /// 2개 이상이면 확인 시트(`N개 삭제`), 한 개면 지금처럼 바로 지운다.
    private func requestDelete(_ ids: [String]) {
        if InboxGrouping.deleteNeedsConfirmation(ids.count) {
            groupDelete = InboxGroupDeletion(ids: ids)
        } else {
            Task { await inbox.delete(ids) }
        }
    }

    private func readSwipe(_ entry: InboxEntry) -> some View {
        let action = InboxBatchAction.toggle(for: entry.items)
        return Button {
            Task { await inbox.toggleRead(entry.ids) }
        } label: {
            Label(action.title, systemImage: action.systemImage)
        }
        .tint(Theme.accent)
        .accessibilityIdentifier("inbox.swipe.read")
    }

    /// 선택 모드 행: 누르면 고르고 푼다(묶음은 모든 항목을 함께). 앞에 체크 표시, 일부만 골랐으면 빼기 표시.
    private func selectableRow(_ entry: InboxEntry) -> some View {
        let mark = selection.mark(entry.ids)
        return Button { selection.toggle(entry.ids) } label: {
            HStack(spacing: 12) {
                Image(systemName: mark == .all ? "checkmark.circle.fill" : (mark == .partial ? "minus.circle.fill" : "circle"))
                    .font(.title3)
                    .foregroundStyle(mark == .none ? Theme.muted : Theme.accent)
                    .accessibilityHidden(true)
                InboxRow(entry: entry, jobName: entry.latest.sourceJob.flatMap(jobName), query: appliedQuery)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.surface)
        .accessibilityIdentifier("inbox.row")
        .accessibilityAddTraits(mark == .all ? .isSelected : [])
        .accessibilityValue(mark == .all ? "선택됨" : (mark == .partial ? "일부 선택됨" : "선택 안 됨"))
    }

    private func beginSelecting(_ first: InboxEntry) {
        selection = InboxSelection()
        selection.toggle(first.ids)
        selecting = true
    }

    private func endSelecting() {
        selecting = false
        selection = InboxSelection()
        confirmingBulkDelete = false
    }

    /// 고른 항목(목록 순서). 보이지 않게 된 항목은 onChange에서 이미 빠진다.
    private var selectedItems: [InboxItem] { selection.selected(in: inbox.items) }
    private var deletableSelection: [InboxItem] { InboxSelection.deletable(selectedItems, isOpen: inbox.isOpen) }

    private func runBulk(_ action: InboxBatchAction) {
        let ids = selectedItems.map(\.id)
        endSelecting()
        Task { await inbox.bulk(action, ids: ids) }
    }

    /// 아래 막대: 읽음·안 읽음(고른 항목에 맞는 것, 섞이면 둘 다)과 삭제(빨강, 확인 시트).
    private func selectionBar() -> some View {
        let selected = selectedItems
        let deletable = InboxSelection.deletable(selected, isOpen: inbox.isOpen)
        return HStack(spacing: 0) {
            ForEach(InboxSelection.readActions(for: selected), id: \.self) { action in
                barButton(action, Theme.strong) { runBulk(action) }
                    .disabled(selected.isEmpty)
            }
            barButton(.delete, Theme.destructive) { confirmingBulkDelete = true }
                .disabled(deletable.isEmpty)
        }
        .padding(.top, 6)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func barButton(_ action: InboxBatchAction, _ color: Color, run: @escaping () -> Void) -> some View {
        Button(action: run) {
            VStack(spacing: 2) {
                Image(systemName: action.systemImage).font(.title3)
                Text(action.title).font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(color)
            .contentShape(Rectangle())
        }
        .buttonStyle(InboxBarButtonStyle())
        .accessibilityIdentifier("inbox.selection.\(action.rawValue)")
    }

    // MARK: 칩 줄

    /// 가로로 밀리는 칩 줄. 칩은 화면 가장자리까지 밀려 나가고, 고른 칩·작업 칩은 보이는 곳으로 스크롤한다.
    private func filterBar() -> some View {
        let isOpen = inbox.isOpen
        let counts = InboxFilter.counts(inbox.items, job: jobFilter, isOpen: isOpen)
        return ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(InboxChip.allCases) { c in
                        chipButton(c, count: counts[c] ?? 0).id(c.rawValue)
                    }
                    jobControl().id("job")
                }
                .padding(.horizontal, 2)
            }
            // 줄은 검색칸과 같은 왼쪽 선에서 시작하고, 밀면 화면 가장자리까지 보인다.
            .scrollClipDisabled()
            .onAppear { proxy.scrollTo(chip.rawValue) }
            .onChange(of: chip) { _, c in withAnimation { proxy.scrollTo(c.rawValue) } }
            .onChange(of: jobFilter) { _, job in if job != nil { withAnimation { proxy.scrollTo("job") } } }
        }
    }

    private func chipButton(_ c: InboxChip, count: Int) -> some View {
        let selected = c == chip
        return Button { settings.inboxChip = c.rawValue } label: {
            InboxChipLabel(selected: selected) {
                Text(c.title)
                Text("\(count)").foregroundStyle(selected ? Theme.onPrimary.opacity(0.8) : Theme.muted)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(c.title) \(count)개")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("inbox.chip.\(c.rawValue)")
    }

    @ViewBuilder
    private func jobControl() -> some View {
        if let id = jobFilter {
            let name = jobName(id) ?? inbox.items.first { $0.sourceJob == id }?.title ?? "작업"
            Button { jobFilter = nil } label: {
                InboxChipLabel(selected: true) {
                    // 가로 스크롤 안에서는 글이 줄지 않으므로 긴 작업 이름은 직접 줄인다.
                    Text(name.count > 16 ? name.prefix(15) + "…" : name).lineLimit(1)
                    Image(systemName: "xmark").font(.caption.weight(.semibold))
                }
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("작업 거르기 해제, \(name)")
            .accessibilityAddTraits(.isButton)
            .accessibilityIdentifier("inbox.jobClear")
        } else {
            Menu {
                // 메뉴를 열 때만 작업 목록을 만든다(행이 다시 그려질 때마다 세지 않는다).
                InboxJobMenuItems(chip: chip, jobName: jobName, jobFilter: $jobFilter)
            } label: {
                InboxChipLabel(selected: false, dashed: true) {
                    Text("작업별")
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
            }
            .buttonStyle(.plain)
            // 고른 칩에 작업이 보낸 항목이 하나도 없으면 메뉴가 비므로 끈다.
            .disabled(!inbox.items.contains { $0.sourceJob?.isEmpty == false && chip.contains($0, isOpen: inbox.isOpen($0)) })
            .accessibilityLabel("작업별 거르기")
            .accessibilityIdentifier("inbox.jobMenu")
        }
    }
}

/// 작업별 메뉴 항목: `모든 작업`(지금 상태) + 항목을 보낸 작업과 고른 칩 안의 개수.
private struct InboxJobMenuItems: View {
    let chip: InboxChip
    let jobName: (String) -> String?
    @Binding var jobFilter: String?
    @Environment(InboxStore.self) private var inbox

    var body: some View {
        Button("모든 작업", systemImage: "checkmark") { jobFilter = nil }
        ForEach(InboxFilter.jobOptions(inbox.items, chip: chip, isOpen: inbox.isOpen, jobName: jobName)) { option in
            Button { jobFilter = option.id } label: {
                Text(option.name)
                Text("\(option.count)개")
            }
        }
    }
}

/// 칩 모양: 고르면 강조색 바탕, 아니면 칩 바탕(작업별 메뉴는 점선 테두리). 누르는 영역은 44pt 높이.
struct InboxChipLabel<Content: View>: View {
    let selected: Bool
    var dashed = false
    @ViewBuilder let content: Content
    /// 시안 크기(13.5pt)를 기준으로 글자 크기 설정을 따른다.
    @ScaledMetric(relativeTo: .subheadline) private var fontSize = 13.5

    var body: some View {
        HStack(spacing: 5) { content }
            .font(.system(size: fontSize, weight: selected ? .semibold : .regular))
            .foregroundStyle(selected ? Theme.onPrimary : Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background {
                if selected {
                    Capsule().fill(Theme.accent)
                } else if dashed {
                    Capsule().strokeBorder(Theme.placeholder, style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
                } else {
                    Capsule().fill(Theme.chip)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
    }
}

/// 아래 막대 버튼: 꺼지면 흐리게(plain 스타일은 꺼져도 색이 그대로라 눌리는 것처럼 보인다).
private struct InboxBarButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.35)
    }
}

/// 읽음·삭제 뒤 안내 띠(건너뜀·실패). 목록 아래쪽에 3초 보이고 사라진다. 경고색(Theme.warn), 빨강은 쓰지 않는다.
struct InboxNoticeBanner: View {
    @Environment(InboxStore.self) private var inbox

    var body: some View {
        if let notice = inbox.notice {
            Label(notice.text, systemImage: notice.kind == .info ? "info.circle" : "exclamationmark.triangle")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.warn)
                .padding(.horizontal, 16)
                .frame(minHeight: 44)
                .background { ZStack { Capsule().fill(Theme.surface); Capsule().fill(Theme.warn.opacity(0.15)) } }
                .overlay(Capsule().strokeBorder(Theme.warn.opacity(0.35), lineWidth: 1))
                .shadow(color: .black.opacity(0.08), radius: 8, y: 2)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .accessibilityIdentifier("inbox.notice")
                .task(id: inbox.noticeSeq) {
                    UIAccessibility.post(notification: .announcement, argument: notice.text)
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    inbox.clearNotice()
                }
        }
    }
}

func inboxIcon(_ kind: String) -> String {
    switch kind {
    case "cron": "clock"
    case "incident": "stethoscope"
    case "approval": "exclamationmark.shield"
    case "clarify": "questionmark.bubble"
    case "memory": "brain"
    case "group_plan": "list.bullet.clipboard"
    case "group_proposal": "person.3"
    default: "bell"
    }
}

/// 목록 한 줄. 묶음이면 제목 옆 `N회` 배지와 아래 줄 `<최근 시각> · <첫 날짜>부터`를 더한다(제목 줄 시각은 뺀다).
/// 요약 줄·시각은 가장 최근 항목의 것이고, 안 읽음 점·굵은 제목은 묶음에 안 읽은 것이 하나라도 있을 때다.
private struct InboxRow: View {
    let entry: InboxEntry
    let jobName: String?
    let query: String

    var body: some View {
        let item = entry.latest
        let unread = entry.hasUnread
        HStack(alignment: .top, spacing: 12) {
            VStack(spacing: 10) {
                Image(systemName: inboxIcon(item.kind))
                    .foregroundStyle(item.kind == "incident" ? Theme.warn : Theme.accent)
                // 읽지 않음 점은 아이콘 아래에 두고, 읽은 행도 같은 높이를 비워 둬 제목 줄이 어긋나지 않게 한다.
                Circle()
                    .fill(unread ? Theme.badge : Color.clear)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline) {
                    Text(InboxSummary.highlighted(item.title, query: query))
                        .font(.headline)
                        .fontWeight(unread ? .bold : .regular)
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                    if entry.isGroup {
                        InboxCountBadge(text: InboxGrouping.countBadge(entry.count), emphasized: unread)
                            .accessibilityIdentifier("inbox.groupCount")
                    }
                    Spacer()
                    // 묶음은 시각을 아래 줄(`<최근 시각> · <첫 날짜>부터`)에만 보인다(시안).
                    if !entry.isGroup, let date = Date(serverTimestamp: item.createdAt) {
                        Text(date, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                    }
                }
                // 둘째 줄은 요약 한 줄(제목이 같은 오류 분석도 무엇이 실패했는지로 구분된다). 검색 중이면 찾은 글자를 강조색으로.
                Text(InboxSummary.highlighted(InboxSummary.searchLine(for: item, jobName: jobName, query: query), query: query))
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .accessibilityIdentifier("inbox.summary")
                if entry.isGroup {
                    Text(InboxGrouping.rowDateLine(entry))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// `N회` 배지: 안 읽은 것이 있으면 강조색 계열, 다 읽었으면 흐린 색.
struct InboxCountBadge: View {
    let text: String
    let emphasized: Bool

    var body: some View {
        Text(text)
            .font(.footnote.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(emphasized ? Theme.accent : Theme.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Capsule().fill(emphasized ? Theme.accent.opacity(0.15) : Theme.chip))
            .fixedSize()
    }
}

/// 밀어서 지울 묶음(확인 시트 대상).
private struct InboxGroupDeletion: Identifiable {
    let id = UUID()
    let ids: [String]
}

struct InboxDetailView: View {
    let itemId: String
    @Environment(InboxStore.self) private var inbox
    @Environment(ChatStore.self) private var store
    @Environment(AppNavigation.self) private var navigation
    @State private var working = false
    /// 항목이 없어서 시작한 새로고침이 끝났는지.
    @State private var refreshed = false

    /// 항목이 목록에 없을 때 화면에 무엇을 보일지. 새로고침 전이면 로딩, 뒤에도 없으면 `항목 없음`.
    enum Phase: Equatable { case content, loading, missing }
    static func phase(itemExists: Bool, refreshed: Bool) -> Phase {
        itemExists ? .content : (refreshed ? .missing : .loading)
    }

    private var item: InboxItem? { inbox.items.first { $0.id == itemId } }

    var body: some View {
        ScrollView {
            if let item {
                VStack(alignment: .leading, spacing: 12) {
                    Text(item.title).font(.title2.bold()).foregroundStyle(Theme.strong)
                    if let date = Date(serverTimestamp: item.createdAt) {
                        Text(date.formatted(date: .abbreviated, time: .shortened))
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                    }
                    // 본문은 채팅 답변과 같은 렌더러(제목·목록·줄 높이·출처 칩). 고르기 대신 채팅처럼 길게 눌러 원문 복사.
                    AssistantMarkdown(text: item.body, streaming: false,
                                      actions: [AnswerAction(name: "복사", run: { copy(item.body) })],
                                      identifier: "inbox.body")
                        .foregroundStyle(Theme.text)
                        .padding(.top, 4)
                        .contextMenu {
                            Button("복사", systemImage: "doc.on.doc") { copy(item.body) }
                        }
                    if let prompt = inbox.prompt(item.prompt?.id ?? "") ?? item.prompt {
                        PromptCard(prompt: prompt)
                    }
                    VStack(spacing: 8) {
                        if let chatId = item.chatId {
                            Button { navigation.openChatFromInbox(chatId) } label: {
                                Text("대화로 이동").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                        }
                        Button { followup(item) } label: {
                            Text("이어서 대화").frame(maxWidth: .infinity)
                        }
                        .buttonStyle(PrimaryCapsuleButtonStyle())
                        .disabled(working)
                        if let error = inbox.followupErrors[item.id] {
                            Text(error)
                                .font(.footnote)
                                .foregroundStyle(Theme.warn)
                                .accessibilityIdentifier("inbox.followupError")
                        }
                    }
                    .padding(.top, 8)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            } else if Self.phase(itemExists: false, refreshed: refreshed) == .loading {
                ProgressView().frame(maxWidth: .infinity, minHeight: 200)
            } else {
                ContentUnavailableView("항목 없음", systemImage: "tray")
            }
        }
        .background(Theme.bg)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if item == nil { await inbox.refresh() }
            refreshed = true
            if item != nil { await inbox.markRead(itemId) }
        }
    }

    /// 원문(마크다운)을 복사한다(채팅 답변 복사와 같다).
    private func copy(_ body: String) {
        UIPasteboard.general.string = body
        UIAccessibility.post(notification: .announcement, argument: "복사됨")
    }

    private func followup(_ item: InboxItem) {
        working = true
        Task {
            if let chatId = await inbox.followup(item.id) {
                await store.refresh()
                store.noteUserStarted(chatId)
                navigation.openChatFromInbox(chatId)
            }
            working = false
        }
    }
}

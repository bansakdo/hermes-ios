// 구현 목적: 편지함 묶음 상세. 연달아 온 같은 알림이 몇 번, 언제언제 일어났는지 보이고 가장 최근 보고서로 이어 준다.
// 위쪽 막대 오른쪽은 묶음 전체 삭제(휴지통, 확인 시트 `N개 삭제`). 화면을 열면 묶음 전체를 읽음으로 바꾼다.
// 묶음은 연 순간의 항목 id와 그때의 거르기로 스토어에서 다시 찾는다(InboxGrouping.entry). 새 알림이 붙으면 바로 보인다.
import SwiftUI

/// 묶음 상세의 화면 상태(순수). 한 번 보인 항목은 거르기에서 빠져도(예: `안 읽음` 칩에서 읽음) 묶음에 남기고,
/// 읽음 요청 중인 항목은 다시 보내지 않는다. 요청이 끝나면 풀어서, 되돌아가 아직 안 읽은 항목은 다음 기회에 다시 보낸다.
struct InboxGroupDetailModel: Equatable {
    private(set) var seen: Set<String>
    private(set) var inFlight: Set<String> = []

    init(ids: [String]) { seen = Set(ids) }

    func entry(in items: [InboxItem], visible: Set<String>) -> InboxEntry? {
        InboxGrouping.entry(containing: seen, in: items, visible: visible)
    }

    /// 지금 묶음을 보인 것으로 남기고, 새로 읽음 요청할 항목을 돌려준다(요청 중으로 표시).
    mutating func beginRead(_ entry: InboxEntry) -> [String] {
        seen.formUnion(entry.ids)
        let ids = InboxGrouping.idsToMarkRead(entry, attempted: inFlight)
        inFlight.formUnion(ids)
        return ids
    }

    /// 읽음 요청이 끝남(성공·실패 모두).
    mutating func endRead(_ ids: [String]) { inFlight.subtract(ids) }
}

struct InboxGroupDetailView: View {
    let route: InboxGroupRoute
    @Environment(InboxStore.self) private var inbox
    @Environment(AppNavigation.self) private var navigation
    @State private var expanded = false
    @State private var model: InboxGroupDetailModel
    /// 검색어가 있을 때 렌더마다 본문 전체 검색을 되풀이하지 않게 목록과 같은 기억을 쓴다.
    @State private var searchMemo = InboxSearchMemo()
    @State private var confirmingDelete = false
    /// 확인 시트에서 고른 삭제. 시트가 다 닫힌 뒤(onDismiss) 목록으로 돌아가고 지운다(전환이 겹치지 않게).
    @State private var pendingDelete: [String]?

    init(route: InboxGroupRoute) {
        self.route = route
        _model = State(initialValue: InboxGroupDetailModel(ids: route.ids))
    }

    /// 목록과 같은 기준(답을 기다리는 항목 제외, 연 때의 칩·작업·검색)으로 다시 묶은 이 묶음.
    private var entry: InboxEntry? {
        let isOpen = inbox.isOpen
        let candidates = inbox.items.filter { !isOpen($0) }
        let visible = searchMemo.apply(candidates, chip: route.chip, job: route.job, query: route.query, isOpen: isOpen)
        return model.entry(in: candidates, visible: Set(visible.map(\.id)))
    }

    var body: some View {
        let entry = self.entry
        let deletable = entry.map { InboxGrouping.deletableIds($0, canDelete: inbox.canDelete) } ?? []
        List {
            if let entry {
                Section { header(entry) }
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
                Section { latest(entry) }
                Section {
                    history(entry)
                } header: {
                    SectionLabel(InboxGrouping.historyTitle(entry.count))
                }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .overlay {
            if entry == nil { ContentUnavailableView("항목 없음", systemImage: "tray") }
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !deletable.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { confirmingDelete = true } label: {
                        Image(systemName: InboxBatchAction.delete.systemImage)
                    }
                    .tint(Theme.destructive)
                    .accessibilityLabel("모두 삭제")
                    .accessibilityIdentifier("inboxGroup.delete")
                }
            }
        }
        .sheet(isPresented: $confirmingDelete, onDismiss: runPendingDelete) {
            DeleteConfirmationSheet(title: InboxSelection.deleteTitle(deletable.count), name: nil,
                                    message: InboxSelection.deleteMessage) { pendingDelete = deletable }
        }
        .task(id: entry?.ids) {
            guard let entry else { return }
            let ids = model.beginRead(entry)
            guard !ids.isEmpty else { return }
            // 새 알림이 붙어 이 작업이 취소돼도 요청은 끝까지 가게 따로 띄운다(취소되면 스토어가 읽음을 되돌린다).
            let inbox = inbox
            await Task { await inbox.markRead(ids) }.value
            model.endRead(ids)
        }
    }

    private func header(_ entry: InboxEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(entry.latest.title)
                .font(.title2.bold())
                .foregroundStyle(Theme.strong)
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                InboxCountBadge(text: InboxGrouping.headerCount(entry.count), emphasized: true)
                    .accessibilityIdentifier("inboxGroup.count")
                Text(InboxGrouping.headerRange(entry))
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// 가장 최근 보고서 카드: 요약 몇 줄과 `보고서 전체 보기 ›`(그 항목의 기존 상세).
    @ViewBuilder
    private func latest(_ entry: InboxEntry) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(InboxGrouping.latestLabel(entry))
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.muted)
            Text(MarkdownPlain.spoken(String(entry.latest.body.prefix(2000))))
                .font(.subheadline)
                .foregroundStyle(Theme.text)
                .lineLimit(5)
        }
        .padding(.vertical, 4)
        .listRowBackground(Theme.surface)
        Button { navigation.inboxPath.append(.item(entry.latest.id)) } label: {
            Text(InboxGrouping.fullReportText)
                .font(.subheadline)
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(Theme.surface)
        .accessibilityIdentifier("inboxGroup.fullReport")
    }

    /// 발생 기록: 최신순 시각. 처음 5개를 보이고 `+ N회 더 보기`로 모두 펼친다. 시각을 누르면 그 항목 상세.
    @ViewBuilder
    private func history(_ entry: InboxEntry) -> some View {
        let shown = InboxGrouping.occurrences(entry, expanded: expanded)
        ForEach(shown) { item in
            NavigationLink(value: InboxRoute.item(item.id)) {
                HStack {
                    Text(InboxGrouping.occurrenceText(item))
                        .foregroundStyle(Theme.text)
                    Spacer()
                    if item.id == entry.latest.id {
                        Text("최근").font(.caption).foregroundStyle(Theme.muted)
                    }
                }
            }
            .listRowBackground(Theme.surface)
            .accessibilityIdentifier("inboxGroup.occurrence")
        }
        let hidden = InboxGrouping.hiddenCount(entry, expanded: expanded)
        if hidden > 0 {
            Button { withAnimation { expanded = true } } label: {
                Text(InboxGrouping.moreText(hidden))
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(Theme.surface)
            .accessibilityIdentifier("inboxGroup.more")
        }
    }

    /// 시트가 닫힌 뒤: 목록으로 돌아가고 지운다(지운 묶음 화면에 남지 않게).
    private func runPendingDelete() {
        guard let ids = pendingDelete else { return }
        pendingDelete = nil
        if navigation.inboxPath.last == .group(route) { navigation.inboxPath.removeLast() }
        Task { await inbox.delete(ids) }
    }
}

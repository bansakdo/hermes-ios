// 구현 목적: 보관함. 보관한 대화를 보여 주고 보관 해제·삭제·열기를 한다.
import SwiftUI

struct ArchivedListView: View {
    @Environment(ChatStore.self) private var store
    @Environment(AppSettings.self) private var settings
    @State private var items: [Conversation]?
    @State private var loadFailed = false
    @State private var actions = ConversationActionState()

    var body: some View {
        let chips = ConversationProfileFilter.chips(items ?? [], profiles: store.profiles)
        let filter = ConversationProfileFilter.resolve(settings.archiveProfileFilter, chips: chips)
        let shown = ConversationProfileFilter.apply(items ?? [], filter)
        List {
            if !chips.isEmpty {
                Section {
                    ProfileFilterBar(chips: chips, selected: filter, idPrefix: "archived") {
                        settings.archiveProfileFilter = $0.raw
                    }
                    .profileFilterRow()
                }
                .listSectionSpacing(4)
            }
            if !shown.isEmpty {
                Section {
                    ForEach(shown) { conversation in
                        NavigationLink(value: ChatRoute.chat(conversation.chatId)) {
                            ConversationRow(conversation: conversation)
                        }
                        .listRowBackground(Theme.bg)
                        .listRowSeparatorTint(Theme.hairline)
                        .conversationRowActions(conversation, mode: .archive, state: $actions, onChanged: { remove($0) })
                    }
                } header: {
                    Text(ConversationListPresentation.archiveDescription)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .textCase(nil)
                        .padding(.bottom, 4)
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .overlay {
            if loadFailed {
                ContentUnavailableView {
                    Label("불러오기 실패", systemImage: "wifi.slash")
                } actions: {
                    Button("다시 시도") { Task { await load() } }
                        .buttonStyle(SecondaryCapsuleButtonStyle())
                }
            } else if let items, items.isEmpty {
                ContentUnavailableView("보관한 대화 없음", systemImage: "archivebox")
                    .foregroundStyle(Theme.muted)
            } else if items != nil, shown.isEmpty {
                ContentUnavailableView(ConversationProfileFilter.emptyText, systemImage: "archivebox")
                    .foregroundStyle(Theme.muted)
            } else if items == nil {
                ProgressView()
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                OfflineBanner(connection: store.connection)
                MutationErrorBanner()
            }
        }
        .navigationTitle("보관함")
        .navigationBarTitleDisplayMode(.inline)
        .modifier(ChatListTitleModifier(title: "보관함"))  // Duo 세로 오른쪽 칸 맨 아래면 제목 줄 왼쪽에 `채팅 목록` 원
        .conversationDialogs($actions, fromArchive: true) { remove($0) }
        .refreshable { await load() }
        // .task는 다시 나타날 때마다 다시 돈다: 보관함에서 연 대화에서 돌아오면 바뀐 상태를 다시 받는다.
        .task { await load() }
        .accessibilityIdentifier("conversations.archivedList")
    }

    private func load() async {
        if let list = await store.archived() {
            items = list
            loadFailed = false
        } else if items == nil {
            loadFailed = true
        }
    }

    private func remove(_ conversation: Conversation) {
        items?.removeAll { $0.chatId == conversation.chatId }
    }
}

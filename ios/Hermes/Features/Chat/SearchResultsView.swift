// 구현 목적: 대화 목록의 검색 결과. 제목이 맞은 대화와 본문이 맞은 메시지를 나눠 보여 준다.
import SwiftUI

struct SearchResultsView: View {
    @Environment(ChatStore.self) private var store
    let query: String
    let results: SearchResults?
    let isSearching: Bool
    var filterBar: ProfileFilterBar? = nil

    var body: some View {
        List {
            if let filterBar { Section { filterBar.profileFilterRow() }.listSectionSpacing(4) }
            if let results {
                if !results.conversations.isEmpty {
                    Section { ForEach(results.conversations) { conversationRow($0) } } header: { SectionLabel("대화") }
                }
                if !results.messages.isEmpty {
                    Section { ForEach(results.messages) { messageRow($0) } } header: { SectionLabel("메시지") }
                }
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .overlay {
            if let results, results.conversations.isEmpty, results.messages.isEmpty, !isSearching {
                ContentUnavailableView("검색 결과 없음", systemImage: "magnifyingglass")
                    .foregroundStyle(Theme.muted)
            } else if results == nil, isSearching {
                ProgressView()
            }
        }
        .accessibilityIdentifier("search.results")
    }

    private func conversationRow(_ c: Conversation) -> some View {
        ChatRouteLink(.chat(c.chatId)) {
            HStack(spacing: 8) {
                if store.profileChatSupported { ProfileAvatarView(name: c.profile, size: 28) }
                Text(SearchHighlight.attributed(c.title ?? "새 대화", query: query))
                    .font(.headline)
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                Spacer()
                if c.isArchived { ArchivedPill() }
            }
            .frame(minHeight: 44)
        }
        .listRowSeparatorTint(Theme.hairline)
        .accessibilityIdentifier("search.conversation")
    }

    private func messageRow(_ hit: MessageHit) -> some View {
        ChatRouteLink(.message(chatId: hit.chatId, messageId: hit.id)) {
            HStack(alignment: .top, spacing: 10) {
                if store.profileChatSupported {
                    ProfileAvatarView(name: Self.profile(of: hit, results: results, known: store.conversation),
                                      size: 28).padding(.top, 2)
                }
                messageText(hit)
            }
        }
        .listRowSeparatorTint(Theme.hairline)
        .accessibilityIdentifier("search.message")
    }

    /// 메시지 결과의 프로필: 서버가 보낸 값, 없으면(이전 서버) 아는 대화(목록·보관 목록·검색된 대화)의 프로필.
    static func profile(of hit: MessageHit, results: SearchResults?,
                        known: (String) -> Conversation?) -> String? {
        hit.profile ?? known(hit.chatId)?.profile
            ?? results?.conversations.first { $0.chatId == hit.chatId }?.profile
    }

    private func messageText(_ hit: MessageHit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(hit.title ?? "새 대화")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                if hit.archived { ArchivedPill() }
                Spacer()
                if let date = Date(serverTimestamp: hit.createdAt) {
                    Text(date, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
            }
            Text(SearchHighlight.attributed(MarkdownPlain.text(hit.snippet), query: query))
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .lineLimit(2)
        }
        .padding(.vertical, 2)
    }
}

private struct ArchivedPill: View {
    var body: some View {
        Text("보관됨")
            .font(.caption2.weight(.medium))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Theme.chip, in: Capsule())
    }
}

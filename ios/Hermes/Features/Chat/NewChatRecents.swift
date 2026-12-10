// 구현 목적: 새 대화 화면(채팅 탭 `새 대화`·홈 입력 알약이 여는 같은 화면)의 빈 상태. 입력창 바로 위에 최근 대화 몇 개를
// `이어서 하기` 목록으로 두고, 누르면 그 대화를 연다. 첫 메시지를 보내면 사라지고 보통 대화 화면이 된다.
import SwiftUI

enum NewChatRecents {
    /// 목록에 보일 최대 줄 수. 화면 높이가 모자라면 뷰가 줄을 줄인다(ViewThatFits).
    static let limit = 3
    /// 새 대화 빈 화면의 시크릿 안내 한 줄(시안 2026-12-08).
    static let secretHint = "오른쪽 위 마스크 버튼으로 전환하면 기록·기억 없이 대화"

    /// 보관하지 않은 대화를 최근 활동 순으로 limit개. 지금 쓰는 새 대화 자리(draft)와 이 화면의 대화는 뺀다.
    static func pick(_ conversations: [Conversation], excluding chatId: String? = nil, limit: Int = limit) -> [Conversation] {
        Array(conversations
            .filter { !$0.isArchived && $0.chatId != ChatStore.draftChatId && $0.chatId != chatId }
            .sorted { $0.lastActiveAt > $1.lastActiveAt }
            .prefix(max(0, limit)))
    }
}

struct NewChatRecentsView: View {
    let recents: [Conversation]
    let onOpen: (String) -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        // 키보드가 올라와 자리가 좁으면 줄 수를 줄인다(제목·안내 줄이 잘리지 않게).
        ViewThatFits(in: .vertical) {
            ForEach(Array(stride(from: recents.count, through: 1, by: -1)), id: \.self) { count in
                content(Array(recents.prefix(count)))
            }
            // 한 줄도 들어가지 않으면(가로 화면·큰 글씨에 키보드) 목록을 숨긴다(내비게이션 막대 밑으로 넘치지 않게).
            Color.clear.frame(height: 0)
        }
        .frame(maxHeight: .infinity, alignment: .bottom)
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private func content(_ rows: [Conversation]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("이어서 하기")
                .accessibilityAddTraits(.isHeader)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.chatId) { index, conversation in
                    if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 14) }
                    row(conversation)
                }
            }
            .themeCard()
            Text("새로 물어보거나 위 대화를 눌러 이어서 하기")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.top, 4)
                .accessibilityIdentifier("newchat.hint")
            Text(NewChatRecents.secretHint)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .accessibilityIdentifier("newchat.secretHint")
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("newchat.recents")
    }

    private func row(_ conversation: Conversation) -> some View {
        let title = conversation.title ?? "새 대화"
        let preview = conversation.lastMessage.map(MarkdownPlain.text)
        let date = Date(serverTimestamp: conversation.lastActiveAt)
        return Button { onOpen(conversation.chatId) } label: {
            HStack(spacing: 12) {
                // 프로필을 지원하지 않는 서버면 기본 말풍선만 그린다.
                ProfileAvatarView(name: store.profileChatSupported ? conversation.profile : nil, size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                    if let preview, !preview.isEmpty {
                        Text(preview)
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if let date {
                    Text(date, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(AccessibilityText.row(title: title, subtitle: preview))
        .accessibilityValue(date?.formatted(.relative(presentation: .named)) ?? "")
        .accessibilityHint("이 대화 열기")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("newchat.recent")
    }
}

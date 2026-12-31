// 구현 목적: 카드 하나의 토론. 누가 누구에게 한 말인지와 통과를 순서대로 보이고, 아래에서 받는 사람을 골라 이어 말한다.
// Duo 가로에서는 결론 카드(RoomCardPanel)가 왼쪽 목록 자리에 서고 이 화면이 오른쪽에 선다.
import SwiftUI

struct RoomDiscussionView: View {
    @Environment(RoomStore.self) private var store
    @Environment(ChatStore.self) private var chats
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.roomDiscussionDocked) private var docked
    let roomId: String
    let cardId: String

    private var detail: RoomDetail? { store.details[roomId] }
    private var card: RoomCard? { detail?.cards.first { $0.cardId == cardId } }

    var body: some View {
        Group {
            if let detail, let card {
                let timeline = RoomPresentation.timeline(card)
                let waiting = (store.outgoing[roomId] ?? []).filter { $0.cardId == cardId }
                let own = card.replyPending.map(\.clientId) + waiting.map(\.clientId)
                RoomScroll(key: "\(roomId)/\(cardId)", ids: timeline.map(\.id) + own, own: Set(own), start: timeline.first?.id) {
                    ForEach(timeline) { item in
                        Group {
                            switch item {
                            case .opinion(let opinion):
                                RoomOpinionRow(opinion: opinion, room: detail.room, leadId: card.leadMemberId ?? detail.room.leadMemberId)
                            case .reply(_, let reply):
                                RoomUserBubble(text: reply.text)
                            }
                        }
                        .id(item.id)
                    }
                    RoomPendingList(pending: card.replyPending, cardId: cardId, roomId: roomId)
                    ForEach(waiting) { RoomOutgoingBubble(message: $0, roomId: roomId).id($0.clientId) }
                }
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    RoomComposer(room: detail.room, cards: detail.cards, discussion: card)
                }
            } else if detail != nil {
                ContentUnavailableView(RoomPresentation.goneDiscussion, systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(Theme.muted)
                    .frame(maxHeight: .infinity)
                    .accessibilityIdentifier("room.discussionGone")
            } else if store.failedLoads.contains(roomId) {
                RoomLoadFailed(roomId: roomId)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Theme.bg.ignoresSafeArea())
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                OfflineBanner(connection: chats.connection)
                MutationErrorBanner()
                RoomStaleBar(detail: detail)
            }
        }
        .navigationTitle("토론")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(docked)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 1) {
                    Text("토론").font(.headline).foregroundStyle(Theme.strong)
                    if let card { Text("의견 \(card.opinionCount)개").font(.caption2).foregroundStyle(Theme.muted) }
                }
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("room.discussionTitle")
            }
            if docked {
                ToolbarItem(placement: .topBarTrailing) {
                    CancelToolbarButton(label: "토론 닫기") { navigation.closeRoomDiscussion() }
                        .accessibilityIdentifier("room.discussionClose")
                }
            }
        }
        .toolbar(.hidden, for: .tabBar)
        .modifier(RoomPresence(roomId: roomId))
    }
}

/// 의견 한 줄. 통과는 작게 한 줄로만.
private struct RoomOpinionRow: View {
    let opinion: RoomCard.Opinion
    let room: Room
    let leadId: String?

    var body: some View {
        let member = room.member(opinion.memberId)
        if opinion.passed {
            HStack(spacing: 8) {
                RoomMemberAvatar(member: member, size: 20)
                Text("\(member?.name ?? "나간 참여자") 통과").font(.footnote).foregroundStyle(Theme.muted)
            }
            .padding(.leading, 7)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("room.passed")
        } else {
            HStack(alignment: .top, spacing: 12) {
                RoomMemberAvatar(member: member, size: 34)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        RoomMemberName(member: member, isLead: opinion.memberId == leadId)
                        if !targets.isEmpty {
                            Text("→ \(targets)").font(.footnote).foregroundStyle(Theme.muted).lineLimit(1)
                                .accessibilityLabel("\(targets)에게")
                        }
                    }
                    AssistantMarkdown(text: opinion.text ?? "", streaming: false, identifier: "room.opinion")
                        .foregroundStyle(Theme.text)
                        .contextMenu { RoomCopyButton(text: opinion.text ?? "") }
                }
            }
        }
    }

    private var targets: String { opinion.to.compactMap { room.member($0)?.name }.joined(separator: ", ") }
}

/// Duo 가로에서 토론을 여는 동안 왼쪽 목록 자리에 서는 결론 카드. 내비게이션 막대를 따로 두지 않는다
/// (막대가 둘이면 Duo 옆 레일이 오른쪽 화면의 버튼을 잃는다).
struct RoomCardPanel: View {
    @Environment(RoomStore.self) private var store
    @Environment(AppNavigation.self) private var navigation
    let roomId: String
    let cardId: String

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                Button { navigation.closeRoomDiscussion() } label: {
                    Image(systemName: "chevron.left")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Theme.strong)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("채팅 목록으로")
                .accessibilityIdentifier("room.panelBack")
                Text(store.room(roomId)?.name ?? "단체방").font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .padding(.top, 6)
            ScrollView {
                if let detail = store.details[roomId], let card = detail.cards.first(where: { $0.cardId == cardId }) {
                    RoomCardView(room: detail.room, card: card, onOpenDiscussion: nil).padding(16)
                }
            }
        }
        .frame(maxHeight: .infinity)
        .background(Theme.bg.ignoresSafeArea())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("room.panel")
    }
}

extension EnvironmentValues {
    /// Duo 가로에서 토론이 결론 카드 옆에 선다: 뒤로 대신 ✕로 닫는다.
    @Entry var roomDiscussionDocked = false
}

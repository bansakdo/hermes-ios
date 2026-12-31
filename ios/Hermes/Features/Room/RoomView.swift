// 구현 목적: 단체방 화면. 질문마다 카드 하나를 오래된 것부터 쌓고, 처음에는 마지막 카드의 머리(질문·결론 첫 문장)부터 보인다.
// 토론은 접어 두고 누르면 같은 경로(ChatRoute.roomDiscussion) 위에 연다: 한 칸이면 다음 화면, Duo 가로면 옆에 나란히.
import SwiftUI

struct RoomView: View {
    @Environment(RoomStore.self) private var store
    @Environment(ChatStore.self) private var chats
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.chatListButtonAction) private var listButtonAction
    let roomId: String
    @State private var showInfo = false
    @State private var viewWidth: CGFloat = 0
    @State private var sideInsets: (leading: CGFloat, trailing: CGFloat) = (0, 0)

    private var detail: RoomDetail? { store.details[roomId] }
    private var room: Room? { store.room(roomId) }

    var body: some View {
        content
            .background(Theme.bg.ignoresSafeArea())
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    OfflineBanner(connection: chats.connection)
                    MutationErrorBanner()
                    RoomStaleBar(detail: detail)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if let detail { RoomComposer(room: detail.room, cards: detail.cards) }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewWidth = $0 }
            .onGeometryChange(for: [CGFloat].self) { [$0.safeAreaInsets.leading, $0.safeAreaInsets.trailing] } action: {
                sideInsets = ($0[0], $0[1])
            }
            .navigationTitle(room?.name ?? "단체방")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbar }
            .toolbar(.hidden, for: .tabBar)
            .sheet(isPresented: $showInfo) {
                RoomInfoView(roomId: roomId).presentationBackground(Theme.bg)
            }
            .modifier(RoomPresence(roomId: roomId))
    }

    @ViewBuilder private var content: some View {
        if let detail {
            let waiting = store.outgoing[roomId] ?? []
            if detail.cards.isEmpty, waiting.isEmpty {
                ContentUnavailableView("질문 없음", systemImage: "bubble.left.and.bubble.right")
                    .foregroundStyle(Theme.muted)
                    .frame(maxHeight: .infinity)
            } else {
                RoomScroll(key: roomId, ids: detail.cards.map(\.cardId) + waiting.map(\.clientId), own: Set(waiting.map(\.clientId)),
                           start: detail.cards.last?.cardId ?? waiting.first?.clientId,
                           requested: requestedCard(detail), onRequestShown: navigation.roomCardShown) {
                    ForEach(detail.cards) { card in
                        RoomCardView(room: detail.room, card: card) { open(card) }.id(card.cardId)
                    }
                    ForEach(waiting) { RoomOutgoingBubble(message: $0, roomId: roomId).id($0.clientId) }
                }
            }
        } else if store.failedLoads.contains(roomId) {
            RoomLoadFailed(roomId: roomId)
        } else {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// 알림을 눌러 열었으면 그 카드. 아직 읽지 못한 카드면 nil이고, 읽히면 그때 옮긴다.
    private func requestedCard(_ detail: RoomDetail) -> String? {
        guard let request = navigation.roomCardRequest, request.roomId == roomId else { return nil }
        return detail.cards.contains { $0.cardId == request.cardId } ? request.cardId : nil
    }

    private func open(_ card: RoomCard) {
        navigation.openRoomDiscussion(roomId, cardId: card.cardId)
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            ChatListTitleRow(width: viewWidth, action: listButtonAction) {
                Button { showInfo = true } label: {
                    VStack(spacing: 2) {
                        Text(room?.name ?? "단체방").font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
                        if let room {
                            HStack(spacing: 5) {
                                RoomAvatarStack(members: Array(room.members.prefix(4)), size: 13, ring: Theme.bg)
                                Text("\(room.members.count)명").font(.caption2).foregroundStyle(Theme.muted)
                            }
                        }
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .disabled(room == nil)
                .accessibilityHint("단체방 정보 열기")
                .accessibilityIdentifier("room.navTitle")
            }
        }
        ToolbarItem(placement: .topBarTrailing) {
            Button { showInfo = true } label: {
                Image(systemName: "ellipsis")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Theme.strong)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .disabled(room == nil)
            .accessibilityLabel("단체방 정보")
            .accessibilityIdentifier("room.info")
        }
        .sharedBackgroundVisibility(ConversationListPresentation.hasSideRail(leadingInset: sideInsets.leading, trailingInset: sideInsets.trailing)
                                    ? .automatic : .hidden)
    }
}

/// 받아 둔 내용 없이 읽기에 실패했을 때.
struct RoomLoadFailed: View {
    @Environment(RoomStore.self) private var store
    let roomId: String

    var body: some View {
        ContentUnavailableView {
            Label("불러오기 실패", systemImage: "exclamationmark.bubble")
        } actions: {
            Button("다시 시도") { Task { await store.reload(roomId) } }.buttonStyle(SecondaryCapsuleButtonStyle())
        }
        .foregroundStyle(Theme.muted)
        .frame(maxHeight: .infinity)
    }
}

/// 아직 서버 카드에 나타나지 않은 내 글.
struct RoomOutgoingBubble: View {
    @Environment(RoomStore.self) private var store
    let message: RoomOutgoing
    let roomId: String

    var body: some View {
        switch message.state {
        case .sending:
            RoomPendingBubble(text: message.text, caption: RoomPresentation.pendingText(.sending))
        case .failed:
            RoomPendingBubble(text: message.text, caption: RoomPresentation.sendFailed, failed: true,
                              onRetry: { Task { await store.retry(message.clientId, in: roomId) } },
                              onCancel: { Task { await store.cancel(message.clientId, in: roomId) } })
        case .accepted(let pending):
            RoomPendingBubble(pending: pending, cardId: message.cardId, roomId: roomId, store: store)
        }
    }
}

/// 받은 내용이 오래됐을 때 위에 붙는 줄.
struct RoomStaleBar: View {
    let detail: RoomDetail?

    var body: some View {
        if let detail, detail.stale {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Image(systemName: "exclamationmark.circle").foregroundStyle(Theme.warn).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(RoomPresentation.slowServer).fontWeight(.semibold).foregroundStyle(Theme.warn)
                    if let text = RoomPresentation.syncedText(detail.syncedAt) {
                        Text(text).foregroundStyle(Theme.muted)
                    }
                }
            }
            .font(.subheadline)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .background(Theme.bg)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("room.stale")
        }
    }
}

/// 방이 화면에 있는 동안 열린 방으로 다시 읽고, 서버에 보는 중으로 알린다.
struct RoomPresence: ViewModifier {
    @Environment(RoomStore.self) private var store
    let roomId: String

    func body(content: Content) -> some View {
        content
            .onAppear { store.enter(roomId) }
            .onDisappear { store.leave(roomId) }
    }
}

/// 보던 자리를 RoomStore에 남기는 세로 스크롤. 배치가 바뀌어 새로 만들어지면 그 자리에서 이어지고, 처음이면 start가 맨 위에 오게 연다.
/// 끝에 새 줄이 생기면 마지막 줄을 보고 있었거나 내가 쓴 줄(own)일 때만 따라간다.
struct RoomScroll<Content: View>: View {
    @Environment(RoomStore.self) private var store
    @Environment(\.chatReadableWidth) private var readableWidth
    let key: String
    let ids: [String]
    var own: Set<String> = []
    let start: String?
    /// 알림이 가리킨 줄. 그리로 옮길 때까지 보던 자리보다 먼저다.
    var requested: String?
    var onRequestShown: (String) -> Void = { _ in }
    @ViewBuilder let content: () -> Content
    @State private var placed = false

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) { content() }
                    .scrollTargetLayout()
                    .padding(.horizontal)
                    .chatReadableWidth(readableWidth)
            }
            .contentMargins(.vertical, 16, for: .scrollContent)  // 여백을 스크롤 안쪽에 두어, 맨 위로 옮긴 줄이 막대에 붙지 않는다
            .scrollDismissesKeyboard(.interactively)
            .onScrollTargetVisibilityChange(idType: String.self, threshold: 0.1) { visible in
                guard placed, let top = ids.first(where: visible.contains) else { return }
                store.scrollAnchors[key] = top
            }
            .onAppear {
                guard !placed else { return }
                let target = requested ?? store.scrollAnchors[key] ?? start
                if let target { proxy.scrollTo(target, anchor: .top) }
                // 첫 배치가 끝나기 전의 보임 알림이 저장한 자리를 덮지 않게 한 박자 뒤부터 기록한다.
                DispatchQueue.main.async {
                    guard !placed else { return }
                    if let target { proxy.scrollTo(target, anchor: .top) }
                    placed = true
                    if let requested { finish(requested) }
                }
            }
            .onChange(of: requested) { _, id in
                guard let id else { return }
                placed = true
                DispatchQueue.main.async {  // 방금 읽힌 카드면 이 갱신이 놓인 뒤에야 옮길 수 있다
                    withAnimation { proxy.scrollTo(id, anchor: .top) }
                    finish(id)
                }
            }
            .onChange(of: ids) { old, new in
                guard placed, requested == nil, let last = new.last, last != old.last else { return }
                let anchor = store.scrollAnchors[key]
                guard own.contains(last) || anchor == nil || anchor == old.last else { return }
                withAnimation { proxy.scrollTo(last, anchor: own.contains(last) ? .bottom : .top) }
            }
        }
    }

    /// 옮긴 자리를 보던 자리로 남기고 요청을 끝낸다.
    private func finish(_ id: String) {
        store.scrollAnchors[key] = id
        onRequestShown(id)
    }
}

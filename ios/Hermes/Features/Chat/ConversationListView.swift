// 구현 목적: 대화 목록(제목·마지막 메시지·상대 시각)과 "새 대화" 진입. 연결이 끊기면 상단에 오프라인 배너.
// 배치는 ChatLayoutMode(ChatSplit.swift): 아이패드 regular면 두 칸(왼쪽 목록, 오른쪽 고른 대화), Duo 안쪽 화면이면 세로 떠 있는 목록·
// 가로 옆 목록, 그 밖(보통 아이폰·Duo 바깥 화면·아이패드 좁은 창)은 지금처럼 한 칸 스택이다.
import SwiftUI

enum ChatRoute: Hashable {
    case chat(String)
    case new
    case archived
    case message(chatId: String, messageId: String)
    /// 단체방.
    case room(String)
    /// 단체방 카드 하나의 토론. 늘 그 방 화면 위에 쌓인다.
    case roomDiscussion(roomId: String, cardId: String)
    /// 홈 알약·마이크가 연 화면: 새 대화(`.new`), 또는 그 화면이 `이어서 하기`로 바뀐 대화(`.chat`).
    /// 첫 메시지를 보내 그 대화가 되어도 경로 값은 그대로라 뒤로 가면 늘 홈 탭으로 간다.
    indirect case fromHome(ChatRoute)

    /// 뒤로 가면 홈 탭으로 가는 화면인지.
    var backGoesHome: Bool { if case .fromHome = self { true } else { false } }
    /// 새 대화 화면인지(채팅 탭에서 열었든 홈에서 열었든).
    var isNewChat: Bool { self == .new || self == .fromHome(.new) }
    /// 이 칸이 보이는 대화(새 대화·보관함이면 nil).
    var chatId: String? {
        switch self {
        case .chat(let id), .message(let id, _): id
        case .fromHome(let inner): inner.chatId
        case .new, .archived, .room, .roomDiscussion: nil
        }
    }
    /// 이 칸이 보이는 단체방.
    var roomId: String? {
        switch self {
        case .room(let id), .roomDiscussion(let id, _): id
        default: nil
        }
    }
}

struct ConversationListView: View {
    @Environment(ChatStore.self) private var store
    @Environment(RoomStore.self) private var rooms
    @Environment(AppNavigation.self) private var navigation
    @Environment(VoiceCallController.self) private var calls
    @Environment(AppSettings.self) private var settings
    @State private var actions = ConversationActionState()
    @State private var query = ""
    @State private var results: SearchResults?
    @State private var isSearching = false
    @State private var selecting = false
    @State private var selection = ConversationSelection()
    @State private var confirmingBulkDelete = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// 두 칸 화면의 목록 칸 접기·펼치기(처음에는 가로·세로 모두 펼침). 아이패드 두 칸에서만 쓴다.
    @State private var columns: NavigationSplitViewVisibility = .all
    /// 채팅 탭이 든 창의 크기(안전 영역 포함). 배치(ChatLayoutMode)를 정한다.
    @State private var windowSize: CGSize = .zero
    /// 채팅 탭 내용 폭(옆 레일 같은 안전 영역 제외). 떠 있는 목록 폭을 정한다.
    @State private var contentWidth: CGFloat = 0
    /// Duo 안쪽 화면 세로: 떠 있는 목록이 열려 있는지(대화를 고르거나 뒤 막을 누르면 닫힌다).
    @State private var overlayListOpen = false
    /// Duo 안쪽 화면 가로: 경계를 끄는 동안의 가로 이동(끌기 시작 폭은 저장한 폭). 놓거나 취소되면(회전·백그라운드·끼어들기)
    /// 비운다. 배치가 바뀌거나 앱이 비활성이 되어도 비운다.
    @State private var dragTranslation: CGFloat?
    /// 경계 손잡이 눌림 영역(창 좌표). 경계 끌기가 이 안에서 시작할 때만 받는다.
    @State private var dividerHandleFrame: CGRect = .zero
    /// 가로에서 목록을 접은 직후 제목 줄 `채팅 목록 펼치기` 원으로 VoiceOver 초점을 옮기는 요청(잠시 뒤 비운다).
    @State private var listButtonFocusRequest: UUID?
    @Environment(\.scenePhase) private var scenePhase
    /// 떠 있는 목록이 열리면 VoiceOver 초점을 목록 제목으로 옮긴다.
    @AccessibilityFocusState private var listTitleFocused: Bool

    private var searchActive: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// 배치: 아이패드 두 칸, Duo 안쪽 화면(세로 떠 있는 목록·가로 옆 목록), 그 밖 한 칸. 상태(검색어·선택 모드)는 이 화면이 들고 있어
    /// 배치가 바뀌어도 남는다.
    private var mode: ChatLayoutMode {
        ChatLayoutMode.mode(isPad: UIDevice.current.userInterfaceIdiom == .pad, horizontalSizeClass: sizeClass, windowSize: windowSize)
    }

    /// 한 칸이 아니면 모두 두 칸 경로 규칙(첫 칸 = 고른 화면)을 쓴다.
    private var isSplit: Bool { mode.isTwoPane }

    var body: some View {
        Group {
            // 홈에서 보낼 때마다 오르는 세대(chatEpoch)는 대화 쪽에만 건다: 두 칸이면 왼쪽 목록(스크롤)은 그대로 둔다.
            switch mode {
            case .split: splitLayout
            case .overlay, .docked: duoLayout  // 같은 자리라 돌려도(세로 ⇄ 가로) 대화 화면을 새로 만들지 않는다
            case .single: stackLayout.id(navigation.chatEpoch)
            }
        }
        .onGeometryChange(for: CGSize.self) { proxy in
            CGSize(width: proxy.size.width + proxy.safeAreaInsets.leading + proxy.safeAreaInsets.trailing,
                   height: proxy.size.height + proxy.safeAreaInsets.top + proxy.safeAreaInsets.bottom)
        } action: { windowSize = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { contentWidth = $0 }
        // 한 칸 ⇄ 두 칸이 바뀌면 화면이 새로 만들어진다: AppNavigation이 미뤄 둔 경로 바꾸기(새 대화가 된 화면)를 이때 한다.
        .onChange(of: isSplit, initial: true) { _, split in navigation.isSplit = split }
        .onChange(of: navigation.chatPath) { _, path in rooms.keepScrollAnchors(for: path) }
    }

    /// 한 칸(좁은 화면): 지금까지와 같은 스택. 경로 전체가 목록 위에 쌓인다.
    private var stackLayout: some View {
        @Bindable var navigation = navigation
        return NavigationStack(path: $navigation.chatPath) {
            listScreen
                .navigationDestination(for: ChatRoute.self) { route in
                    // 경로 한 칸이 다른 대화로 바뀌어도(홈에서 대화를 열 때 `[.chat(B)]` → `[.chat(A)]`) 같은 칸이라 뷰 정체성이
                    // 그대로여서 ChatView의 @State(chatId·초안·스크롤)가 앞 대화 것으로 남는다. 경로 값을 정체성으로 묶어 새로 만든다.
                    destination(route).id(route)
                }
        }
    }

    /// 두 칸(아이패드): 왼쪽 목록, 오른쪽은 경로 첫 칸(고른 화면)과 그 위 스택. 같은 chatPath를 나눠 쓴다(ChatSplitPath).
    private var splitLayout: some View {
        NavigationSplitView(columnVisibility: $columns) {
            listScreen
                .environment(\.chatSplitSelection, ChatSplitSelection(path: navigation.chatPath))
                .navigationSplitViewColumnWidth(min: ChatSplitPath.sidebarMinWidth, ideal: ChatSplitPath.sidebarWidth,
                                                max: ChatSplitPath.sidebarMaxWidth)
        } detail: {
            detailColumn(listButton: nil)
        }
        .navigationSplitViewStyle(.balanced)
        .background(Theme.bg.ignoresSafeArea())
        // 열린 대화의 보관·삭제가 서버에서 확인되면 AppNavigation.conversationRemoved가 오른쪽 칸을 고친다(실패하면 그대로).
    }

    /// Duo 안쪽 화면(compact라 NavigationSplitView가 접히므로 직접 짠다). 가로: 왼쪽에 목록(기본 260pt, 경계를 끌어 220~400pt)을
    /// 붙인 두 칸. 목록 머리의 원이나 최소보다 60pt 넘게 끌어 좁히면 접히고, 접히면 대화 화면 제목 줄의 `채팅 목록` 원이나 왼쪽
    /// 가장자리 쓸기로 다시 붙는다(폭·접힘은 설정에 저장).
    /// 세로: 대화가 먼저이고 왼쪽 위 `채팅 목록` 버튼(또는 왼쪽 가장자리 쓸기)이 왼쪽 가장자리에 붙은 떠 있는 목록을 연다(뒤는 막으로
    /// 어둡게, 막이나 대화를 누르면 닫힘). 고른 대화가 없으면 내용 폭 전체의 그냥 목록이다(ChatLayoutMode.overlayList).
    /// 대화 칸은 두 방향에서 같은 자리라 돌려도 그대로 이어진다.
    private var duoLayout: some View {
        let docked = mode == .docked
        // 토론을 열면 왼쪽에 목록 대신 그 결론 카드가 선다. 목록은 뒤에 그대로 두어 닫으면 보던 자리다.
        let discussion = ChatSplitPath.dockedDiscussion(navigation.chatPath, mode: mode)
        // 고른 대화가 없으면(빈 상태에는 제목 줄 원이 없다) 접어 두었어도 목록을 붙여 보인다(세로의 `목록부터`와 같은 규칙).
        let collapsed = docked && settings.dockedListCollapsed && !navigation.chatPath.isEmpty
        let overlayList = ChatLayoutMode.overlayList(mode: mode, pathIsEmpty: navigation.chatPath.isEmpty, isOpen: overlayListOpen)
        let overlayShown = overlayList != .hidden
        let listButton: ChatListButtonAction? = if discussion != nil {
            nil
        } else if collapsed {
            ChatListButtonAction(label: "채팅 목록 펼치기") { setDockedListCollapsed(false) }
        } else if !docked && !overlayShown {
            ChatListButtonAction(label: "채팅 목록") { overlayListOpen = true }
        } else {
            nil
        }
        // 가장자리 쓸기는 오른쪽 칸 스택이 비었을 때(맨 아래 화면)만: 위 화면에서는 시스템 뒤로 쓸기를 그대로 둔다.
        let edgeSwipe = listButton != nil && ChatSplitPath.detail(navigation.chatPath).isEmpty
        return HStack(spacing: 0) {
            if docked && (!collapsed || discussion != nil) {
                ZStack {
                    if !collapsed {
                        listColumn
                            .opacity(dragWouldCollapse ? 0.5 : 1)  // 이대로 놓으면 접힌다
                            .accessibilityHidden(discussion != nil)
                    }
                    if let discussion { RoomCardPanel(roomId: discussion.roomId, cardId: discussion.cardId) }
                }
                .frame(width: discussion == nil ? displayedDockedListWidth
                       : ChatLayoutMode.clampedDockedListWidth(ChatLayoutMode.dockedCardWidth, contentWidth: contentWidth))
                .transition(.move(edge: .leading))
                if discussion == nil {
                    dockedDivider
                        .zIndex(1)  // 손잡이 눌림 영역(44pt)이 대화 칸 위로 겹친다
                } else {
                    Rectangle().fill(Theme.hairline).frame(width: ChatLayoutMode.dockedDividerWidth).ignoresSafeArea()
                }
            }
            detailColumn(listButton: listButton, hidden: overlayShown)  // 목록이 열려 있으면 목록이 그 자리를 덮으므로 숨긴다
                .environment(\.roomDiscussionDocked, discussion != nil)
                .gesture(ChatListEdgeSwipe(isEnabled: edgeSwipe) { listButton?.run() })
        }
        .gesture(dividerDrag)
        .onChange(of: mode) { _, _ in dragTranslation = nil }
        .onChange(of: scenePhase) { _, phase in if phase != .active { dragTranslation = nil } }
        // 떠 있는 목록이 열려 있는 동안 뒤 대화는 VoiceOver에서 숨긴다(초점이 막 뒤로 새지 않게).
        .accessibilityHidden(overlayShown)
        .overlay(alignment: .leading) {
            if overlayList == .full {
                // 고른 대화가 없으면 한 칸 목록 화면처럼 내용 폭 전체의 목록(빈 상태를 덮는다). 막·그림자·모달 없음.
                listColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Theme.bg.ignoresSafeArea())
                    .transition(.move(edge: .leading))
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("chatList.full")
            } else if overlayList == .floating {
                ZStack(alignment: .leading) {
                    Theme.scrim
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture { overlayListOpen = false }
                        .accessibilityLabel("채팅 목록 닫기")
                        .accessibilityAddTraits(.isButton)
                        .accessibilityIdentifier("chatList.scrim")
                        .transition(.opacity)
                    listColumn
                        .frame(width: ChatLayoutMode.overlayListWidth(windowWidth: contentWidth))
                        .clipped()
                        .background {
                            Theme.bg.ignoresSafeArea().shadow(color: Theme.scrim, radius: 16, x: 4, y: 0)
                        }
                        .transition(.move(edge: .leading))
                        .accessibilityElement(children: .contain)
                        .accessibilityAddTraits(.isModal)
                        .accessibilityAction(.escape) { overlayListOpen = false }  // 두 손가락 문지르기로 닫기
                        .accessibilityIdentifier("chatList.overlay")
                }
            }
        }
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: overlayList)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: collapsed)
        .animation(reduceMotion ? nil : .snappy(duration: 0.25), value: discussion?.cardId)
        .background(Theme.bg.ignoresSafeArea())
        // 대화를 고르거나 새 대화를 열면(경로가 바뀌면) 떠 있는 목록을 닫는다.
        .onChange(of: navigation.chatPath) { _, _ in overlayListOpen = false }
        .onChange(of: overlayShown) { _, shown in
            guard shown else { return }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(300))  // 밀려 들어오는 전환 뒤에 옮긴다
                listTitleFocused = true
            }
        }
    }

    /// 가로 옆 목록 폭: 저장한 폭을 지금 내용 폭에 맞춰 자른 값(대화 칸 최소 320pt를 남긴다).
    private var dockedListWidth: CGFloat {
        ChatLayoutMode.clampedDockedListWidth(CGFloat(settings.dockedListWidth), contentWidth: contentWidth)
    }

    /// 지금 보이는 목록 폭: 끄는 중이면 저장한 폭 + 이동을 최소~최대로 자른 값.
    private var displayedDockedListWidth: CGFloat {
        guard let dx = dragTranslation else { return dockedListWidth }
        return ChatLayoutMode.clampedDockedListWidth(dockedListWidth + dx, contentWidth: contentWidth)
    }

    /// 끄는 중 이대로 놓으면 접히는지(목록·손잡이를 흐리게 해 알린다).
    private var dragWouldCollapse: Bool {
        guard let dx = dragTranslation else { return false }
        return ChatLayoutMode.dockedDragWouldCollapse(proposedWidth: dockedListWidth + dx, canCollapse: !navigation.chatPath.isEmpty)
    }

    /// 접으면 VoiceOver 초점을 제목 줄 `채팅 목록 펼치기` 원으로, 펼치면 목록 제목 `채팅`으로 옮긴다.
    private func setDockedListCollapsed(_ collapsed: Bool) {
        settings.dockedListCollapsed = collapsed
        let request = collapsed ? UUID() : nil
        listButtonFocusRequest = request
        Task { @MainActor in
            if collapsed {
                try? await Task.sleep(for: .seconds(1))
                if listButtonFocusRequest == request { listButtonFocusRequest = nil }  // 나중에 다시 나타날 때 초점을 뺏지 않게
            } else {
                try? await Task.sleep(for: .milliseconds(300))  // 목록이 밀려 들어오는 전환 뒤에 옮긴다
                listTitleFocused = true
            }
        }
    }

    /// 가로 목록과 대화 칸 사이 경계(보이는 선 1pt)와 가운데 손잡이(세로 알약). 손잡이를 끌어 목록 폭을 바꾼다(ChatListDividerDrag,
    /// duoLayout에 건다): 끄는 동안 선과 알약이 강조색, 폭은 최소~최대 안에서 따라오고, 이대로 놓으면 접히는 자리(최소보다 60pt 넘게
    /// 좁힘)면 목록과 알약을 흐리게 해 미리 알린다. 눌림 영역은 폭 44pt·높이 120pt(손잡이 둘레). VoiceOver는 조절 요소(위·아래 쓸기 20pt).
    private var dockedDivider: some View {
        let dragging = dragTranslation != nil
        let width = displayedDockedListWidth
        return Rectangle()
            .fill(dragging && !dragWouldCollapse ? Theme.accent : Theme.hairline)
            .frame(width: ChatLayoutMode.dockedDividerWidth)
            .ignoresSafeArea()
            .overlay {
                Capsule()
                    .fill(dragWouldCollapse ? Theme.muted : dragging ? Theme.accent : Theme.muted.opacity(0.5))
                    .frame(width: 5, height: 44)
                    .frame(width: 44, height: 120)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { dividerHandleFrame = $0 }
                    .accessibilityElement()
                    .accessibilityLabel("목록 폭")
                    .accessibilityValue("\(Int(width))포인트")
                    .accessibilityAdjustableAction { direction in
                        let step = ChatLayoutMode.dockedListAccessibilityStep
                        let next: CGFloat
                        switch direction {
                        case .increment: next = width + step
                        case .decrement: next = width - step
                        @unknown default: return
                        }
                        settings.dockedListWidth = Double(ChatLayoutMode.clampedDockedListWidth(next, contentWidth: contentWidth))
                    }
                    .accessibilityIdentifier("chatList.resizeHandle")
            }
    }

    /// 경계 끌기: 끄는 동안 이동만 들고 있다가 놓을 때 저장한다. 고른 대화가 없으면(목록을 강제로 보임) 접지 않고 최소 폭.
    private var dividerDrag: ChatListDividerDrag {
        ChatListDividerDrag(handleFrame: dividerHandleFrame, isEnabled: mode == .docked && ChatSplitPath.dockedDiscussion(navigation.chatPath, mode: mode) == nil && !(settings.dockedListCollapsed && !navigation.chatPath.isEmpty),
                            onChange: { dragTranslation = $0 },
                            onEnd: { dx in
                                dragTranslation = nil
                                switch ChatLayoutMode.dockedDragEnd(proposedWidth: dockedListWidth + dx, contentWidth: contentWidth,
                                                                    canCollapse: !navigation.chatPath.isEmpty) {
                                case .collapse: setDockedListCollapsed(true)
                                case .width(let w): settings.dockedListWidth = Double(w)
                                }
                            },
                            onCancel: { dragTranslation = nil })
    }

    /// Duo 안쪽 화면의 목록 칸. 행은 경로를 바꾸는 버튼(ChatRouteLink)이다.
    private var listColumn: some View {
        listPanel
            .environment(\.chatSplitSelection, ChatSplitSelection(path: navigation.chatPath))
    }

    /// 오른쪽(대화) 칸: 경로 첫 칸 화면과 그 위 스택. listButton이면 맨 아래 화면의 제목 줄 왼쪽 끝에 `채팅 목록` 원(Duo 세로,
    /// 가로 접힘). 막대 버튼 자리(topBarLeading)는 Duo가 오른쪽 옆 레일로 옮기므로 제목(principal) 줄 안에 둔다(ChatListTitleRow).
    private func detailColumn(listButton: ChatListButtonAction?, hidden: Bool = false) -> some View {
        NavigationStack(path: detailPath) {
            detailRoot
                // 떠 있는 목록이 덮고 있으면 VoiceOver에서 숨긴다(스택 안 화면까지 닿게 루트 화면에도 건다).
                .accessibilityHidden(hidden)
                .environment(\.chatListButtonAction, listButton)
                .environment(\.chatListButtonFocusRequest, listButtonFocusRequest)
                .navigationDestination(for: ChatRoute.self) { route in destination(route).id(route) }
        }
        .id(navigation.chatEpoch)
        .environment(\.chatReadableWidth, ChatSplitPath.readableWidth)
    }

    /// 오른쪽 칸 맨 아래 화면: 고른 화면, 없으면 빈 상태. 정체성은 splitRootID라 새 대화 화면이 대화가 되어 첫 칸 값이
    /// `.new` → `.chat(id)`로 바뀌어도 같은 ChatView를 이어 쓴다(다른 화면을 고르면 새로 만든다).
    private var detailRoot: some View {
        Group {
            if let first = ChatSplitPath.selection(navigation.chatPath) {
                destination(first)
            } else {
                ChatSplitEmptyView { openNewChat() }
            }
        }
        .id(navigation.splitRootID)
    }

    /// 오른쪽 칸 스택(경로의 둘째 칸부터). 뒤로·밀기로 바뀐 값은 chatPath에 다시 써서 홈으로 돌아가기 판단도 한 칸 화면과 같다.
    private var detailPath: Binding<[ChatRoute]> {
        Binding(get: { ChatSplitPath.detail(navigation.chatPath) },
                set: { navigation.chatPath = ChatSplitPath.replacingDetail(navigation.chatPath, with: $0) })
    }

    /// `새 대화`(＋·빈 상태 버튼): 한 칸이면 목록 위에 쌓고, 두 칸이면 오른쪽 칸을 새 대화 화면으로 바꾼다.
    private func openNewChat() {
        if isSplit { navigation.selectInSplit(.new) } else { navigation.chatPath.append(.new) }
    }

    /// 대화 목록 화면(한 칸의 맨 처음 화면, 두 칸의 왼쪽 칸). 제목·검색창·도구 막대는 내비게이션 막대에 둔다.
    private var listScreen: some View {
        listBody.modifier(ListNavigationChrome(view: self))
    }

    /// Duo 안쪽 화면의 목록 패널(떠 있는 목록·옆 목록). 자기 내비게이션 스택을 두지 않고 제목·버튼·검색창을 직접 그린다:
    /// 내비게이션 막대가 둘이 되면 Duo의 옆 레일 도구 막대가 대화 화면 버튼(··· 등)을 잃는다(시뮬레이터에서 확인).
    private var listPanel: some View {
        VStack(spacing: 0) {
            panelHeader
            if !selecting { panelSearchField }
            listBody
        }
        .background(Theme.bg.ignoresSafeArea())
    }

    /// 선택 모드에는 단체방이 보이지 않으므로 `단체방` 칩도 없다(고른 채였으면 `전체`가 된다).
    private var filterChips: [ConversationProfileFilter.Chip] {
        ConversationProfileFilter.chips(store.conversations, profiles: store.profiles, roomCount: selecting ? 0 : rooms.rooms.count)
    }

    /// 목록에 보이는 대화(프로필 거르기 반영).
    private var visibleConversations: [Conversation] {
        ConversationProfileFilter.apply(store.conversations, ConversationProfileFilter.resolve(settings.chatProfileFilter, chips: filterChips))
    }

    /// 선택 모드 제목.
    private var selectingTitle: String { selection.count == 0 ? "대화 선택" : "\(selection.count)개 선택됨" }

    /// 목록 본문(검색 결과·목록·안내·알림 띠·선택 막대·대화 동작). 내비게이션 막대와 무관한 부분.
    private var listBody: some View {
        let chips = filterChips
        let filter = ConversationProfileFilter.resolve(settings.chatProfileFilter, chips: chips)
        let visible = ConversationProfileFilter.apply(store.conversations, filter)
        let sections = ConversationListPresentation.sections(visible)
        // 선택 모드의 묶음 동작(고정·보관·삭제)은 대화에만 있어 그동안 단체방은 숨긴다.
        let shownRooms = selecting ? [] : RoomListMerge.visible(rooms.rooms, filter: filter)
        let recent = RoomListMerge.entries(sections.recent, rooms: shownRooms)
        return Group {
            if searchActive {
                SearchResultsView(query: query, results: filtered(results, filter), isSearching: isSearching,
                                  filterBar: filterBar(chips, filter))
            } else {
            List {
                if let bar = filterBar(chips, filter) {
                    Section { bar.profileFilterRow() }.listSectionSpacing(4)
                }
                if sections.pinned.isEmpty {
                    ForEach(recent) { entry($0) }
                } else {
                    Section { ForEach(sections.pinned) { row($0) } } header: { SectionLabel("고정됨") }
                    Section { ForEach(recent) { entry($0) } } header: { SectionLabel("최근") }
                }
                if store.archivedCount > 0, !selecting {
                    ChatRouteLink(.archived) {
                        HStack(spacing: 10) {
                            Image(systemName: "archivebox").foregroundStyle(Theme.muted)
                            Text("보관함").foregroundStyle(Theme.strong)
                            Spacer()
                            Text("\(store.archivedCount)").foregroundStyle(Theme.muted)
                        }
                        .frame(minHeight: 44)
                    }
                    .listRowSeparatorTint(Theme.hairline)
                    .accessibilityIdentifier("conversations.archived")
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .overlay {
                // 모두 보관했으면 보관함 행이 남아 있으니 빈 화면 안내로 덮지 않는다.
                if !shownRooms.isEmpty {
                    EmptyView()
                } else if visible.isEmpty, !store.conversations.isEmpty {
                    ContentUnavailableView(ConversationProfileFilter.emptyText, systemImage: "bubble.left.and.bubble.right")
                        .foregroundStyle(Theme.muted)
                } else if store.conversations.isEmpty, store.archivedCount == 0, store.connection != .connected {
                    ProgressView()
                } else if store.conversations.isEmpty, store.archivedCount == 0 {
                    ContentUnavailableView {
                        Label("대화 없음", systemImage: "bubble.left.and.bubble.right")
                    } description: {
                        Text("Hermes에게 새 대화를 걸어 보세요.")
                    } actions: {
                        Button("새 대화") { openNewChat() }
                            .buttonStyle(PrimaryCapsuleButtonStyle())
                    }
                }
            }
            }
            }
            .task(id: query) { await runSearch() }
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    OfflineBanner(connection: store.connection)
                    MutationErrorBanner()
                }
            }
            .onChange(of: visible.map(\.chatId)) { _, ids in
                if selecting { selection.ids.formIntersection(ids) }
            }
            .conversationDialogs($actions)
            .bulkDeleteConfirmation(isPresented: $confirmingBulkDelete, count: selection.count) {
                runBulk(.delete)
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if selecting { selectionBar }
            }
            .toolbar(selecting ? .hidden : .automatic, for: .tabBar)
            .onChange(of: navigation.tab) { _, tab in if tab != .chat { endSelecting() } }
            .onChange(of: navigation.chatPath) { _, path in if !path.isEmpty { endSelecting() } }
            .onChange(of: store.conversations) { _, list in
                guard selecting else { return }
                if list.isEmpty { endSelecting() } else { selection.ids.formIntersection(list.map(\.chatId)) }
            }
            .refreshable {
                await store.refresh()
                await rooms.refresh()
            }
            .task { await store.refresh() }
            .task { await rooms.refresh() }
            .task { await store.loadProfiles() }
    }

    /// 목록 패널 머리: 평소 `채팅` 제목·`선택`·`새 대화`, 선택 모드면 `전체 선택`·제목·✓(내비게이션 막대와 같은 동작).
    private var panelHeader: some View {
        let visible = visibleConversations
        return HStack(spacing: 8) {
            if selecting {
                let all = !visible.isEmpty && selection.count == visible.count
                Button(all ? "전체 해제" : "전체 선택") {
                    if all { selection.clear() } else { selection.selectAll(visible) }
                }
                .tint(Theme.primary)
                .accessibilityIdentifier("conversations.selectAll")
                Spacer(minLength: 4)
                Text(selectingTitle).font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
                Spacer(minLength: 4)
                ConfirmToolbarButton(label: "완료") { endSelecting() }
                    .accessibilityIdentifier("conversations.selectDone")
            } else {
                Text("채팅")
                    .font(.title.bold())
                    .foregroundStyle(Theme.strong)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($listTitleFocused)
                Spacer(minLength: 4)
                if mode == .docked && !navigation.chatPath.isEmpty {  // 고른 대화가 없으면 접지 않는다(빈 상태에는 펼칠 원이 없다)
                    ChatListButton(label: "채팅 목록 접기", identifier: "chatList.collapse") { setDockedListCollapsed(true) }
                }
                if !visible.isEmpty && !searchActive {
                    Button("선택") { beginSelecting(nil) }
                        .tint(Theme.primary)
                        .frame(minHeight: 44)
                        .accessibilityIdentifier("conversations.select")
                }
                Button("새 대화", systemImage: "square.and.pencil") { openNewChat() }
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .tint(Theme.primary)
                    .frame(minWidth: 44, minHeight: 44)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    /// 목록 패널 검색창(내비게이션 막대의 `대화 검색`과 같은 검색어).
    private var panelSearchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Theme.muted).accessibilityHidden(true)
            TextField("대화 검색", text: $query)
                .textFieldStyle(.plain)
                .foregroundStyle(Theme.strong)
                .submitLabel(.search)
                .accessibilityIdentifier("conversations.searchField")
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .foregroundStyle(Theme.muted)
                    .accessibilityLabel("검색어 지우기")
            }
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 36)
        .background(Theme.chip, in: Capsule())
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }
}

/// 한 칸·아이패드 두 칸 목록의 내비게이션 막대 부분(제목·검색창·도구 막대).
private struct ListNavigationChrome: ViewModifier {
    let view: ConversationListView

    func body(content: Content) -> some View {
        view.navigationChrome(content)
    }
}

extension ConversationListView {
    fileprivate func navigationChrome(_ content: some View) -> some View {
        let visible = visibleConversations
        return content
            .conversationSearch($query, enabled: !selecting)
            // 검색창을 항상 보이게(.always) 하면 iOS 26은 제목을 인라인으로 고정한다(.large도 무시된다).
            // .automatic이면 큰 제목은 돌아오지만 검색창이 당겨야 보여서 항상 보이는 검색창을 택했다.
            .navigationTitle(selecting ? selectingTitle : "채팅")
            .navigationBarTitleDisplayMode(selecting ? .inline : .automatic)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .topBarLeading) {
                        let all = !visible.isEmpty && selection.count == visible.count
                        Button(all ? "전체 해제" : "전체 선택") {
                            if all { selection.clear() } else { selection.selectAll(visible) }
                        }
                        .tint(Theme.primary)
                        .accessibilityIdentifier("conversations.selectAll")
                    }
                    ConfirmToolbarItem(placement: .topBarTrailing, label: "완료", identifier: "conversations.selectDone") { endSelecting() }
                } else {
                    if !visible.isEmpty && !searchActive {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("선택") { beginSelecting(nil) }
                                .tint(Theme.primary)
                                .accessibilityIdentifier("conversations.select")
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("새 대화", systemImage: "square.and.pencil") { openNewChat() }
                            .tint(Theme.primary)
                    }
                }
            }
    }
}

extension ConversationListView {
    /// 입력창의 음성 통화 버튼: 통화 화면을 연다(이미 통화 중이면 그 통화로 돌아간다).
    func startVoiceCall(_ start: VoiceCallStart) { calls.start(start) }

    /// 경로 한 칸의 화면. 홈에서 연 화면(`.fromHome`)은 안쪽 화면과 같고 뒤로 버튼만 홈 탭으로 간다.
    @ViewBuilder
    /// 대화 화면(새 대화·대화·검색 이동)은 ChatView 호출 하나로 그린다: 두 칸 오른쪽 칸 맨 아래의 새 대화 화면이 대화가 되어 경로가
    /// `.new` → `.chat(id)`로 바뀌어도 같은 분기라 같은 ChatView가 이어진다(자동 연결 알림·입력창 초점·통화 연결 유지).
    private func destination(_ route: ChatRoute) -> some View {
        if case .room(let id) = route {
            RoomView(roomId: id)
        } else if case .roomDiscussion(let id, let cardId) = route {
            RoomDiscussionView(roomId: id, cardId: cardId)
        } else if let screen = ChatScreen(route) {
            ChatView(chatId: screen.chatId, focusMessageId: screen.focusMessageId, backGoesHome: screen.backGoesHome,
                     onStartCall: startVoiceCall)
        } else {
            ArchivedListView()
        }
    }

    private func filterBar(_ chips: [ConversationProfileFilter.Chip],
                           _ filter: ConversationProfileFilter.Selection) -> ProfileFilterBar? {
        chips.isEmpty ? nil : ProfileFilterBar(chips: chips, selected: filter, idPrefix: "conversations") {
            settings.chatProfileFilter = $0.raw
        }
    }

    /// 검색 결과에도 프로필 거르기를 건다(결과가 아직 없으면 그대로 nil).
    private func filtered(_ results: SearchResults?, _ filter: ConversationProfileFilter.Selection) -> SearchResults? {
        results.map { found in
            ConversationProfileFilter.apply(found, filter) {
                SearchResultsView.profile(of: $0, results: found, known: store.conversation)
            }
        }
    }

    /// 입력 300ms 뒤 검색한다. 검색어가 바뀌면 이 작업이 취소되므로 앞선 요청의 결과는 쓰지 않는다.
    private func runSearch() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            results = nil
            isSearching = false
            return
        }
        isSearching = true
        try? await Task.sleep(for: .milliseconds(300))
        guard !Task.isCancelled else { return }
        let found = await store.search(q)
        guard !Task.isCancelled else { return }
        results = found ?? SearchResults(conversations: [], messages: [])
        isSearching = false
    }

    @ViewBuilder
    private func entry(_ entry: ChatListEntry) -> some View {
        switch entry {
        case .chat(let conversation): row(conversation)
        case .room(let room):
            ChatRouteLink(.room(room.roomId)) { RoomRow(room: room) }
                .listRowSeparatorTint(Theme.hairline)
                .accessibilityIdentifier("room.row")
        }
    }

    @ViewBuilder
    private func row(_ conversation: Conversation) -> some View {
        if selecting {
            let checked = selection.ids.contains(conversation.chatId)
            Button { selection.toggle(conversation.chatId) } label: {
                HStack(spacing: 12) {
                    Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(checked ? Theme.accent : Theme.muted)
                        .accessibilityIdentifier("conversation.check")
                    ConversationRow(conversation: conversation)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(Theme.bg)
            .listRowSeparatorTint(Theme.hairline)
            .accessibilityIdentifier("conversation.row")
            .accessibilityAddTraits(checked ? .isSelected : [])
        } else {
            ChatRouteLink(.chat(conversation.chatId)) {
                ConversationRow(conversation: conversation)
            }
            .listRowSeparatorTint(Theme.hairline)
            .accessibilityIdentifier("conversation.row")
            .conversationRowActions(conversation, mode: .active, state: $actions, onSelect: { beginSelecting($0) })
        }
    }

    private func beginSelecting(_ first: Conversation?) {
        query = ""
        selection = ConversationSelection()
        if let first { selection.toggle(first.chatId) }
        selecting = true
    }

    private func endSelecting() {
        selecting = false
        selection = ConversationSelection()
        confirmingBulkDelete = false
    }

    private func runBulk(_ action: BulkAction) {
        let ids = store.conversations.map(\.chatId).filter(selection.ids.contains)
        endSelecting()
        Task { _ = await store.bulk(action, ids: ids) }
    }

    private var selectedConversations: [Conversation] {
        store.conversations.filter { selection.ids.contains($0.chatId) }
    }

    private var selectionBar: some View {
        let empty = selection.count == 0
        let unpin = ConversationSelection.pinAction(for: selectedConversations) == .unpin
        return HStack(spacing: 0) {
            barButton(unpin ? "고정 해제" : "고정", unpin ? "pin.slash" : "pin", Theme.strong, id: "selection.pin") {
                runBulk(unpin ? .unpin : .pin)
            }
            barButton("보관", "archivebox", Theme.strong, id: "selection.archive") { runBulk(.archive) }
            barButton("삭제", "trash", Theme.destructive, id: "selection.delete") { confirmingBulkDelete = true }
        }
        .disabled(empty)
        .padding(.top, 6)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func barButton(_ title: String, _ icon: String, _ color: Color, id: String,
                           action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 2) {
                Image(systemName: icon).font(.title3)
                Text(title).font(.caption)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .foregroundStyle(color)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

private extension View {
    /// 선택 모드에서는 검색창을 숨긴다.
    @ViewBuilder
    func conversationSearch(_ query: Binding<String>, enabled: Bool) -> some View {
        if enabled {
            searchable(text: query, placement: .navigationBarDrawer(displayMode: .always), prompt: "대화 검색")
        } else {
            self
        }
    }
}

struct ConversationRow: View {
    @Environment(ChatStore.self) private var store
    let conversation: Conversation

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            // 대화마다 프로필 아이콘(기본은 회색 말풍선). 프로필을 지원하지 않는 서버면 그리지 않는다.
            if let group = groupInfo {
                GroupAvatarStack(facilitator: group.facilitator, members: group.members, size: 40)
                    .padding(.top, 2)
            } else if store.profileChatSupported {
                ProfileAvatarView(name: conversation.profile, size: 36)
                    .padding(.top, 2)
            }
            text
        }
    }

    private var groupInfo: GroupInfo? { conversation.isGroup ? conversation.group : nil }

    private var text: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                if conversation.pinned {
                    Image(systemName: "pin.fill")
                        .font(.caption2)
                        .foregroundStyle(Theme.accent)
                        .accessibilityLabel("고정됨")
                }
                Text(conversation.title ?? "새 대화")
                    .font(.headline)
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                    .accessibilityIdentifier("conversation.title")
                Spacer()
                if let date = Date(serverTimestamp: conversation.lastActiveAt) {
                    Text(date, format: .relative(presentation: .named))
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
            }
            if let group = groupInfo {
                Text(GroupPresentation.rowLine(group, names: GroupPresentation.names(store.profiles)))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(GroupPresentation.isActive(group) ? Theme.accent : Theme.muted)
                    .lineLimit(1)
                    .accessibilityIdentifier("conversation.groupLine")
            }
            if let last = conversation.lastMessage {
                Text(MarkdownPlain.text(last))
                    .font(.subheadline)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

/// 선택된 탭. 토큰 오류 배너가 설정 탭으로 옮겨 갈 때 쓴다.
@Observable @MainActor
final class AppNavigation {
    enum Tab: Hashable { case home, chat, inbox, jobs, settings }
    var tab: Tab {
        didSet { if oldValue != tab { checkSecretScreen() } }
    }
    /// 채팅 탭의 내비게이션 경로. 편지함에서 대화로 넘어갈 때도 쓴다.
    /// 홈에서 연 맨 위 화면이 뒤로(버튼·밀기)로 빠지면 그 전환이 끝난 뒤 홈 탭으로 간다(noteChatPathChange).
    var chatPath: [ChatRoute] = [] {
        didSet {
            if oldValue.first != chatPath.first, !retargetingScreen { splitRootID += 1 }
            if let p = pendingRetarget, !(chatPath.indices.contains(p.index) && chatPath[p.index] == p.route) { pendingRetarget = nil }
            pruneComposerDrafts()
            if let request = roomCardRequest, !chatPath.contains(where: { $0.roomId == request.roomId }) { roomCardRequest = nil }
            noteChatPathChange(from: oldValue)
            checkSecretScreen()
        }
    }
    /// 채팅 탭이 두 칸인지(채팅 탭이 크기 등급을 보고 알린다). 바뀌면 대화 화면이 새로 만들어지므로 미뤄 둔 경로 바꾸기를 한다.
    @ObservationIgnored var isSplit = false {
        didSet { if oldValue != isSplit { applyRetarget() } }
    }
    /// 두 칸 오른쪽 칸 맨 아래 화면의 정체성. 첫 칸이 다른 화면으로 바뀌면 오르고, 새 대화 화면이 대화가 될 때는 그대로다.
    private(set) var splitRootID = 0
    /// 화면의 대화가 바뀐 칸(새 대화 → 대화, 되돌리기)을 경로에 반영할 일. 한 칸·오른쪽 칸 스택 위에서는 칸 값을 바꾸면 화면이
    /// 다시 만들어져 튀므로 폭이 바뀔 때(어차피 새로 만든다)까지 미룬다. 그 칸이 경로에서 빠지면 버린다.
    @ObservationIgnored private var pendingRetarget: (index: Int, route: ChatRoute, to: ChatRoute)?
    @ObservationIgnored private var retargetingScreen = false
    /// 입력창 초안(ComposerDraftKey별). 그 화면이 경로에 있는 동안만 남는다(떠나면 지금처럼 버린다).
    @ObservationIgnored private var composerDrafts: [ComposerDraftKey: ComposerDraft] = [:]
    /// 편지함 탭의 내비게이션 경로(항목 상세·묶음 상세). 작업 실행 기록에서 항목을 열 때 쓴다.
    var inboxPath: [InboxRoute] = []
    /// 작업 탭의 내비게이션 경로(작업 id·실행 기록). 홈에서 실패 중·실행 중 작업을 열 때 쓴다.
    var jobsPath = NavigationPath()
    /// 홈에서 넘어온 보내기 요청. 대상 ChatView가 한 번만 가져간다.
    private(set) var pendingSend: HomeSendRequest?
    /// 채팅 탭 스택의 세대. 홈에서 보낼 때마다 올라가서 스택이 새로 만들어지므로, 같은 대화나 새 대화 화면이
    /// 이미 열려 있어도(경로가 같아도) 새 ChatView가 요청을 가져간다. 요청이 조용히 남아 있는 일이 없다.
    private(set) var chatEpoch = 0

    init(tab: Tab = .chat) { self.tab = tab }

    /// 채팅 탭으로 옮겨 요청의 대상 대화 화면을 새로 열고, 그 화면이 보낼 요청으로 남긴다.
    /// 아직 가져가지 않은 앞선 요청이 있으면 의도적으로 대체한다(가장 최근 요청만 보낸다).
    func requestSend(_ request: HomeSendRequest) {
        dropNewChatRequest()
        // 세대가 올라 대화 화면을 새로 만든다: 앞 새 대화 화면의 초안·미뤄 둔 바꾸기는 새 화면에 넘기지 않는다(지금처럼).
        pendingRetarget = nil
        composerDrafts = composerDrafts.filter { if case .newChat = $0.key { false } else { true } }
        pendingSend = request
        chatEpoch += 1
        switch request.target {
        case .chat(let id): replaceChatPath([.chat(id)])
        case .auto, .newConversation: replaceChatPath([.new])
        }
        tab = .chat
    }

    /// 홈 알약(type)·마이크(dictate)가 새 대화 화면에 남긴 요청. 새 대화 화면이 나타날 때 늘 꺼내 비운다
    /// (그 화면이 쓰든 못 쓰든): 남아 있다가 나중 화면이 혼자 받아쓰기를 시작하는 일이 없다.
    private(set) var newChatRequest: NewChatRequest?
    /// 채팅 탭 맨 위가 아직 손대지 않은 새 대화 화면인지(대화 없음, 글·첨부·고른 프로필·모델 없음). 그 화면이 나타날 때와 바뀔 때 알린다.
    /// 맨 위가 새 대화 화면(`.new`·`.fromHome(.new)`)일 때만 뜻이 있다.
    var newChatPristine = false

    enum NewChatRequest: Equatable { case type, dictate }
    /// 새 대화 화면이 나타날 때 할 일.
    enum NewChatEntry: Equatable { case none, focus, dictate }

    /// 홈 입력 알약·마이크: 채팅 탭에 새 대화 화면을 연다(채팅 탭 `새 대화`와 같은 화면, 뒤로 가면 홈 탭).
    /// 채팅 탭 스택은 버리지 않는다: 열려 있던 대화·적던 글은 그대로 두고 그 위에 쌓는다(뒤로는 홈, 채팅 탭에 가면 그대로).
    /// 맨 위가 이미 손대지 않은 새 대화 화면이면 하나 더 쌓지 않고 그 화면을 다시 쓴다(채팅 탭에서 연 화면이면 홈에서 연 화면으로 바꾼다).
    func openNewChat(dictate: Bool) {
        cancelHomeReturn()
        newChatRequest = dictate ? .dictate : .type
        if let last = chatPath.last, last.isNewChat, newChatPristine {
            if !last.backGoesHome { chatPath[chatPath.count - 1] = .fromHome(.new) }
        } else {
            newChatPristine = false
            composerDrafts[.newChat(fromHome: true)] = nil  // 아래 깔린 홈 새 대화 화면의 글을 새 화면이 물려받지 않게
            chatPath.append(.fromHome(.new))
        }
        tab = .chat
    }

    /// 홈에서 연 화면을 코드로 닫는다(그 화면에서 보관·삭제한 뒤): 그 화면(과 그 위)을 빼고, 뒤로처럼 전환이 끝난 뒤 홈 탭으로 간다.
    /// 홈에서 연 화면이 이미 없으면(그사이 뒤로 갔거나 다른 길로 스택이 바뀜) 아무것도 하지 않는다: 아래 깔린 화면을 빼지 않는다.
    func backToHome() {
        guard let i = chatPath.lastIndex(where: \.backGoesHome) else { return }
        replaceChatPath(Array(chatPath[..<i]))
        newChatPristine = false
        scheduleHomeReturn()
    }

    /// 뒤로(홈)의 탭 옮기기를 뒤로 전환(약 0.35초)이 끝난 뒤로 미룬다. 테스트는 이 차례를 손으로 돌린다.
    /// 숨은 탭에서 스택을 빼거나 빼는 동시에 탭을 옮기면 아래 대화 화면으로 바뀌는 도구 막대 전환이 끝나지 않아
    /// 앱이 멈춤 상태에 들지 못했다(UI 테스트가 탭마다 60초씩 기다림). 그래서 빼기는 채팅 탭이 보이는 동안, 탭은 그 뒤에 옮긴다.
    @ObservationIgnored var switchTabLater: (@escaping @MainActor () -> Void) -> Void = { work in
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { MainActor.assumeIsolated { work() } }
    }
    /// 미뤄 둔 홈 탭 옮기기의 표. 다른 길로 옮기면(탭·대화 열기 등) 올려서 늦게 온 옮기기를 버린다.
    @ObservationIgnored private var homeReturnToken = 0
    /// 코드가 경로를 통째로 바꾸는 중(뒤로로 보지 않는다).
    @ObservationIgnored private var replacingChatPath = false
    /// 채팅 탭을 이미 보는 중에 다시 누른 때(맨 처음 화면으로 돌아가기). 이때 빠진 화면은 뒤로가 아니다.
    @ObservationIgnored private var chatTabReselectedAt: Date?
    @ObservationIgnored var now: () -> Date = Date.init

    /// 탭 막대가 고른 탭(TabView 선택). 보고 있는 채팅 탭을 다시 누르면 기록해 둔다.
    func selectTab(_ new: Tab) {
        if new == tab, new == .chat { chatTabReselectedAt = now() }
        if new == tab, new == .inbox { inboxPath = [] }  // 보고 있는 편지함 탭을 다시 누르면 목록으로
        if new != tab { cancelHomeReturn() }
        tab = new
    }

    private func replaceChatPath(_ path: [ChatRoute]) {
        replacingChatPath = true
        chatPath = path
        replacingChatPath = false
    }

    /// 사용자의 뒤로(버튼·가장자리 밀기)로 홈에서 연 맨 위 화면이 한 칸 빠졌으면 홈 탭으로 돌아갈 차례를 잡는다.
    private func noteChatPathChange(from old: [ChatRoute]) {
        guard !replacingChatPath, old.last?.backGoesHome == true, chatPath == Array(old.dropLast()) else { return }
        newChatPristine = false
        scheduleHomeReturn()
    }

    private func scheduleHomeReturn() {
        homeReturnToken += 1
        let token = homeReturnToken
        switchTabLater { [weak self] in
            guard let self, self.homeReturnToken == token, self.tab == .chat, !self.chatTabJustReselected else { return }
            self.tab = .home
        }
    }

    /// 채팅 탭 다시 누르기로 한 칸짜리 스택이 비면 뒤로와 모양이 같다: 그 앞뒤 1.5초는 홈으로 가지 않는다.
    private var chatTabJustReselected: Bool {
        guard let at = chatTabReselectedAt else { return false }
        return abs(now().timeIntervalSince(at)) < 1.5
    }

    private func cancelHomeReturn() { homeReturnToken += 1 }

    /// 새 대화 화면이 나타날 때(처음이든 다시든) 부른다. 요청을 꺼내 비우고 할 일을 정한다.
    /// 홈에서 온 요청이 있으면 그대로(키보드·받아쓰기), 없으면 처음 나타날 때만 키보드(다시 보일 때마다 키보드가 튀지 않게).
    /// 주제·프로필 질문이 떠 있으면 그 알림·시트가 먼저라 아무것도 시작하지 않는다(요청은 버린다).
    func enterNewChat(firstAppear: Bool, asking: Bool) -> NewChatEntry {
        let request = newChatRequest
        newChatRequest = nil
        if asking { return .none }
        switch request {
        case .dictate: return .dictate
        case .type: return .focus
        case nil: return firstAppear ? .focus : .none
        }
    }

    /// 다른 곳으로 옮길 때 홈의 새 대화 요청을 버린다.
    private func dropNewChatRequest() {
        newChatRequest = nil
        newChatPristine = false
        cancelHomeReturn()
    }

    /// 새 대화 화면의 `이어서 하기`에서 대화를 연다. 적던 글이 있으면 새 대화 화면을 아래에 남기고 위에 쌓아
    /// 뒤로 가면 글이 그대로 있고, 없으면 새 대화 화면을 그 대화로 바꾼다(뒤로 가면 목록).
    /// 홈에서 연 새 대화 화면이 바뀌면 그 대화도 뒤로 가면 홈 탭이다.
    func continueConversation(_ chatId: String, keepingDraft: Bool) {
        if !keepingDraft, let last = chatPath.last, last.isNewChat {
            chatPath[chatPath.count - 1] = last.backGoesHome ? .fromHome(.chat(chatId)) : .chat(chatId)
        } else {
            chatPath.append(.chat(chatId))
        }
    }

    /// 그 화면(chatId nil이면 새 대화)이 보낼 요청을 꺼낸다. 꺼내면 비워서 두 번 보내지 않는다.
    func takePendingSend(forChat chatId: String?) -> HomeSendRequest? {
        guard let request = pendingSend, request.matches(chatId: chatId) else { return nil }
        pendingSend = nil
        return request
    }

    /// 그 화면이 보낼 요청을 바로 꺼내 보내기 시작하고, 끝나면 결과를 onOutcome으로 알린다.
    /// 보내기는 화면(.task)과 떨어진 작업이라 화면이 사라져도(뒤로·탭 이동·다음 홈 보내기) 취소되지 않는다.
    @discardableResult
    func startPendingSend(forChat chatId: String?, on store: ChatStore,
                          onOutcome: @escaping @MainActor (SendOutcome) -> Void) -> Task<Void, Never>? {
        guard let request = takePendingSend(forChat: chatId) else { return nil }
        return Task { onOutcome(await request.dispatch(on: store)) }
    }

    /// 편지함 탭으로 옮겨 그 항목을 연다.
    func openInboxItem(_ itemId: String) {
        newChatRequest = nil
        cancelHomeReturn()
        inboxPath = [.item(itemId)]
        tab = .inbox
    }

    /// 그 탭으로 옮겨 첫 화면(목록)을 보인다. 열려 있던 상세는 닫는다(홈의 `모두 보기`·`편지함`·칩).
    func openList(_ tab: Tab) {
        switch tab {
        case .chat:
            dropNewChatRequest()
            replaceChatPath([])
        case .inbox: inboxPath = []
        case .jobs: jobsPath = NavigationPath()
        case .home, .settings: break
        }
        cancelHomeReturn()
        self.tab = tab
    }

    /// 작업 탭으로 옮겨 그 작업 상세를 연다.
    func openJob(_ jobId: String) {
        newChatRequest = nil
        cancelHomeReturn()
        jobsPath = NavigationPath([jobId])
        tab = .jobs
    }

    /// 채팅 탭으로 옮겨 그 대화를 연다.
    func openChat(_ chatId: String) {
        dropNewChatRequest()
        replaceChatPath([.chat(chatId)])
        tab = .chat
    }

    /// 알림이 가리킨 카드. 그 방 화면이 그 카드로 옮긴다. id가 달라 같은 알림을 다시 눌러도 다시 옮긴다.
    struct RoomCardRequest: Equatable {
        let id = UUID()
        let roomId: String
        let cardId: String
    }
    /// 옮기고 나면(roomCardShown) 비운다. 그 방이 경로에서 빠져도 비운다: 목록에서 다시 열면 최근 카드부터 보인다.
    private(set) var roomCardRequest: RoomCardRequest?

    func roomCardShown(_ cardId: String) {
        if roomCardRequest?.cardId == cardId { roomCardRequest = nil }
    }

    /// 채팅 탭으로 옮겨 그 단체방을 연다(목록 바로 위 한 칸).
    func openRoom(_ roomId: String, cardId: String? = nil) {
        dropNewChatRequest()
        roomCardRequest = cardId.map { RoomCardRequest(roomId: roomId, cardId: $0) }
        replaceChatPath([.room(roomId)])
        tab = .chat
    }

    /// 방 화면 위에 그 카드의 토론을 연다(이미 열려 있으면 그대로).
    func openRoomDiscussion(_ roomId: String, cardId: String) {
        let route = ChatRoute.roomDiscussion(roomId: roomId, cardId: cardId)
        guard chatPath.last != route else { return }
        chatPath.append(route)
    }

    func closeRoomDiscussion() {
        guard case .roomDiscussion? = chatPath.last else { return }
        chatPath.removeLast()
    }

    /// 단체방이 없어졌다(이 기기·다른 기기): 그 방의 화면을 경로에서 뺀다.
    func roomRemoved(_ roomId: String) {
        let pruned = ChatSplitPath.removingRoom(roomId, from: chatPath)
        guard pruned != chatPath else { return }
        replaceChatPath(pruned)
    }

    /// 넘기기 뒤: 맨 위의 원래 대화 화면을 새 대화로 바꾼다(뒤로는 그 아래 화면, 보통 목록. 홈에서 연 화면이면 홈).
    /// 맨 위가 그 대화가 아니면(그사이 다른 화면으로 옮김) 새 대화를 연다.
    func replaceChat(_ chatId: String, with newId: String) {
        guard let last = chatPath.last, last.chatId == chatId else { return openChat(newId) }
        dropNewChatRequest()
        replaceChatPath(Array(chatPath.dropLast()) + [last.backGoesHome ? .fromHome(.chat(newId)) : .chat(newId)])
        tab = .chat
    }

    /// 두 칸 화면 왼쪽 칸에서 행(대화·보관함)이나 `새 대화`를 골랐다: 오른쪽 칸을 그 화면 하나로 바꾼다(ChatSplitPath.selecting).
    /// 고르기는 뒤로가 아니라서 홈에서 연 화면이 빠져도 홈 탭으로 가지 않는다(경로를 통째로 바꾼다).
    func selectInSplit(_ route: ChatRoute) {
        dropNewChatRequest()
        replaceChatPath(ChatSplitPath.selecting(route))
    }

    /// 서버가 대화의 보관·삭제를 확인했다(ChatStore.onConversationRemoved). 두 칸이면 그 대화의 화면을 오른쪽 칸에서 뺀다
    /// (보이는 대화면 닫히고, 아래 깔린 칸이면 그 칸만). 한 칸은 대화 화면이 성공 뒤 스스로 닫으므로(popToList) 손대지 않는다.
    /// 닫기는 뒤로가 아니라 홈 탭으로 가지 않는다.
    func conversationRemoved(_ chatId: String) {
        guard isSplit else { return }
        applyRetarget(onlyFor: chatId)
        let pruned = ChatSplitPath.removing(chatId, from: chatPath)
        guard pruned != chatPath else { return }
        replaceChatPath(pruned)
    }

    /// 화면의 대화가 바뀌었다(새 대화 화면의 첫 메시지·통화가 대화를 만듦, 자동 연결 되돌리기). 두 칸 오른쪽 칸 맨 아래면 바로
    /// 경로 칸을 그 대화로 바꾸고(같은 화면을 이어 쓴다, splitRootID 그대로), 아니면 폭이 바뀔 때까지 미룬다.
    func screenChatChanged(from old: String?, to new: String, backGoesHome: Bool) {
        let inner: ChatRoute = old.map { .chat($0) } ?? .new
        let route: ChatRoute = backGoesHome ? .fromHome(inner) : inner
        let target: ChatRoute = backGoesHome ? .fromHome(.chat(new)) : .chat(new)
        defer { if secretScreen?.chatId == new { secretScreen?.awaitingRetarget = false } }
        if let p = pendingRetarget, p.to == route {
            pendingRetarget = (p.index, p.route, target)  // 아직 반영 안 한 칸이 또 바뀜(되돌리기)
        } else if let index = chatPath.lastIndex(of: route) {
            pendingRetarget = (index, route, target)
        } else {
            return
        }
        if isSplit, pendingRetarget?.index == 0 { applyRetarget() }
    }

    /// 미뤄 둔 바꾸기를 경로에 반영한다(그 칸이 그대로 있을 때만). onlyFor가 있으면 그 대화로 바뀌는 칸일 때만.
    private func applyRetarget(onlyFor chatId: String? = nil) {
        guard let p = pendingRetarget, chatId == nil || p.to.chatId == chatId else { return }
        pendingRetarget = nil
        guard chatPath.indices.contains(p.index), chatPath[p.index] == p.route else { return }
        var path = chatPath
        path[p.index] = p.to
        retargetingScreen = true
        replaceChatPath(path)
        retargetingScreen = false
    }

    /// 그 자리의 입력창 초안(없으면 nil).
    func composerDraft(for key: ComposerDraftKey) -> ComposerDraft? { composerDrafts[key] }

    /// 입력창 초안을 남긴다. 비었으면 지운다.
    func saveComposerDraft(_ draft: ComposerDraft, for key: ComposerDraftKey) {
        composerDrafts[key] = draft.isEmpty ? nil : draft
    }

    /// 경로에서 빠진 화면의 초안을 버린다. 대화 초안은 그 대화를 보이는 칸(미뤄 둔 바꾸기 포함)이 있는 동안 남는다.
    private func pruneComposerDrafts() {
        guard !composerDrafts.isEmpty else { return }
        var ids = Set(chatPath.compactMap(\.chatId))
        if let id = pendingRetarget?.to.chatId { ids.insert(id) }
        composerDrafts = composerDrafts.filter { key, _ in
            switch key {
            case .chat(let id): ids.contains(id)
            case .newChat(let home): chatPath.contains(home ? .fromHome(.new) : .new)
            }
        }
    }

    // MARK: - 시크릿 대화

    /// 시크릿으로 켠 새 대화 화면(과 그 화면이 된 대화). index는 경로에서 그 화면의 자리, origin은 처음 경로 값(`.new`·`.fromHome(.new)`),
    /// chatId는 첫 메시지가 만든 시크릿 대화(그 전엔 nil). id는 화면을 새로 켤 때마다 달라서, 떠난 화면의 늦은 보내기 결과를
    /// 새로 켠 화면에 붙이지 않는다.
    struct SecretScreen: Equatable {
        var id = UUID()
        var index: Int
        var origin: ChatRoute
        var chatId: String?
        /// 첫 메시지가 대화를 만들었고 화면이 아직 경로 바꾸기(screenChatChanged)를 알리기 전이다: 새 대화 칸이 그대로 이 화면이다.
        var awaitingRetarget = false
    }
    private(set) var secretScreen: SecretScreen?
    /// 시크릿 화면을 떠났다(뒤로·✕·탭 전환·다른 대화 열기·두 칸에서 다른 행 고르기). chatId가 있으면 그 대화를 지우고,
    /// nil이면(첫 메시지 전·가는 중) 새 대화 자리의 시크릿 메시지만 버린다. 앱이 ChatStore에 잇는다.
    @ObservationIgnored var onSecretLeave: ((_ chatId: String?) -> Void)?
    /// 떠난 시크릿 화면이 경로에 남아 있으면(탭 전환·위에 다른 화면) 다음 차례에 뺀다. 테스트는 바로 돌린다.
    @ObservationIgnored var cleanUpLater: (@escaping @MainActor () -> Void) -> Void = { work in
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    /// 새 대화 화면(route)의 `시크릿` 전환. 켜기는 그 화면이 채팅 탭 맨 위일 때만 된다. 첫 메시지를 보낸 뒤에는 바꿀 수 없다.
    func setSecretNewChat(_ on: Bool, route: ChatRoute) {
        if on {
            guard tab == .chat, route.isNewChat, chatPath.last == route else { return }
            secretScreen = SecretScreen(index: chatPath.count - 1, origin: route, chatId: nil)
        } else if let s = secretScreen, s.chatId == nil, s.origin == route {
            secretScreen = nil
        }
    }

    /// 이 새 대화 화면이 시크릿으로 켜져 있는지(첫 메시지 전·가는 중).
    func isSecretNewChat(_ route: ChatRoute) -> Bool {
        guard let s = secretScreen, s.chatId == nil, s.origin == route else { return false }
        return chatPath.indices.contains(s.index) && chatPath[s.index] == route
    }

    /// 시크릿 첫 메시지가 대화를 만들었다. 보낸 화면(token)이 아직 보이면 그 화면이 이 대화가 되고,
    /// 이미 떠났으면(가는 중에 뒤로 등) 바로 지우게 알린다.
    func secretStarted(_ chatId: String, token: UUID?) {
        if let s = secretScreen, s.id == token, s.chatId == nil {
            secretScreen?.chatId = chatId
            secretScreen?.awaitingRetarget = true
        } else if secretScreen?.chatId != chatId {
            onSecretLeave?(chatId)
        }
    }

    /// 시크릿 화면이 아직 보이는지: 채팅 탭이고, 경로 맨 위가 그 자리의 그 화면(새 대화 칸이 아직 대화로 바뀌지 않았거나 그 대화)이다.
    private func secretShown(_ s: SecretScreen) -> Bool {
        guard tab == .chat, chatPath.count - 1 == s.index, let top = chatPath.last else { return false }
        if let id = s.chatId {
            if top.chatId == id { return true }
            // 대화가 생긴 뒤의 새 대화 칸은 경로 바꾸기가 그 자리를 이 대화로 바꾸려고 미뤄 둔 동안만 이 화면이다
            // (두 칸에서 `새 대화`를 다시 고르면 같은 `.new` 값이지만 다른 화면이다).
            guard top == s.origin else { return false }
            if s.awaitingRetarget { return true }
            guard let p = pendingRetarget else { return false }
            return p.index == s.index && p.route == s.origin && p.to.chatId == id
        }
        return top == s.origin
    }

    /// 경로·탭이 바뀔 때마다: 시크릿 화면이 더는 보이지 않으면 떠난 것으로 알리고, 경로에 남은 그 화면을 뺀다.
    private func checkSecretScreen() {
        guard let s = secretScreen, !secretShown(s) else { return }
        secretScreen = nil
        // 시크릿 초안(메모리에만 있다)도 함께 버린다.
        composerDrafts[.newChat(fromHome: s.origin.backGoesHome)] = nil
        if let id = s.chatId { composerDrafts[.chat(id)] = nil }
        onSecretLeave?(s.chatId)
        // 그 자리의 새 대화 칸이 아직 이 시크릿 화면인지는 지금 정한다(뒤에 같은 `.new` 값의 새 화면이 그 자리에 올 수 있다).
        let originIsSecret = s.chatId == nil || s.awaitingRetarget
            || pendingRetarget.map { $0.index == s.index && $0.route == s.origin && $0.to.chatId == s.chatId } == true
        cleanUpLater { [weak self] in self?.removeSecretRoutes(s, originIsSecret: originIsSecret) }
    }

    private func removeSecretRoutes(_ s: SecretScreen, originIsSecret: Bool) {
        let kept = chatPath.enumerated().filter { offset, route in
            if let id = s.chatId, route.chatId == id { return false }
            return !(originIsSecret && offset == s.index && route == s.origin)
        }.map(\.element)
        guard kept != chatPath else { return }
        replaceChatPath(kept)
    }

    /// 편지함 상세에서 채팅으로 넘어간다(`이어서 대화`·`대화로 이동`). 편지함은 목록으로 돌려 두어,
    /// 탭 막대에서 편지함을 다시 누르면 방금 본 상세가 아니라 목록이 보인다.
    func openChatFromInbox(_ chatId: String) {
        inboxPath = []
        openChat(chatId)
    }
}

/// 서버에 닿지 않거나(오프라인) 토큰이 거절될 때(401) 화면 위에 붙는 안내.
struct OfflineBanner: View {
    let connection: ConnectionState
    @Environment(AppNavigation.self) private var navigation

    var body: some View {
        switch connection {
        case .offline:
            Label("Tailscale 켜짐 확인 필요", systemImage: "wifi.slash")
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .foregroundStyle(Theme.warn)
                .background(Theme.warn.opacity(0.15))
                .accessibilityIdentifier("offlineBanner")
        case .unauthorized:
            Button { navigation.tab = .settings } label: {
                Label("토큰 확인 필요 · 설정으로 이동", systemImage: "key.slash")
                    .font(.footnote.weight(.medium))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.warn)
            .background(Theme.warn.opacity(0.15))
            .accessibilityIdentifier("unauthorizedBanner")
        case .connected, .connecting:
            EmptyView()
        }
    }
}

extension Date {
    /// 서버 시각(ISO 8601, 마이크로초·오프셋 포함)을 읽는다.
    init?(serverTimestamp text: String) {
        let withFraction = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        guard let date = (try? Date(text, strategy: withFraction)) ?? (try? Date(text, strategy: .iso8601))
        else { return nil }
        self = date
    }
}

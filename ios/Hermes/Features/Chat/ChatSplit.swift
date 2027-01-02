// 구현 목적: 넓은 화면(가로 크기 regular: 아이패드 전체 화면 가로·세로, 아이패드 창·화면 분할의 넓은 쪽)의 채팅 탭 두 칸.
// iPhone Duo 안쪽 화면은 compact라 이 규칙에 들지 않고 ChatLayoutMode의 떠 있는 목록(세로)·옆 목록(가로)을 쓴다.
// 왼쪽은 대화 목록, 오른쪽은 고른 대화와 그 안의 화면. 상태는 한 칸 화면과 같은 `AppNavigation.chatPath` 하나만 쓴다:
// 경로의 첫 칸 = 오른쪽 칸에서 고른 화면(목록 선택 표시), 나머지 = 오른쪽 칸 스택. 그래서 폭이 바뀌어도(회전·분할 크기 변경)
// 고른 대화와 그 안의 위치가 그대로이고, chatPath로 대화를 여는 모든 곳(홈·편지함·알림·넘기기·옮김 카드)이 고치지 않고 오른쪽 칸에 띄운다.
// 설계: docs/superpowers/specs/2026-12-04-ipad-split-chat-design.md
import SwiftUI
import UIKit

/// 채팅 탭 배치. 창 크기로 정한다(기기 이름이 아니라):
/// - 아이패드: 가로 크기 regular면 `.split`(NavigationSplitView), 아니면 `.single`(좁은 창·화면 분할 좁은 쪽).
/// - 아이폰: 창의 짧은 변이 `duoInnerMinSide`(600pt) 이상이면 Duo 안쪽 화면(펼친 화면, 약 668×949)이다. 세로면 `.overlay`
///   (대화 먼저, 왼쪽 위 버튼으로 떠 있는 목록), 가로면 `.docked`(왼쪽에 목록을 붙인 두 칸). 보통 아이폰(짧은 변 ≤ 440, Pro Max 440)과
///   Duo 바깥(접은) 화면(약 466×678, 시뮬레이터 `iPhone Duo`와 같음)은 `.single`. 아이폰은 Duo 안쪽 화면일 때만 가로로 돌 수 있다(OrientationPolicy).
/// `.single`이 아니면 모두 두 칸 경로 규칙(ChatSplitPath, AppNavigation.isSplit)을 쓴다.
enum ChatLayoutMode: Equatable {
    case single, overlay, docked, split

    /// 이 크기 이상이면 아이폰 창을 Duo 안쪽 화면으로 본다(짧은 변 기준이라 돌려도 같다). 바깥 화면 466과 안쪽 화면 약 668 사이.
    static let duoInnerMinSide: CGFloat = 600

    #if DEBUG
    /// 캡처 전용(DEBUG만): 실행 인자 `-HermesForceDuoInner`가 있으면 아이폰 창을 크기와 상관없이 Duo 안쪽 화면으로 본다.
    /// 안쪽 화면 크기를 띄울 시뮬레이터가 없어 큰 아이폰에서 세로·가로 배치를 캡처할 때 쓴다(ChatListResizeScreenshotTests).
    static let forcesDuoInner = ProcessInfo.processInfo.arguments.contains("-HermesForceDuoInner")
    #else
    static let forcesDuoInner = false
    #endif
    /// 가로 Duo 안쪽 화면의 왼쪽 목록 폭: 기본값과 끌어서 바꿀 수 있는 범위.
    static let dockedListWidth: CGFloat = 260
    static let dockedListMinWidth: CGFloat = 220
    static let dockedListMaxWidth: CGFloat = 400
    /// 목록 폭을 늘려도 대화 칸은 이 폭 아래로 줄지 않는다.
    static let dockedDetailMinWidth: CGFloat = 320
    /// 목록과 대화 칸 사이 경계선 폭.
    static let dockedDividerWidth: CGFloat = 1
    /// 토론을 여는 동안 왼쪽에 서는 결론 카드의 폭(내용 폭에 맞춰 목록처럼 자른다).
    static let dockedCardWidth: CGFloat = 400
    /// 끄는 중 최소 폭보다 이만큼 넘게 더 좁히고 손을 떼면 목록을 접는다.
    static let dockedCollapseOvershoot: CGFloat = 60
    /// VoiceOver 위·아래 쓸기 한 번에 바뀌는 폭.
    static let dockedListAccessibilityStep: CGFloat = 20
    /// 왼쪽 가장자리 쓸기: 시작점이 이 띠 안이고 오른쪽으로 이만큼 넘게 움직이면 목록을 연다(붙인다).
    static let edgeSwipeBand: CGFloat = 20
    static let edgeSwipeDistance: CGFloat = 60

    var isTwoPane: Bool { self != .single }

    static func isDuoInnerScreen(_ windowSize: CGSize) -> Bool {
        let side = min(windowSize.width, windowSize.height)
        return side >= duoInnerMinSide || (forcesDuoInner && side > 0)
    }

    static func mode(isPad: Bool, horizontalSizeClass: UserInterfaceSizeClass?, windowSize: CGSize) -> ChatLayoutMode {
        if isPad { return horizontalSizeClass == .regular ? .split : .single }
        guard isDuoInnerScreen(windowSize) else { return .single }
        return windowSize.width > windowSize.height ? .docked : .overlay
    }

    /// 떠 있는 목록 폭: 목록 칸 폭(360)과 내용 폭(옆 레일 제외)의 80% 중 작은 쪽(뒤 막을 눌러 닫을 자리를 남긴다).
    static func overlayListWidth(windowWidth: CGFloat) -> CGFloat {
        min(ChatSplitPath.sidebarWidth, (windowWidth * 0.8).rounded(.down))
    }

    /// Duo 안쪽 화면 세로의 목록 모양: 고른 대화가 없으면 내용 폭 전체의 그냥 목록(막·그림자·모달 없음, 빈 상태는 보이지 않음),
    /// 대화를 고른 뒤에는 열었을 때만 왼쪽 가장자리에 붙은 떠 있는 목록. 세로(.overlay)가 아니면 없다.
    enum OverlayList: Equatable {
        case hidden, floating, full
    }

    static func overlayList(mode: ChatLayoutMode, pathIsEmpty: Bool, isOpen: Bool) -> OverlayList {
        guard mode == .overlay else { return .hidden }
        if pathIsEmpty { return .full }
        return isOpen ? .floating : .hidden
    }

    /// 가로 옆 목록의 최대 폭: 400과 (내용 폭 − 대화 칸 최소 320 − 경계선) 중 작은 쪽. 최소(220)보다 작으면 최소.
    static func dockedListMaxWidth(contentWidth: CGFloat) -> CGFloat {
        max(dockedListMinWidth, min(dockedListMaxWidth, contentWidth - dockedDetailMinWidth - dockedDividerWidth))
    }

    /// 저장한(또는 끄는 중인) 폭을 최소~최대로 자른다. 숫자가 아니면 기본 폭. 내용 폭을 아직 재지 않았으면(0) 자르지 않는다
    /// (첫 프레임에 최대 = 최소로 잘려 220 → 260으로 깜빡이지 않게).
    static func clampedDockedListWidth(_ width: CGFloat, contentWidth: CGFloat) -> CGFloat {
        let base = width.isFinite ? width : dockedListWidth
        guard contentWidth > 0 else { return base.rounded() }
        return min(max(base, dockedListMinWidth), dockedListMaxWidth(contentWidth: contentWidth)).rounded()
    }

    /// 끄는 중 이대로 손을 떼면 접히는지(최소보다 60pt 넘게 좁힘). 접을 수 없을 때(고른 대화가 없어 목록을 강제로 보일 때)는 아니다.
    static func dockedDragWouldCollapse(proposedWidth: CGFloat, canCollapse: Bool = true) -> Bool {
        canCollapse && proposedWidth < dockedListMinWidth - dockedCollapseOvershoot
    }

    /// 경계 끌기를 받을지: 시작점이 손잡이 눌림 영역(폭 44pt) 안이고 세로보다 가로로 더 움직일 때. 아니면 끌기가 바로 실패해
    /// 그 자리의 대화 스크롤·목록 행 탭과 밀기가 그대로 닿는다.
    static func startsDividerDrag(start: CGPoint, handleFrame: CGRect, velocity: CGPoint) -> Bool {
        handleFrame.contains(start) && abs(velocity.x) > abs(velocity.y)
    }

    /// 경계를 끌다 손을 뗐을 때: 최소보다 60pt 넘게 더 좁혔으면 접고, 아니면 최소~최대로 자른 폭.
    enum DockedDragEnd: Equatable {
        case collapse
        case width(CGFloat)
    }

    static func dockedDragEnd(proposedWidth: CGFloat, contentWidth: CGFloat, canCollapse: Bool = true) -> DockedDragEnd {
        if dockedDragWouldCollapse(proposedWidth: proposedWidth, canCollapse: canCollapse) { return .collapse }
        return .width(clampedDockedListWidth(proposedWidth, contentWidth: contentWidth))
    }

    /// 왼쪽 가장자리 쓸기로 목록을 열지: 시작점이 가장자리 띠(20pt) 안이고, 오른쪽으로 60pt 넘게, 세로보다 가로로 더 움직였을 때.
    static func opensListFromEdge(startX: CGFloat, translation: CGSize) -> Bool {
        startX <= edgeSwipeBand && translation.width >= edgeSwipeDistance && translation.width > abs(translation.height)
    }
}

/// 경로 칸 하나가 대화 화면(ChatView)이면 그 인자. 보관함이면 nil. 새 대화·대화·검색 이동·홈에서 연 화면이 모두 여기로 와서
/// 화면 쪽은 ChatView 호출 하나(같은 분기)로 그린다: `.new` → `.chat(id)`로 바뀌어도 뷰 정체성이 그대로다.
struct ChatScreen: Equatable {
    let chatId: String?
    let focusMessageId: String?
    let backGoesHome: Bool
}

extension ChatScreen {
    init?(_ route: ChatRoute) {
        let inner: ChatRoute = if case .fromHome(let r) = route { r } else { route }
        switch inner {
        case .chat(let id): (chatId, focusMessageId) = (id, nil)
        case .new: (chatId, focusMessageId) = (nil, nil)
        case .message(let id, let messageId): (chatId, focusMessageId) = (id, messageId)
        case .room, .roomDiscussion: return nil
        case .archived, .fromHome: return nil  // 홈 표시는 한 겹만 쓴다(openNewChat·continueConversation)
        }
        backGoesHome = route.backGoesHome
    }
}

/// 경로 ⇄ 두 칸(고른 화면 + 오른쪽 스택) 변환. 순수 계산이라 단위 테스트한다.
enum ChatSplitPath {
    /// 넓은 화면에서 대화 내용·입력창의 최대 폭(가운데 맞춤). 한 칸 화면에는 쓰지 않는다.
    static let readableWidth: CGFloat = 680
    /// 왼쪽 목록 칸 폭.
    static let sidebarMinWidth: CGFloat = 320
    static let sidebarWidth: CGFloat = 360
    static let sidebarMaxWidth: CGFloat = 420

    /// 오른쪽 칸 맨 아래 화면(목록에서 고른 것). 없으면 빈 상태.
    static func selection(_ path: [ChatRoute]) -> ChatRoute? { path.first }

    /// 오른쪽 칸 스택: 고른 화면 위에 쌓인 화면들.
    static func detail(_ path: [ChatRoute]) -> [ChatRoute] { Array(path.dropFirst()) }

    /// 다시 합친다. 고른 화면이 없으면 스택도 없다(빈 상태 위에 쌓인 화면은 없다).
    static func path(selection: ChatRoute?, detail: [ChatRoute]) -> [ChatRoute] {
        guard let selection else { return [] }
        return [selection] + detail
    }

    /// 오른쪽 칸 스택을 바꾼 경로(뒤로·밀기·안에서 더 들어가기). 고른 화면은 그대로다.
    static func replacingDetail(_ path: [ChatRoute], with detail: [ChatRoute]) -> [ChatRoute] {
        self.path(selection: selection(path), detail: detail)
    }

    /// 오른쪽 칸에 지금 보이는 대화: 경로 맨 위 칸의 대화(`.fromHome`·`.message`를 풀어서). 새 대화 화면·보관함이면 nil.
    static func shownChatId(_ path: [ChatRoute]) -> String? { path.last?.chatId }

    /// 목록 행(대화 `.chat(id)` 또는 `보관함`)이 고른 상태로 보이는지. 오른쪽 칸에 보이는 대화 기준이다(홈 알약으로 위에 쌓은
    /// 대화도 그 대화). 보관함 쪽(첫 칸이 보관함)이면 보관함 행. 새 대화 화면이 보이면 아무것도 고르지 않는다.
    static func isSelected(_ row: ChatRoute, in path: [ChatRoute]) -> Bool {
        if selection(path) == .archived { return row == .archived }
        if let roomId = row.roomId { return path.last?.roomId == roomId }
        guard let id = row.chatId else { return false }
        return shownChatId(path) == id
    }

    /// 서버가 보관·삭제를 확인한 대화의 화면을 경로에서 뺀다(보이는 대화면 그 화면이 닫히고, 아래 깔린 대화면 그 칸만 빠진다).
    static func removing(_ chatId: String, from path: [ChatRoute]) -> [ChatRoute] {
        path.filter { $0.chatId != chatId }
    }

    /// 없어진 단체방의 화면(토론 포함)을 경로에서 뺀다.
    static func removingRoom(_ roomId: String, from path: [ChatRoute]) -> [ChatRoute] {
        path.filter { $0.roomId != roomId }
    }

    /// Duo 가로에서 토론이 맨 위면 그 카드: 왼쪽 목록 자리에 결론 카드를 세운다.
    static func dockedDiscussion(_ path: [ChatRoute], mode: ChatLayoutMode) -> (roomId: String, cardId: String)? {
        guard mode == .docked, case .roomDiscussion(let roomId, let cardId)? = path.last else { return nil }
        return (roomId, cardId)
    }

    /// 목록 행을 눌렀을 때의 경로: 그 화면 하나만 오른쪽 칸에 둔다(이미 고른 행이면 그 대화의 첫 화면으로).
    static func selecting(_ row: ChatRoute) -> [ChatRoute] { [row] }
}

/// 왼쪽 목록 칸에서 행이 쓰는 두 칸 정보(고른 행 표시). 한 칸 화면에서는 nil이라 행이 NavigationLink로 쌓는다.
/// 값(Equatable)만 담아 경로가 같으면 행을 다시 그리지 않는다. 고르기는 행이 AppNavigation에 직접 한다.
struct ChatSplitSelection: Equatable {
    let path: [ChatRoute]
    func isSelected(_ route: ChatRoute) -> Bool { ChatSplitPath.isSelected(route, in: path) }
}

/// 입력창 초안의 자리: 대화면 그 대화, 새 대화 화면이면 채팅 탭에서 연 것과 홈에서 연 것을 나눈다.
enum ComposerDraftKey: Hashable {
    case chat(String)
    case newChat(fromHome: Bool)
}

/// 새 대화에서 고른 프로필·모델. 사용자가 칩에서 고를 때만 바뀐다: 그 프로필을 못 쓰게 돼도 앱이 `자동`으로 되돌리지 않고
/// 서버가 거절하면 알린다(말없이 다른 프로필로 시작하지 않게).
struct NewChatChoice: Equatable {
    /// nil = 자동, "default" = 기본.
    private(set) var profile: String?
    /// nil = 고른 프로필의 기본.
    var settings: ChatSettings?

    init(profile: String? = nil, settings: ChatSettings? = nil) {
        self.profile = profile
        self.settings = settings
    }

    mutating func choose(profile new: String?) {
        settings = NewChatModel.settings(afterProfileChange: profile, to: new, current: settings)
        profile = new
    }
}

/// 입력창 초안(글·첨부, 새 대화면 고른 프로필·모델도). 폭이 바뀌어(한 칸 ⇄ 두 칸) 대화 화면을 새로 만들어도 이어 쓰게 AppNavigation이 들고 있다.
struct ComposerDraft: Equatable {
    var text: String
    var attachments: [DraftAttachment] = []
    var choice = NewChatChoice()
    var isEmpty: Bool { text.isEmpty && attachments.isEmpty && choice == NewChatChoice() }
}

extension EnvironmentValues {
    /// 두 칸 화면의 왼쪽 목록 칸에만 들어간다.
    @Entry var chatSplitSelection: ChatSplitSelection?
    /// 대화 내용·입력창의 최대 폭. 두 칸 화면의 오른쪽 칸에만 들어간다(nil = 제한 없음).
    @Entry var chatReadableWidth: CGFloat?
    /// 이 값이 새로 들어오면 제목 줄 `채팅 목록` 원이 VoiceOver 초점을 받는다(가로에서 목록을 접은 직후).
    @Entry var chatListButtonFocusRequest: UUID?
    /// Duo 안쪽 화면에서 오른쪽 칸 맨 아래 화면의 제목 줄 왼쪽에 둘 `채팅 목록` 버튼(세로: 떠 있는 목록 열기, 가로 접힘: 목록 다시
    /// 붙이기). 목록이 보이거나 그 밖의 배치면 nil.
    @Entry var chatListButtonAction: ChatListButtonAction?
}

/// 제목 줄 `채팅 목록` 원의 동작과 VoiceOver 라벨.
struct ChatListButtonAction {
    let label: String
    let run: () -> Void
}

/// 목록 행 링크. 한 칸이면 NavigationLink(value:)로 쌓고, 두 칸 왼쪽 칸이면 버튼으로 오른쪽 칸 화면을 바꾸고 고른 행에 바탕을 깐다.
struct ChatRouteLink<Label: View>: View {
    @Environment(\.chatSplitSelection) private var split
    @Environment(AppNavigation.self) private var navigation
    let route: ChatRoute
    @ViewBuilder let label: () -> Label

    init(_ route: ChatRoute, @ViewBuilder label: @escaping () -> Label) {
        self.route = route
        self.label = label
    }

    var body: some View {
        if let split {
            let selected = split.isSelected(route)
            Button { navigation.selectInSplit(route) } label: {
                // 버튼 행은 꺾쇠가 없어 끝 여백이 좁다(Duo 떠 있는 목록에서는 0): 시간 글자가 가장자리에 붙지 않게 띄운다.
                label().padding(.trailing, 12).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .listRowBackground(ChatSplitRowBackground(selected: selected))
            .accessibilityAddTraits(selected ? .isSelected : [])
        } else {
            NavigationLink(value: route) { label() }
                .listRowBackground(Theme.bg)
        }
    }
}

/// 왼쪽 칸 행 바탕: 고른 행은 둥근 selectedRow 바탕(좌우 8pt 띄움), 아니면 화면 바탕.
struct ChatSplitRowBackground: View {
    let selected: Bool
    var body: some View {
        ZStack {
            Theme.bg
            if selected {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Theme.selectedRow)
                    .padding(.horizontal, 8)
            }
        }
    }
}

/// Duo 안쪽 화면의 `채팅 목록` 원(38pt, 눌림 영역 44pt): 제목 줄 왼쪽 끝에서 떠 있는 목록을 열거나 접은 목록을 다시 붙인다
/// (ChatListTitleRow). 가로 목록 머리의 `채팅 목록 접기`도 같은 원이다.
/// 모양은 `맨 아래로` 원(ScrollToBottomButton)과 같다(surface 바탕, hairline 테두리, 그림자).
struct ChatListButton: View {
    var label = "채팅 목록"
    var identifier = "chat.listButton"
    let action: () -> Void
    @Environment(\.chatListButtonFocusRequest) private var focusRequest
    @AccessibilityFocusState private var focused

    var body: some View {
        Button(action: action) {
            Image(systemName: "sidebar.left")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.strong)
                .frame(width: 38, height: 38)
                .background(Theme.surface, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                .shadow(color: Theme.scrim, radius: 8, x: 0, y: 3)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
        .accessibilityFocused($focused)
        .task(id: focusRequest) {
            guard focusRequest != nil else { return }
            try? await Task.sleep(for: .milliseconds(300))  // 목록이 접히는 전환 뒤에 옮긴다
            focused = true
        }
    }
}

/// 내비게이션 막대 제목 줄: `채팅 목록` 동작이 있으면 제목 줄 왼쪽 끝에 그 원을 두고 제목은 가운데(양쪽 52pt 비움, 한 줄 말줄임).
/// 막대 가운데(principal) 항목이라 Duo가 막대 버튼을 옆 레일로 옮겨도 제목 줄에 남는다. 동작이 없으면 제목만.
/// 폭은 고정하지 않고 막대가 주는 자리를 채운다(최대 화면 폭 − 32): 실제 Duo 세로처럼 막대 오른쪽에 ····상태 표시가 남으면
/// 가운데 자리가 좁아지는데, 고정 폭이면 그보다 넓어져 가운데 맞춤으로 왼쪽 원이 화면 밖으로 밀렸다.
struct ChatListTitleRow<Title: View>: View {
    let width: CGFloat
    let action: ChatListButtonAction?
    @ViewBuilder let title: () -> Title

    var body: some View {
        if let action {
            ZStack {
                title().padding(.horizontal, ChatListTitleRow.sideReserve)
                HStack(spacing: 0) {
                    ChatListButton(label: action.label, action: action.run)
                    Spacer(minLength: 0)
                }
            }
            .frame(minWidth: 0, idealWidth: max(0, width - 32), maxWidth: max(0, width - 32))
        } else {
            title()
        }
    }
}

extension ChatListTitleRow {
    /// 제목 양쪽에 비우는 폭(원 눌림 영역 44 + 간격 8).
    static var sideReserve: CGFloat { 52 }
}

/// 보관함처럼 ChatView가 아닌 오른쪽 칸 맨 아래 화면의 제목 줄(같은 `채팅 목록` 원).
struct ChatListTitleModifier: ViewModifier {
    @Environment(\.chatListButtonAction) private var action
    let title: String
    @State private var width: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ChatListTitleRow(width: width, action: action) {
                        Text(title).font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
                    }
                }
            }
    }
}

/// 왼쪽 가장자리에서 오른쪽으로 쓸기(UIScreenEdgePanGestureRecognizer): Duo 세로에서 떠 있는 목록을 열고, 가로 접힘에서 목록을
/// 다시 붙인다. 화면 가장자리에서 시작한 끌기만 받아 탭·UIKit 목록 행은 그대로 닿는다. 스크롤 끌기는 이 쓸기가 실패한 뒤에
/// 시작하게(가장자리 밖이면 바로 실패) 해서 대화 내용 스크롤과 다투지 않는다. 열지 판단은 ChatLayoutMode.opensListFromEdge.
struct ChatListEdgeSwipe: UIGestureRecognizerRepresentable {
    let isEnabled: Bool
    let onOpen: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIScreenEdgePanGestureRecognizer {
        let recognizer = UIScreenEdgePanGestureRecognizer()
        recognizer.edges = .left
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIScreenEdgePanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIScreenEdgePanGestureRecognizer, context: Context) {
        let window = recognizer.view?.window
        switch recognizer.state {
        case .began:
            let point = recognizer.location(in: window)
            let moved = recognizer.translation(in: window)
            context.coordinator.startX = point.x - moved.x
        case .changed, .ended:
            let moved = recognizer.translation(in: window)
            guard !context.coordinator.fired,
                  ChatLayoutMode.opensListFromEdge(startX: context.coordinator.startX,
                                                   translation: CGSize(width: moved.x, height: moved.y)) else { return }
            context.coordinator.fired = true
            onOpen()
        default:
            break
        }
        if recognizer.state == .ended || recognizer.state == .cancelled || recognizer.state == .failed {
            context.coordinator.fired = false
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var startX: CGFloat = 0
        var fired = false

        /// 스크롤 뷰의 끌기는 가장자리 쓸기가 실패한 뒤에 시작한다.
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer.view is UIScrollView && otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

/// Duo 가로 목록 경계 끌기(UIPanGestureRecognizer). 두 칸 전체에 걸어 두고, 시작점이 손잡이 눌림 영역 안이고 가로로 더 움직일
/// 때만 시작한다(ChatLayoutMode.startsDividerDrag). 그 밖이면 바로 실패해 손잡이 자리의 세로 스크롤·탭·행 밀기가 그대로 닿는다.
/// 이동은 창 좌표 가로 거리. 시스템이 끌기를 취소하면(회전·백그라운드·끼어들기) onCancel.
struct ChatListDividerDrag: UIGestureRecognizerRepresentable {
    let handleFrame: CGRect
    let isEnabled: Bool
    let onChange: (CGFloat) -> Void
    let onEnd: (CGFloat) -> Void
    let onCancel: () -> Void

    func makeCoordinator(converter: CoordinateSpaceConverter) -> Coordinator { Coordinator() }

    func makeUIGestureRecognizer(context: Context) -> UIPanGestureRecognizer {
        let recognizer = UIPanGestureRecognizer()
        recognizer.maximumNumberOfTouches = 1
        recognizer.delegate = context.coordinator
        recognizer.isEnabled = isEnabled
        context.coordinator.handleFrame = handleFrame
        return recognizer
    }

    func updateUIGestureRecognizer(_ recognizer: UIPanGestureRecognizer, context: Context) {
        recognizer.isEnabled = isEnabled
        context.coordinator.handleFrame = handleFrame
    }

    func handleUIGestureRecognizerAction(_ recognizer: UIPanGestureRecognizer, context: Context) {
        let dx = recognizer.translation(in: nil).x
        switch recognizer.state {
        case .began, .changed: onChange(dx)
        case .ended: onEnd(dx)
        case .cancelled, .failed: onCancel()
        default: break
        }
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var handleFrame: CGRect = .zero

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return false }
            let location = pan.location(in: nil)
            let moved = pan.translation(in: nil)
            return ChatLayoutMode.startsDividerDrag(start: CGPoint(x: location.x - moved.x, y: location.y - moved.y),
                                                    handleFrame: handleFrame, velocity: pan.velocity(in: nil))
        }

        /// 스크롤 뷰의 끌기는 경계 끌기가 실패한 뒤에 시작한다(손잡이 밖·세로 끌기면 바로 실패).
        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                               shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            otherGestureRecognizer.view is UIScrollView && otherGestureRecognizer is UIPanGestureRecognizer
        }
    }
}

/// 오른쪽 칸 빈 상태: 대화를 고르지 않았을 때. `새 대화`는 오른쪽 칸에 새 대화 화면을 연다.
struct ChatSplitEmptyView: View {
    let onNewChat: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "bubble.left")
                .font(.largeTitle.weight(.light))
                .imageScale(.large)
                .foregroundStyle(Theme.muted)
                .accessibilityHidden(true)
            Text("대화 선택 시 여기에 표시")
                .font(.body)
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
            Button("새 대화", action: onNewChat)
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .accessibilityIdentifier("chatSplit.newChat")
        }
        .padding(.horizontal, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.bg)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chatSplit.empty")
    }
}

extension View {
    /// 넓은 화면의 오른쪽 칸이면 최대 폭으로 줄여 가운데 둔다. 한 칸 화면(nil)은 그대로.
    @ViewBuilder
    func chatReadableWidth(_ width: CGFloat?) -> some View {
        if let width {
            frame(maxWidth: width).frame(maxWidth: .infinity)
        } else {
            self
        }
    }
}

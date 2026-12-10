// 구현 목적: ChatView의 메시지 목록(설계 §3.1). SwiftUI ScrollView{LazyVStack} 대신 UICollectionView(ChatCollectionView +
// ChatListLayout + ChatListCoordinator)를 SwiftUI에 놓는다. 칸 값(rows)과 칸을 그리는 클로저(rowContent: ChatView의 행 뷰)를 받고,
// 버튼·가장자리·멈춤을 콜백으로 돌려준다. 목록은 .ignoresSafeArea(.container, edges: .vertical)로 내비 막대·입력창 밑까지 깔린다.
// 인셋(§3.5) = UIKit safeAreaInsets(내비 막대·탭 막대·홈 표시. 키보드는 목록 프레임이 줄어드는 것으로 온다) + bars(SwiftUI가 얹은
// 위 알림 띠·아래 입력창 높이: safeAreaInsets에 들어오지 않아 ChatView가 onGeometryChange로 재어 넘긴다, E1).
import SwiftUI
import UIKit

struct ChatMessageList: UIViewRepresentable {
    let rows: [ChatRowModel]
    let rowContent: (ChatRowModel) -> AnyView
    let environment: ChatRowEnvironment
    let commands: ChatListCommands
    /// SwiftUI가 목록 위·아래에 얹은 막대 높이(위: 알림 띠, 아래: 입력창). 목록이 안전 영역에 더해 인셋을 정한다(§3.5 대안, E1).
    var bars = EdgeInsets()
    /// 창 아래에 더 새 메시지가 있다(버튼을 늘 보인다).
    var hasNewer = false
    /// 행 최대 폭(넓은 화면 오른쪽 칸의 읽기 폭, 가운데 맞춤). nil이면 목록 폭 전체. 목록 자체는 칸 전체 폭이라 어디서나 끌 수 있다.
    var maxContentWidth: CGFloat?
    /// 다음 스냅숏을 0.35초 easeInOut으로 적용한다(접기·펼치기. Reduce Motion이면 무시).
    var animateNextApply = false
    /// `맨 아래로`를 보일지(값이 바뀔 때만 불린다).
    var onFollowChange: (Bool) -> Void = { _ in }
    /// 사용자가 맨 위·맨 아래 쪽으로 가며 그 끝에서 보이는 높이의 2배 안에 들어왔다(그쪽 페이지를 받을 때. 같은 쪽은 한 번에 하나).
    var onNearTop: (() -> Void)?
    var onNearBottom: (() -> Void)?
    /// 스크롤이 멈췄다, 또는 따라가는 중 새 행이 붙었다: 보던 메시지 id와 따라가는지(창을 자를 때).
    var onSettled: ((_ anchorMessageId: String?, _ following: Bool) -> Void)?

    func makeCoordinator() -> ChatListCoordinator { ChatListCoordinator() }

    func makeUIView(context: Context) -> ChatCollectionView {
        let layout = ChatListLayout()
        layout.maxItemWidth = maxContentWidth
        let cv = ChatCollectionView(frame: .zero, collectionViewLayout: layout)
        cv.backgroundColor = .clear
        cv.contentInsetAdjustmentBehavior = .never
        cv.keyboardDismissMode = .interactive
        cv.allowsSelection = false
        cv.alwaysBounceVertical = true
        cv.selfSizingInvalidation = .enabledIncludingConstraints
        cv.accessibilityIdentifier = "chat.scroll"
        context.coordinator.attach(cv, layout: layout)
        apply(context)
        commands.coordinator = context.coordinator
        return cv
    }

    func updateUIView(_ cv: ChatCollectionView, context: Context) {
        (cv.collectionViewLayout as? ChatListLayout)?.maxItemWidth = maxContentWidth
        apply(context)
        if commands.coordinator !== context.coordinator { commands.coordinator = context.coordinator }
    }

    private func apply(_ context: Context) {
        let c = context.coordinator
        c.rowContent = rowContent
        c.environment = environment
        c.onFollowChange = onFollowChange
        c.onNearTop = onNearTop
        c.onNearBottom = onNearBottom
        c.onSettled = onSettled
        c.hasNewer = hasNewer
        c.bars = UIEdgeInsets(top: bars.top, left: 0, bottom: bars.bottom, right: 0)
        c.reduceMotion = context.environment.accessibilityReduceMotion
        c.update(rows: rows, animate: animateNextApply)
    }
}

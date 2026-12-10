// 구현 목적: 대화 목록의 두뇌(설계 §3.1–3.4, §3.6). diffable 데이터 소스로 칸을 넣고·지우고·다시 구성하며, 따라가기 상태 기계
// (ChatFollow)를 UIKit 신호로 돌리고, 앵커(보던 행)를 기록·복원하고, 보정 값(ChatCollectionView.layoutSubviews가 쓴다)을 정한다.
// 스크롤을 일으키는 것: ① layoutSubviews 보정 ② didSend ③ `↓` ④ 검색 이동 ⑤ 사용자. 그 밖은 버그다.
// SwiftUI로 가는 알림(버튼·가장자리·멈춤)은 값이 바뀔 때만, 레이아웃 패스 밖(다음 차례)에서 보낸다.
// 창(§4.1): 사용자가 끌거나 감속하며 위·아래 끝 쪽으로 가는 중 끝에서 보이는 높이 2배 안이면 그쪽 페이지를 한 번 묻는다
// (ChatEdgeFetch: 같은 쪽은 하나만, 실패한 쪽은 그 끝을 벗어날 때까지 다시 묻지 않는다). 자르기는 멈춘 뒤와 따라가며 새 행이 붙은 뒤.
import SwiftUI
import UIKit

@MainActor
final class ChatListCoordinator: NSObject, UICollectionViewDelegate, ChatListLayoutSource {
    var rowContent: (ChatRowModel) -> AnyView = { _ in AnyView(EmptyView()) }
    var environment: ChatRowEnvironment?
    var onFollowChange: ((Bool) -> Void)?
    var onNearTop: (() -> Void)?
    var onNearBottom: (() -> Void)?
    /// 스크롤이 멈췄다, 또는 따라가는 중 맨 아래에 새 행이 붙었다: 보던 메시지 id와 따라가는지(창 자르기 기준).
    var onSettled: ((_ anchorMessageId: String?, _ following: Bool) -> Void)?
    /// SwiftUI가 목록 위·아래에 얹은 막대 높이(위: 오프라인·알림 띠, 아래: 입력창). UIKit safeAreaInsets에는 들어오지 않는다(E1).
    var bars = UIEdgeInsets.zero {
        didSet { if oldValue != bars { collectionView?.setNeedsLayout() } }
    }
    var hasNewer = false {
        didSet {
            guard oldValue != hasNewer else { return }
            if !hasNewer { reachedLatest = true }
            collectionView?.setNeedsLayout()
        }
    }
    var reduceMotion = false

    private(set) var state: FollowState = .following
    private weak var collectionView: ChatCollectionView?
    private weak var layout: ChatListLayout?
    private var dataSource: UICollectionViewDiffableDataSource<Int, String>?
    private var models: [String: ChatRowModel] = [:]
    private var order: [String] = []
    private var orderSet: Set<String> = []
    private var versions: [String: Int] = [:]
    private var submitted: [ChatRowModel]?
    private var pending: [ChatRowModel]?
    private var pendingAnimate = false
    private var applyScheduled = false
    /// 보던 행: id와 `행 위끝 - 오프셋`(화면 위 위치).
    private(set) var anchor: (id: String, delta: CGFloat)?
    /// `↓` 애니메이션 중: 따라가기 보정이 맨 아래로 끌어내리지 않는다(끝 너머 막기만 한다). 끝 알림이 오지 않아도
    /// (목록이 창을 떠남, 애니메이션이 끊김) 0.5초 뒤 또는 창을 떠날 때 푼다.
    private var animatingToBottom = false
    /// 지금 `↓` 애니메이션의 번호(늦게 온 시간 초과가 다음 애니메이션을 풀지 않게).
    private var bottomAnimation = 0
    /// 끄는 중에 스냅숏이 바뀌었다(접힘·새 행): 다음 보정에서 한 번 앵커를 복원한다(손가락 아래 내용이 튀지 않게).
    private var restoreWhileDragging = false
    private var shownButton: Bool?
    /// 위·아래 페이지 미리 받기.
    private var older = ChatEdgeFetch()
    private var newer = ChatEdgeFetch()
    /// 사용자 스크롤에서 마지막으로 본 오프셋(어느 쪽으로 가는지). 보정·명령이 옮긴 뒤에도 맞춘다.
    private var lastScrollY: CGFloat?
    /// 마지막 일반 행(따라가는 중 새 행이 붙었는지).
    private var lastRegularId: String?
    /// 검색 이동을 기다리는 메시지(그 메시지가 든 칸이 — 묶음이면 펼쳐져 — 들어오면 옮긴다).
    private var pendingJump: String?
    /// 검색 이동 뒤: 앵커를 대상 칸에 묶어 둔다(사용자가 끌거나 다른 명령이 올 때까지 다시 재지 않는다).
    private var anchorPinned = false
    /// 상태 막대를 눌러 맨 위로 가는 중(시스템 애니메이션: 사용자 스크롤로 본다).
    private var scrollingToTop = false
    /// `↓`를 눌러 창을 최신 페이지로 바꾸는 중(사용자가 끌기 시작하면 푼다).
    private var followArmed = false
    /// 다음 칸 목록을 적용할 때 따라가기로 바꾼다(최신 페이지로 바뀐 창이 처음부터 맨 아래에 보이게).
    private var followNextApply = false
    /// 창이 방금 최신에 닿았다(hasNewer true → false): 다음 적용 뒤 창 끝 44pt 안이면 다시 따라간다.
    private var reachedLatest = false

    // MARK: - 연결

    func attach(_ cv: ChatCollectionView, layout: ChatListLayout) {
        collectionView = cv
        self.layout = layout
        layout.source = self
        let registration = UICollectionView.CellRegistration<ChatHostingCell, String> { [weak self] cell, _, id in
            guard let self, let model = self.models[id] else { return }
            self.configure(cell, model)
        }
        dataSource = UICollectionViewDiffableDataSource<Int, String>(collectionView: cv) { cv, indexPath, id in
            cv.dequeueConfiguredReusableCell(using: registration, for: indexPath, item: id)
        }
        cv.delegate = self
        cv.correction = { [weak self] cv in self?.correction(cv) ?? (cv.contentInset, nil) }
        cv.didCorrect = { [weak self] cv in self?.afterCorrection(cv) }
        cv.windowChanged = { [weak self] cv in if cv.window == nil { self?.endBottomAnimation() } }
    }

    private func configure(_ cell: ChatHostingCell, _ model: ChatRowModel) {
        cell.host(rowContent(model), environment: environment, id: model.id)
    }

    // MARK: - 스냅숏

    /// SwiftUI가 넘긴 칸 목록. 바뀌었으면 다음 차례에 한 번만 적용한다(updateUIView가 여러 번 불려도).
    func update(rows: [ChatRowModel], animate: Bool) {
        guard rows != (pending ?? submitted) else { return }
        pending = rows
        pendingAnimate = pendingAnimate || animate
        guard !applyScheduled else { return }
        applyScheduled = true
        DispatchQueue.main.async { [weak self] in self?.applyPending() }
    }

    private func applyPending() {
        applyScheduled = false
        guard let rows = pending, let cv = collectionView, let dataSource else { return }
        pending = nil
        let animate = pendingAnimate && !reduceMotion
        pendingAnimate = false
        let oldRows = submitted ?? []
        submitted = rows
        let newIds = rows.map(\.id)
        let newSet = Set(newIds)
        let changed = ChatRowModel.reconfigureIds(old: oldRows, new: rows)
        for id in changed { versions[id, default: 0] += 1 }
        replaceAnchorIfRemoved(newIds: newSet, in: cv)
        models = Dictionary(rows.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var snapshot = NSDiffableDataSourceSnapshot<Int, String>()
        snapshot.appendSections([0])
        snapshot.appendItems(newIds)
        snapshot.reconfigureItems(changed)
        order = newIds
        if followNextApply {
            followNextApply = false
            animatingToBottom = false
            send(.tappedBottom)
        }
        if case .dragging = state { restoreWhileDragging = true }
        cv.isApplying = true
        if animate {
            cv.allowsAnimatedLayout = true
            UIView.animate(withDuration: 0.35, delay: 0, options: [.curveEaseInOut, .allowUserInteraction]) {
                dataSource.apply(snapshot, animatingDifferences: true)
                cv.layoutIfNeeded()
            }
            cv.allowsAnimatedLayout = false
        } else {
            dataSource.apply(snapshot, animatingDifferences: false)
        }
        cv.isApplying = false
        if newSet != orderSet {  // 스트리밍처럼 행 집합이 그대로면 정리할 것이 없다(뜨거운 길)
            orderSet = newSet
            versions = versions.filter { newSet.contains($0.key) }
            layout?.pruneCache(keeping: newSet)
        }
        cv.setNeedsLayout()
        cv.layoutIfNeeded()
        if reachedLatest {
            // 마지막 뒤 페이지가 행을 붙이지 않았으면 보던 자리가 곧 최신 끝이다: 다시 따라간다. 행이 붙었으면 그대로 둔다.
            reachedLatest = false
            if state == .detached, distance(cv) <= ChatFollow.threshold {
                send(.reachedLatest)
                cv.setNeedsLayout()
                cv.layoutIfNeeded()
            }
        }
        older.applied(loading: rows.first.map { $0.content == .loadOlder(loading: true) } ?? false,
                      edge: rows.first(where: \.isRegular)?.id)
        newer.applied(loading: rows.contains { $0.content == .loadNewer(loading: true) },
                      edge: rows.last(where: \.isRegular)?.id)
        let last = rows.last(where: \.isRegular)?.id
        if state == .following, let previous = lastRegularId, last != previous { settled() }  // 따라가며 새 행: 위를 자를 때
        lastRegularId = last
        tryPendingJump()
    }

    /// 앵커 행이 지워지면 옛 순서에서 그다음(없으면 그 앞) 남는 일반 행으로 바꾼다. 화면 위치는 지우기 전 프레임으로 잰다.
    private func replaceAnchorIfRemoved(newIds: Set<String>, in cv: ChatCollectionView) {
        guard let current = anchor, !newIds.contains(current.id), let at = order.firstIndex(of: current.id) else { return }
        anchorPinned = false
        let candidates = Array(order[(at + 1)...]) + order[..<at].reversed()
        for id in candidates where newIds.contains(id) && models[id]?.isRegular == true {
            if let f = layout?.frame(of: id) {
                anchor = (id, f.minY - cv.contentOffset.y)
                return
            }
        }
        anchor = nil
    }

    // MARK: - ChatListLayoutSource

    func itemId(at index: Int) -> String? {
        index < order.count ? order[index] : dataSource?.itemIdentifier(for: IndexPath(item: index, section: 0))
    }

    func contentVersion(of id: String) -> Int { versions[id] ?? 0 }

    func estimatedHeight(of id: String) -> CGFloat { models[id]?.estimatedHeight ?? 44 }

    var anchorId: String? { anchor?.id }

    // MARK: - 보정(§3.4): ChatCollectionView.layoutSubviews에서만 불린다

    /// 내비 막대·키보드·홈 표시(UIKit 안전 영역) + SwiftUI 막대(위 띠·입력창) + 여백 8.
    static func insets(safeArea: UIEdgeInsets, bars: UIEdgeInsets) -> UIEdgeInsets {
        UIEdgeInsets(top: safeArea.top + bars.top + 8, left: 0, bottom: safeArea.bottom + bars.bottom + 8, right: 0)
    }

    private func correction(_ cv: ChatCollectionView) -> (insets: UIEdgeInsets, offset: CGFloat?) {
        let content = cv.contentSize.height, height = cv.bounds.height
        let insets = ChatListGeometry.bottomAligned(Self.insets(safeArea: cv.safeAreaInsets, bars: bars),
                                                    contentHeight: content, boundsHeight: height)
        guard height > 0 else { return (insets, nil) }
        let maxOffset = ChatListGeometry.maxOffset(contentHeight: content, boundsHeight: height, insets: insets)
        var target = cv.contentOffset.y
        switch state {
        case .dragging:
            // 손가락이 정한다(고무줄 당김 포함, 끝 너머 막기 없음). 위쪽 실측은 레이아웃이 상쇄한다.
            // 끄는 중 스냅숏이 바뀐 차례만 앵커를 복원한다.
            guard restoreWhileDragging else { return (insets, nil) }
            restoreWhileDragging = false
            guard let anchor, let f = layout?.frame(of: anchor.id) else { return (insets, nil) }
            return (insets, f.minY - anchor.delta)
        case .following:
            // `↓` 애니메이션 중에는 그 애니메이션이 내려간다: 끝 너머 막기만 한다(그 사이 접혀 내용이 줄어도 빈 바탕이 보이지 않게).
            if !animatingToBottom { target = maxOffset }
        case .detached:
            if let anchor, let f = layout?.frame(of: anchor.id) {
                target = f.minY - anchor.delta
            }
        }
        return (insets, ChatListGeometry.clamp(target, contentHeight: content, boundsHeight: height, insets: insets))
    }

    private func afterCorrection(_ cv: ChatCollectionView) {
        recordAnchor(cv)
        lastScrollY = cv.contentOffset.y
        evaluate(cv)
    }

    // MARK: - 앵커

    /// 보이는 영역 위끝에 걸친 첫 일반 행. 검색 이동으로 묶어 둔 동안은 그대로 둔다.
    private func recordAnchor(_ cv: ChatCollectionView) {
        guard let layout, !anchorPinned else { return }
        let top = cv.contentOffset.y + cv.contentInset.top
        for id in layout.orderedIds where models[id]?.isRegular == true {
            guard let f = layout.frame(of: id) else { continue }
            if f.maxY > top {
                anchor = (id, f.minY - cv.contentOffset.y)
                return
            }
        }
    }

    // MARK: - 알림(값이 바뀔 때만, 다음 차례에)

    private func distance(_ cv: UIScrollView) -> CGFloat {
        let insets = cv.contentInset
        return ChatListGeometry.maxOffset(contentHeight: cv.contentSize.height, boundsHeight: cv.bounds.height, insets: insets)
            - cv.contentOffset.y
    }

    private func evaluate(_ cv: ChatCollectionView) {
        guard !order.isEmpty else { notifyButton(hasNewer); return }
        notifyButton(ChatFollow.showsButton(state, distance: distance(cv), hasNewer: hasNewer))
    }

    /// 미리 받기(§4.1): 사용자가 끌거나 감속하며 끝 쪽으로 가는 중, 그 끝에서 보이는 높이의 2배 안이면 그쪽 페이지를 묻는다.
    /// 사용자 스크롤에서만 본다: 가만히 있는 화면이 위·아래를 번갈아 받고 자르며 돌지 않게.
    private func prefetch(_ cv: ChatCollectionView) {
        let y = cv.contentOffset.y
        defer { lastScrollY = y }
        guard cv.isDragging || cv.isDecelerating, let lastY = lastScrollY, !order.isEmpty else { return }
        let visible = max(1, cv.bounds.height - cv.contentInset.top - cv.contentInset.bottom)
        let top = y - ChatListGeometry.minOffset(insets: cv.contentInset) < 2 * visible
        let bottom = distance(cv) < 2 * visible
        if !top { older.left() }
        if !bottom { newer.left() }
        if top, y < lastY, older.shouldAsk(available: models[ChatRowModel.loadOlderId] != nil), let onNearTop {
            DispatchQueue.main.async { onNearTop() }
        }
        if bottom, y > lastY, newer.shouldAsk(available: hasNewer), let onNearBottom {
            DispatchQueue.main.async { onNearBottom() }
        }
    }

    /// 창을 자를 기준(ChatStore.TrimAnchor): 보던 칸의 첫 메시지와 따라가는지.
    var trimAnchor: (anchorId: String?, following: Bool) {
        (anchor.flatMap { models[$0.id]?.messages.first?.id }, state == .following)
    }

    private func notifyButton(_ shows: Bool) {
        guard shows != shownButton else { return }
        shownButton = shows
        guard let onFollowChange else { return }
        DispatchQueue.main.async { onFollowChange(shows) }
    }

    private func send(_ event: FollowEvent) {
        guard let cv = collectionView else { return }
        switch event {
        case .opened, .beganDragging, .scrolledToTop, .tappedBottom, .sent, .reachedLatest:  // 자리가 정해졌다: 검색 이동을 놓는다
            anchorPinned = false
            pendingJump = nil
        default: break
        }
        state = ChatFollow.reduce(state, event, distance: distance(cv), hasNewer: hasNewer)
        evaluate(cv)
    }

    private func settled() {
        guard let onSettled else { return }
        let (id, following) = trimAnchor
        DispatchQueue.main.async { onSettled(id, following) }
    }

    // MARK: - UIScrollViewDelegate

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard let cv = collectionView, !cv.isAdjusting, !cv.isApplying else { return }
        // 앵커는 사용자 스크롤(끌기·감속·상태 막대로 맨 위)에서만 다시 잰다. 칸 실측(contentOffsetAdjustment)·스냅숏이 옮긴
        // 오프셋으로 재면 보정이 앵커를 복원하기 전에 앵커가 바뀌어 앞 페이지가 붙을 때 화면이 튄다(보정 뒤에는 afterCorrection이 잰다).
        if cv.isTracking || cv.isDragging || cv.isDecelerating || scrollingToTop { recordAnchor(cv) }
        evaluate(cv)
        prefetch(cv)
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        followArmed = false
        followNextApply = false
        scrollingToTop = false
        animatingToBottom = false
        restoreWhileDragging = false
        send(.beganDragging)
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        send(.endedDragging(willDecelerate: decelerate))
        if !decelerate {
            collectionView?.setNeedsLayout()
            settled()
        }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
        send(.endedDecelerating)
        collectionView?.setNeedsLayout()
        settled()
    }

    func scrollViewShouldScrollToTop(_ scrollView: UIScrollView) -> Bool {
        followArmed = false  // 맨 위로 가기로 했다: 끌기처럼 `↓`의 따라가기를 푼다
        followNextApply = false
        animatingToBottom = false
        scrollingToTop = true
        send(.scrolledToTop)
        return true
    }

    func scrollViewDidScrollToTop(_ scrollView: UIScrollView) {
        scrollingToTop = false
        settled()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        animatingToBottom = false
        collectionView?.setNeedsLayout()  // 가는 동안 자란 만큼 보정이 마저 내린다
        settled()
    }

    /// `↓` 애니메이션을 시작한다: 끝 알림이 오지 않아도 0.5초 뒤 푼다.
    private func beginBottomAnimation() {
        animatingToBottom = true
        bottomAnimation += 1
        let token = bottomAnimation
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self, self.bottomAnimation == token else { return }
            self.endBottomAnimation()
        }
    }

    /// `↓` 애니메이션을 푼다(끝 알림 없이 끝났다): 따라가기 보정이 맨 아래로 마저 내린다.
    private func endBottomAnimation() {
        guard animatingToBottom else { return }
        animatingToBottom = false
        collectionView?.setNeedsLayout()
    }

    // MARK: - 명령(ChatListCommands)

    /// `↓` 애니메이션 중인지(단위 테스트).
    var isAnimatingToBottom: Bool { animatingToBottom }

    /// 대화를 (다시) 열었다(최종 검토 I1): 창이 없어 최신부터 받거나(처음 열기, 떠날 때 지움) 떠날 때 보던 행이 잘려 나갔다.
    /// 따라가기로 돌아가 새 창이 맨 아래에 선다. 남은 행이 없어 앵커가 없을 때 옛 숫자 오프셋을 새 내용에 끼워 맞춰 아무 데나
    /// 서지 않게. 검색 이동을 기다리는 화면은 부르지 않는다(ChatView).
    func opened() {
        flush()
        followArmed = false
        followNextApply = false
        animatingToBottom = false
        restoreWhileDragging = false
        send(.opened)
        collectionView?.setNeedsLayout()
    }

    /// 적용을 기다리는 스냅숏이 있으면 지금 적용한다(명령이 새 칸 위치로 가게).
    private func flush() {
        if applyScheduled { applyPending() }
    }

    func didSend() {
        flush()
        animatingToBottom = false
        send(.sent)
        collectionView?.setNeedsLayout()
    }

    /// §3.6: 따라가기로 바꾸고 맨 아래로. 멀면(보이는 높이의 2배 넘게) 먼저 한 화면 앞까지 바로 옮긴 뒤 남은 만큼만 움직인다
    /// (그 사이 짐작 높이 행이 실측되며 끝이 바뀌어도 닿은 뒤 보정이 마저 맞춘다).
    func scrollToBottom(animated: Bool) {
        flush()
        guard let cv = collectionView else { return }
        send(.tappedBottom)
        guard animated, !reduceMotion else {
            animatingToBottom = false
            cv.setNeedsLayout()
            cv.layoutIfNeeded()
            return
        }
        // 가는 동안(먼저 옮기기의 레이아웃 포함) 따라가기 보정이 맨 아래로 바로 끌어내리지 않게 먼저 표시한다.
        beginBottomAnimation()
        let visible = cv.bounds.height - cv.contentInset.top - cv.contentInset.bottom
        var maxOffset = ChatListGeometry.maxOffset(contentHeight: cv.contentSize.height, boundsHeight: cv.bounds.height,
                                                   insets: cv.contentInset)
        if maxOffset - cv.contentOffset.y > 2 * visible {
            cv.adjust { cv.contentOffset.y = maxOffset - visible }
            cv.layoutIfNeeded()
            maxOffset = ChatListGeometry.maxOffset(contentHeight: cv.contentSize.height, boundsHeight: cv.bounds.height,
                                                   insets: cv.contentInset)
        }
        guard abs(maxOffset - cv.contentOffset.y) > 1 else {
            animatingToBottom = false  // 이미 맨 아래: 끝 알림(scrollViewDidEndScrollingAnimation)이 오지 않는다
            cv.setNeedsLayout()
            return
        }
        cv.setContentOffset(CGPoint(x: cv.contentOffset.x, y: maxOffset), animated: true)
    }

    /// `↓`를 눌렀고 창을 최신 페이지로 바꾸려 한다(§3.6, hasNewer): 바뀐 창이 오면 따라가도 된다. 그 전에 사용자가 끌면 푼다.
    func armFollow() { followArmed = true }

    /// 창이 최신 페이지로 바뀌었다: 그 칸 목록을 적용할 때 따라가기로 바꿔 처음부터 맨 아래에 둔다(armFollow 뒤 끌지 않았을 때만).
    func followNextRows() {
        guard followArmed else { return }
        followArmed = false
        followNextApply = true
    }

    /// 최신 페이지를 받지 못했다: 따라가기 준비를 푼다.
    func cancelFollow() {
        followArmed = false
        followNextApply = false
    }

    /// 검색 이동 시작(§3.8 ①): 창을 바꾸기 전에 따라가기를 멈춘다(보정이 맨 아래로 끌지 않게).
    func beginJump() {
        flush()
        send(.searchJump)
    }

    /// 검색 이동(§3.8 ④): 그 메시지가 든 칸이 — 묶음이면 펼쳐져 — 목록에 들어오면 가운데로 둔다(지금 없으면 들어오는 적용 뒤).
    /// 1초 안에 펼친 칸이 오지 않으면 있는 칸으로 옮긴다.
    func jump(to messageId: String) {
        send(.searchJump)
        pendingJump = messageId
        flush()
        tryPendingJump()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self, self.pendingJump == messageId else { return }
            self.tryPendingJump(force: true)
        }
    }

    private func tryPendingJump(force: Bool = false) {
        guard let target = pendingJump else { return }
        guard state == .detached else { pendingJump = nil; return }
        guard let id = order.first(where: { models[$0]?.messages.contains { $0.id == target } == true }) else { return }
        if !force, case .activity = models[id]?.content, models[id]?.expanded != true { return }
        pendingJump = nil
        center(id, pass: 1)
    }

    /// 칸을 보이는 영역 가운데로(화면보다 크면 위끝을 맞춘다). 앵커를 그 칸에 묶고, 다음 차례에 실측된 위치로 한 번 더 맞춘다.
    private func center(_ id: String, pass: Int) {
        guard let cv = collectionView, let layout, state == .detached else { return }
        cv.layoutIfNeeded()
        guard let f = layout.frame(of: id) else { return }
        let insets = cv.contentInset
        let visible = cv.bounds.height - insets.top - insets.bottom
        let goal = f.height > visible ? f.minY - insets.top : f.midY - insets.top - visible / 2
        let y = ChatListGeometry.clamp(goal, contentHeight: cv.contentSize.height, boundsHeight: cv.bounds.height, insets: insets)
        anchor = (id, f.minY - y)
        anchorPinned = true
        cv.adjust { cv.contentOffset.y = y }
        // 새 자리의 칸이 실측된다. 앵커가 대상 칸이라 그 위 칸의 실측은 대상을 움직이지 않는다.
        cv.setNeedsLayout()
        cv.layoutIfNeeded()
        guard pass == 1 else { return }
        DispatchQueue.main.async { [weak self] in self?.center(id, pass: 2) }
    }
}

/// 한쪽 끝(위·아래)의 페이지 미리 받기 상태(순수, 단위 테스트). 같은 쪽은 한 번에 하나만 묻고, 받기가 끝났는데 그 끝 칸이
/// 그대로면(실패·버림) 그 끝을 벗어날 때까지 다시 묻지 않는다(오프라인에서 스크롤마다 요청을 되풀이하지 않게).
/// 받는 중인지와 끝 칸은 적용된 칸 목록(`이전/이후 메시지 더 보기` 칸의 loading, 첫·마지막 일반 칸)으로 안다.
struct ChatEdgeFetch: Equatable {
    /// 물었고 아직 받기 시작을 보지 못했다.
    private(set) var asked = false
    /// 지난 받기가 아무것도 붙이지 못했다.
    private(set) var blocked = false
    private(set) var loading = false
    private var edge: String?
    private var startEdge: String?

    /// 칸 목록을 적용했다: 받는 중인지와 그쪽 끝 칸 id.
    mutating func applied(loading now: Bool, edge newEdge: String?) {
        if newEdge != edge { asked = false }
        if now, !loading {
            asked = false
            startEdge = newEdge
        }
        if !now, loading, newEdge == startEdge { blocked = true }
        loading = now
        edge = newEdge
    }

    /// 끝 가까이에서 그쪽으로 간다: 물어야 하면 true(물은 것으로 둔다). available = 그쪽에 더 받을 것이 있다.
    mutating func shouldAsk(available: Bool) -> Bool {
        guard available, !asked, !blocked, !loading else { return false }
        asked = true
        return true
    }

    /// 끝에서 멀어졌다: 다시 다가가면 묻는다.
    mutating func left() {
        asked = false
        blocked = false
    }
}

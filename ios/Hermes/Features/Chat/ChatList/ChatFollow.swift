// 구현 목적: 대화 목록의 따라가기 상태 기계(설계 §3.3)와 `맨 아래로` 버튼 규칙. UIKit 신호를 사건으로 받는 순수 함수라 단위 테스트한다.
// distance = maxOffset - contentOffset.y(맨 아래까지 남은 거리). 상태를 바꾸는 사건은 아래 목록뿐이고, 스크롤 위치 자체는 바꾸지 않는다.
import CoreGraphics

/// following: 맨 아래를 따라간다. dragging: 손가락이 끄는 중(감속 포함). detached: 사용자가 둔 자리(앵커)를 지킨다.
enum FollowState: Equatable {
    case following
    case dragging(wasFollowing: Bool)
    case detached
}

enum FollowEvent: Equatable {
    /// 대화를 열었다(검색 대상 없음).
    case opened
    /// scrollViewWillBeginDragging.
    case beganDragging
    /// scrollViewDidEndDragging. 감속이 이어지면 감속이 끝날 때 판단한다.
    case endedDragging(willDecelerate: Bool)
    /// scrollViewDidEndDecelerating.
    case endedDecelerating
    /// 상태 막대를 눌러 맨 위로(scrollViewShouldScrollToTop).
    case scrolledToTop
    /// `맨 아래로` 버튼.
    case tappedBottom
    /// 내가 보냈다(ChatListCommands.didSend).
    case sent
    /// 검색 결과로 이동을 시작했다.
    case searchJump
    /// 창이 최신에 닿았고(hasNewer가 꺼졌다) 사용자가 둔 자리가 그 끝 44pt 안이다.
    case reachedLatest
}

enum ChatFollow {
    /// 맨 아래에서 이만큼 안에 놓으면 따라가기로 돌아간다. 버튼도 이보다 멀 때만 보인다.
    static let threshold: CGFloat = 44

    /// hasNewer: 창 아래에 더 새 메시지가 있다(창이 최신에 붙지 않았다). 그때는 창 끝에 놓아도 따라가지 않는다:
    /// 따라가면 뒤 페이지가 붙을 때 새 맨 아래로 내려가 받은 페이지를 건너뛴다.
    static func reduce(_ s: FollowState, _ e: FollowEvent, distance: CGFloat, hasNewer: Bool = false) -> FollowState {
        switch e {
        case .opened, .tappedBottom, .sent:
            return .following
        case .reachedLatest:
            return s == .detached && distance <= threshold ? .following : s
        case .scrolledToTop, .searchJump:
            return .detached
        case .beganDragging:
            // 감속 중에 다시 잡으면 처음 끌기 전의 상태를 그대로 들고 간다.
            if case let .dragging(was) = s { return .dragging(wasFollowing: was) }
            return .dragging(wasFollowing: s == .following)
        case let .endedDragging(willDecelerate):
            guard case .dragging = s, !willDecelerate else { return s }
            return settled(distance, hasNewer: hasNewer)
        case .endedDecelerating:
            guard case .dragging = s else { return s }
            return settled(distance, hasNewer: hasNewer)
        }
    }

    /// 버튼 = 사용자가 둔 자리에서 맨 아래가 44pt보다 멀다, 또는 창 아래에 더 새 메시지가 있다(hasNewer).
    /// 따라가던 중 시작한 끌기는 놓을 때까지 숨긴다(44pt 안으로 살짝 끌었다 놓아 맨 아래로 돌아갈 때 깜빡이지 않게).
    /// 사용자가 둔 자리에서 시작한 끌기는 detached와 같다.
    static func showsButton(_ s: FollowState, distance: CGFloat, hasNewer: Bool) -> Bool {
        if hasNewer { return true }
        switch s {
        case .following, .dragging(wasFollowing: true): return false
        case .detached, .dragging(wasFollowing: false): return distance > threshold
        }
    }

    private static func settled(_ distance: CGFloat, hasNewer: Bool) -> FollowState {
        distance <= threshold && !hasNewer ? .following : .detached
    }
}

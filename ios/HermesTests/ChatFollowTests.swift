// 구현 목적: 대화 목록 따라가기 상태 기계(ChatFollow.reduce)와 `맨 아래로` 버튼 규칙(showsButton) 단위 테스트. 설계 §3.3 표를 한 줄씩 옮겼다.
// distance = maxOffset - contentOffset.y(맨 아래까지 남은 거리), 임계값 44pt.
import XCTest
@testable import Hermes

final class ChatFollowTests: XCTestCase {
    private let all: [FollowState] = [.following, .dragging(wasFollowing: true), .dragging(wasFollowing: false), .detached]

    // MARK: - 상태표

    func testOpeningAlwaysFollows() {
        for s in all { XCTAssertEqual(ChatFollow.reduce(s, .opened, distance: 900), .following, "\(s)") }
    }

    func testBeginDraggingRemembersWhetherItWasFollowing() {
        XCTAssertEqual(ChatFollow.reduce(.following, .beganDragging, distance: 0), .dragging(wasFollowing: true))
        XCTAssertEqual(ChatFollow.reduce(.detached, .beganDragging, distance: 300), .dragging(wasFollowing: false))
        // 감속 중 다시 잡으면 처음 끌기 전 상태를 그대로 든다.
        XCTAssertEqual(ChatFollow.reduce(.dragging(wasFollowing: true), .beganDragging, distance: 500), .dragging(wasFollowing: true))
        XCTAssertEqual(ChatFollow.reduce(.dragging(wasFollowing: false), .beganDragging, distance: 5), .dragging(wasFollowing: false))
    }

    func testReleaseWithin44FollowsAgain() {
        for wasFollowing in [true, false] {
            let s = FollowState.dragging(wasFollowing: wasFollowing)
            XCTAssertEqual(ChatFollow.reduce(s, .endedDragging(willDecelerate: false), distance: 0), .following)
            XCTAssertEqual(ChatFollow.reduce(s, .endedDragging(willDecelerate: false), distance: 44), .following, "44pt까지는 맨 아래")
            XCTAssertEqual(ChatFollow.reduce(s, .endedDecelerating, distance: 30), .following)
        }
    }

    func testReleaseFartherThan44Detaches() {
        for wasFollowing in [true, false] {
            let s = FollowState.dragging(wasFollowing: wasFollowing)
            XCTAssertEqual(ChatFollow.reduce(s, .endedDragging(willDecelerate: false), distance: 44.5), .detached)
            XCTAssertEqual(ChatFollow.reduce(s, .endedDecelerating, distance: 240), .detached)
        }
    }

    func testDecelerationDefersTheDecision() {
        let s = FollowState.dragging(wasFollowing: true)
        XCTAssertEqual(ChatFollow.reduce(s, .endedDragging(willDecelerate: true), distance: 600), s, "감속이 끝날 때 판단한다")
        XCTAssertEqual(ChatFollow.reduce(s, .endedDragging(willDecelerate: true), distance: 0), s)
    }

    func testDragEndSignalsOutsideDraggingChangeNothing() {
        XCTAssertEqual(ChatFollow.reduce(.following, .endedDecelerating, distance: 800), .following)
        XCTAssertEqual(ChatFollow.reduce(.detached, .endedDecelerating, distance: 0), .detached)
        XCTAssertEqual(ChatFollow.reduce(.detached, .endedDragging(willDecelerate: false), distance: 0), .detached)
    }

    func testStatusBarTapDetaches() {
        for s in all { XCTAssertEqual(ChatFollow.reduce(s, .scrolledToTop, distance: 0), .detached, "\(s)") }
    }

    func testScrollToBottomButtonFollows() {
        for s in all { XCTAssertEqual(ChatFollow.reduce(s, .tappedBottom, distance: 5000), .following, "\(s)") }
    }

    func testSendFollows() {
        for s in all { XCTAssertEqual(ChatFollow.reduce(s, .sent, distance: 5000), .following, "\(s)") }
    }

    func testSearchJumpDetaches() {
        for s in all { XCTAssertEqual(ChatFollow.reduce(s, .searchJump, distance: 0), .detached, "\(s)") }
    }

    // MARK: - 버튼

    func testButtonShowsOnlyWhenDetachedFartherThan44() {
        XCTAssertFalse(ChatFollow.showsButton(.detached, distance: 44, hasNewer: false), "44pt 안이면 숨김")
        XCTAssertTrue(ChatFollow.showsButton(.detached, distance: 44.5, hasNewer: false))
        XCTAssertFalse(ChatFollow.showsButton(.following, distance: 900, hasNewer: false), "따라가는 중이면 멀어도 숨김(자라는 중)")
    }

    func testButtonWhileDragging() {
        XCTAssertFalse(ChatFollow.showsButton(.dragging(wasFollowing: true), distance: 400, hasNewer: false),
                       "따라가던 중 시작한 끌기는 놓을 때까지 숨김")
        XCTAssertTrue(ChatFollow.showsButton(.dragging(wasFollowing: false), distance: 400, hasNewer: false),
                      "둔 자리에서 시작한 끌기는 detached와 같다")
        XCTAssertFalse(ChatFollow.showsButton(.dragging(wasFollowing: false), distance: 20, hasNewer: false))
    }

    func testButtonAlwaysShowsWhenNewerMessagesAreOutsideTheWindow() {
        for s in all { XCTAssertTrue(ChatFollow.showsButton(s, distance: 0, hasNewer: true), "\(s)") }
    }

    /// 창 아래에 더 새 메시지가 있으면(hasNewer) 창 끝 44pt 안에 놓아도 따라가지 않는다: 따라가면 뒤 페이지가 붙을 때
    /// 보정이 새 맨 아래로 내려가 받은 페이지를 건너뛴다.
    func testSettlingNearTheBottomOfANonLatestWindowStaysDetached() {
        XCTAssertEqual(ChatFollow.reduce(.dragging(wasFollowing: false), .endedDragging(willDecelerate: false),
                                         distance: 10, hasNewer: true), .detached)
        XCTAssertEqual(ChatFollow.reduce(.dragging(wasFollowing: true), .endedDecelerating, distance: 0, hasNewer: true), .detached)
        XCTAssertEqual(ChatFollow.reduce(.dragging(wasFollowing: false), .endedDecelerating, distance: 10, hasNewer: false), .following)
    }
}

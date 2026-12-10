// 구현 목적: 위·아래 페이지 미리 받기 상태(ChatEdgeFetch)가 같은 쪽 요청을 하나만 내고, 실패한 쪽은 그 끝을 벗어날 때까지
// 다시 묻지 않으며, 페이지가 붙으면 다시 물을 수 있게 되는지.
import XCTest
@testable import Hermes

final class ChatEdgeFetchTests: XCTestCase {
    func testAsksOnceUntilTheRequestStarts() {
        var f = ChatEdgeFetch()
        f.applied(loading: false, edge: "a")
        XCTAssertTrue(f.shouldAsk(available: true))
        XCTAssertFalse(f.shouldAsk(available: true), "물은 뒤 받기 시작 전에는 다시 묻지 않는다")
        f.applied(loading: true, edge: "a")
        XCTAssertFalse(f.shouldAsk(available: true), "받는 중에는 묻지 않는다")
    }

    func testPageLandedAllowsTheNextAsk() {
        var f = ChatEdgeFetch()
        f.applied(loading: false, edge: "a")
        XCTAssertTrue(f.shouldAsk(available: true))
        f.applied(loading: true, edge: "a")
        f.applied(loading: false, edge: "z")  // 앞 페이지가 붙어 끝 칸이 바뀌었다
        XCTAssertTrue(f.shouldAsk(available: true), "붙었으면 다음 페이지를 묻는다")
    }

    /// 받기와 끝남이 한 적용 사이에 다 지나가도(빠른 서버) 끝 칸이 바뀌었으면 다시 묻는다.
    func testCoalescedPageStillAllowsTheNextAsk() {
        var f = ChatEdgeFetch()
        f.applied(loading: false, edge: "a")
        XCTAssertTrue(f.shouldAsk(available: true))
        f.applied(loading: false, edge: "z")
        XCTAssertTrue(f.shouldAsk(available: true))
    }

    func testFailureBlocksUntilTheEdgeIsLeft() {
        var f = ChatEdgeFetch()
        f.applied(loading: false, edge: "a")
        XCTAssertTrue(f.shouldAsk(available: true))
        f.applied(loading: true, edge: "a")
        f.applied(loading: false, edge: "a")  // 실패: 아무것도 붙지 않았다
        XCTAssertFalse(f.shouldAsk(available: true), "끝 근처에서 스크롤할 때마다 되풀이하지 않는다")
        f.left()
        XCTAssertTrue(f.shouldAsk(available: true), "끝을 벗어났다 다시 오면 묻는다")
    }

    func testNothingToFetchNeverAsks() {
        var f = ChatEdgeFetch()
        XCTAssertFalse(f.shouldAsk(available: false))
    }
}

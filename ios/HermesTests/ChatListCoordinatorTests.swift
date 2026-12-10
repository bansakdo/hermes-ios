// 구현 목적: 실제 ChatCollectionView + ChatListLayout + ChatListCoordinator를 창에 붙여 스크롤 명령과 보정을 확인한다.
// `↓`가 멀리서도 애니메이션으로 내려가는지(Reduce Motion이면 바로), 짧은 대화가 입력창 바로 위에 붙는지.
import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class ChatListCoordinatorTests: XCTestCase {
    private var window: UIWindow!
    private var cv: ChatCollectionView!
    private var layout: ChatListLayout!
    private var coordinator: ChatListCoordinator!

    override func setUp() {
        super.setUp()
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        layout = ChatListLayout()
        cv = ChatCollectionView(frame: window.bounds, collectionViewLayout: layout)
        cv.contentInsetAdjustmentBehavior = .never
        coordinator = ChatListCoordinator()
        coordinator.attach(cv, layout: layout)
        // 행마다 200pt(190 + 위아래 여백 5씩).
        coordinator.rowContent = { _ in AnyView(Color.clear.frame(height: 190)) }
        coordinator.bars = UIEdgeInsets(top: 0, left: 0, bottom: 103, right: 0)  // 입력창
        window.addSubview(cv)
        window.makeKeyAndVisible()
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        super.tearDown()
    }

    private func rows(_ n: Int) -> [ChatRowModel] {
        (0..<n).map { i in
            let m = ChatMessage(id: "m\(i)", chatId: "c_1", role: .user, content: "질문 \(i)", status: .final,
                                createdAt: "2026-11-26T09:00:00.000000+09:00", updatedAt: "2026-11-26T09:00:00.000000+09:00",
                                clientMsgId: nil)
            return ChatRowModel(id: m.id, content: .message(m, hideReasoning: false))
        }
    }

    private func settle(_ seconds: TimeInterval = 0.1) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
        cv.layoutIfNeeded()
    }

    private var maxOffset: CGFloat {
        cv.contentSize.height - cv.bounds.height + cv.contentInset.bottom
    }

    /// 맨 위로 올려 둔다(상태 막대 탭과 같은 사건 → detached).
    private func detachAtTop() {
        _ = coordinator.scrollViewShouldScrollToTop(cv)
        cv.contentOffset.y = -cv.contentInset.top
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        XCTAssertGreaterThan(maxOffset - cv.contentOffset.y, 2 * cv.bounds.height, "맨 아래까지 화면 2개보다 멀다")
    }

    func testFarScrollToBottomAnimatesWhenReduceMotionIsOff() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        detachAtTop()
        coordinator.scrollToBottom(animated: true)
        XCTAssertEqual(coordinator.state, .following)
        XCTAssertLessThan(cv.contentOffset.y, maxOffset - 1, "가는 중: 맨 아래로 바로 건너뛰지 않는다")
        XCTAssertGreaterThan(cv.contentOffset.y, 0, "먼저 한 화면 앞까지는 바로 옮긴다")
        settle(0.2)
        XCTAssertLessThan(cv.contentOffset.y, maxOffset - 1, "애니메이션 중간 표본")
        settle(1.0)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "닿은 뒤 맨 아래")
    }

    func testScrollToBottomJumpsWithReduceMotion() {
        coordinator.reduceMotion = true
        coordinator.update(rows: rows(60), animate: false)
        settle()
        detachAtTop()
        coordinator.scrollToBottom(animated: true)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "애니메이션 없이 바로 맨 아래")
    }

    func testShortChatSitsJustAboveTheComposer() {
        coordinator.update(rows: rows(2), animate: false)
        settle()
        let composerTop = cv.bounds.height - (cv.safeAreaInsets.bottom + 103 + 8)
        let last = try! XCTUnwrap(layout.frame(of: "m1"))
        XCTAssertEqual(last.maxY - cv.contentOffset.y, composerTop, accuracy: 1, "마지막 행이 입력창 바로 위")
        // 끌어 올렸다 놓아도(고무줄) 같은 자리로 돌아오게 UIKit의 맨 위 위치도 같다.
        XCTAssertEqual(-cv.contentInset.top, cv.contentOffset.y, accuracy: 1)
    }

    // MARK: - 검색 이동(§3.8)

    /// 보이는 영역(인셋 안)의 가운데 y와 칸의 화면 위치.
    private var visibleMidY: CGFloat {
        cv.contentInset.top + (cv.bounds.height - cv.contentInset.top - cv.contentInset.bottom) / 2
    }

    private func screenFrame(_ id: String) -> CGRect {
        let f = layout.frame(of: id) ?? .zero
        return f.offsetBy(dx: 0, dy: -cv.contentOffset.y)
    }

    func testJumpCentersTheRowAndStopsFollowing() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .following)
        coordinator.beginJump()
        XCTAssertEqual(coordinator.state, .detached, "창을 바꾸기 전에 따라가기를 멈춘다")
        coordinator.jump(to: "m30")
        settle()
        XCTAssertEqual(screenFrame("m30").midY, visibleMidY, accuracy: 1, "보이는 영역 가운데")
        // 그 뒤 칸 목록이 바뀌어도(새 행) 대상이 제자리에 있다(앵커 = 대상).
        coordinator.update(rows: rows(61), animate: false)
        settle()
        XCTAssertEqual(screenFrame("m30").midY, visibleMidY, accuracy: 1, "맨 아래로 끌려가지 않는다")
        XCTAssertEqual(coordinator.trimAnchor.anchorId, "m30")
        XCTAssertFalse(coordinator.trimAnchor.following)
    }

    func testJumpWaitsForTheRowToArrive() {
        coordinator.update(rows: rows(10), animate: false)
        settle()
        coordinator.beginJump()
        coordinator.jump(to: "m40")  // 아직 창 밖(loadAround가 창을 바꾸는 중)
        coordinator.update(rows: rows(60), animate: false)
        settle()
        XCTAssertEqual(screenFrame("m40").midY, visibleMidY, accuracy: 1, "칸이 들어온 적용 뒤에 가운데로")
    }

    func testJumpTopAlignsARowTallerThanTheScreen() {
        coordinator.rowContent = { model in AnyView(Color.clear.frame(height: model.id == "m30" ? 1990 : 190)) }
        coordinator.update(rows: rows(60), animate: false)
        settle()
        coordinator.beginJump()
        coordinator.jump(to: "m30")
        settle()
        XCTAssertEqual(screenFrame("m30").minY, cv.contentInset.top, accuracy: 1, "화면보다 큰 칸은 위끝을 맞춘다")
    }

    /// 최신에 붙지 않은 창(hasNewer)의 끝 44pt 안에 놓은 뒤 뒤 페이지가 붙어도 보던 칸은 제자리다(새 맨 아래로 내려가지 않는다).
    func testFetchedNewerPageDoesNotPullAListSettledAtTheWindowEnd() {
        let newer = ChatRowModel(id: ChatRowModel.loadNewerId, content: .loadNewer(loading: false))
        coordinator.hasNewer = true
        coordinator.update(rows: rows(30) + [newer], animate: false)
        settle()
        coordinator.scrollViewWillBeginDragging(cv)
        cv.contentOffset.y = maxOffset - 20
        coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        let seen = coordinator.trimAnchor.anchorId
        XCTAssertNotNil(seen)
        let before = screenFrame(seen ?? "").minY
        coordinator.update(rows: rows(80) + [newer], animate: false)  // 뒤 페이지 50개
        settle()
        XCTAssertEqual(screenFrame(seen ?? "").minY, before, accuracy: 1, "보던 칸은 제자리")
        XCTAssertEqual(coordinator.state, .detached)
    }

    private var newerRow: ChatRowModel { ChatRowModel(id: ChatRowModel.loadNewerId, content: .loadNewer(loading: false)) }

    private func rows(from start: Int, count: Int) -> [ChatRowModel] { Array(rows(start + count)[start...]) }

    /// `↓`(창이 최신에 붙지 않았을 때): 최신 페이지로 바뀐 칸 목록이 처음 적용될 때 이미 맨 아래다. 그 전에는 보던 자리 그대로.
    func testFollowNextRowsPutsTheReplacedWindowAtTheBottomOnItsFirstApply() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(40) + [newerRow], animate: false)
        settle()
        detachAtTop()
        let top = cv.contentOffset.y
        coordinator.armFollow()
        coordinator.followNextRows()
        cv.setNeedsLayout()
        cv.layoutIfNeeded()
        XCTAssertEqual(coordinator.state, .detached, "새 칸이 오기 전에는 그대로")
        XCTAssertEqual(cv.contentOffset.y, top, accuracy: 1)
        coordinator.hasNewer = false
        coordinator.update(rows: rows(from: 100, count: 50), animate: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))  // 적용 한 번
        XCTAssertEqual(coordinator.state, .following)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "첫 적용에서 이미 맨 아래")
    }

    /// `↓`를 누른 뒤 창이 바뀌기 전에 사용자가 끌기 시작했으면 맨 아래로 끌어가지 않는다.
    func testFollowNextRowsIsDroppedWhenTheUserDragsFirst() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(40) + [newerRow], animate: false)
        settle()
        detachAtTop()
        coordinator.armFollow()
        coordinator.scrollViewWillBeginDragging(cv)
        coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
        coordinator.followNextRows()
        coordinator.hasNewer = false
        coordinator.update(rows: rows(from: 100, count: 50), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        XCTAssertGreaterThan(maxOffset - cv.contentOffset.y, 44, "맨 아래로 가지 않았다")
    }

    /// `↓`를 누른 뒤 창이 바뀌기 전에 상태 막대를 눌러 맨 위로 갔어도 맨 아래로 끌어가지 않는다.
    func testFollowNextRowsIsDroppedWhenTheUserScrollsToTopFirst() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(40) + [newerRow], animate: false)
        settle()
        detachAtTop()
        coordinator.armFollow()
        _ = coordinator.scrollViewShouldScrollToTop(cv)
        coordinator.scrollViewDidScrollToTop(cv)
        coordinator.followNextRows()
        coordinator.hasNewer = false
        coordinator.update(rows: rows(from: 100, count: 50), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        XCTAssertGreaterThan(maxOffset - cv.contentOffset.y, 44, "맨 아래로 가지 않았다")
    }

    /// 따라가기로 정해진 뒤(창은 바뀌었고 칸 적용 전)에 상태 막대를 눌러도 같다.
    func testScrollToTopCancelsAPendingFollow() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(40) + [newerRow], animate: false)
        settle()
        detachAtTop()
        coordinator.armFollow()
        coordinator.followNextRows()
        _ = coordinator.scrollViewShouldScrollToTop(cv)
        coordinator.hasNewer = false
        coordinator.update(rows: rows(from: 100, count: 50), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
    }

    /// 누르지 않았는데(armFollow 없음) 온 따라가기는 무시한다.
    func testFollowNextRowsNeedsArming() {
        coordinator.update(rows: rows(40), animate: false)
        settle()
        detachAtTop()
        coordinator.followNextRows()
        coordinator.update(rows: rows(41), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
    }

    /// 창 끝 44pt 안에 둔 자리(hasNewer라 detached)에서 마지막 뒤 페이지가 아무 행도 붙이지 않고 최신에 닿으면 다시 따라간다.
    func testReachingLatestWithoutNewRowsResumesFollowing() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(30) + [newerRow], animate: false)
        settle()
        coordinator.scrollViewWillBeginDragging(cv)
        cv.contentOffset.y = maxOffset - 20
        coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        coordinator.hasNewer = false
        coordinator.update(rows: rows(30), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .following)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1)
    }

    /// 마지막 뒤 페이지가 행을 붙이며 최신에 닿으면 보던 자리에 둔다(받은 행을 건너뛰지 않는다).
    func testReachingLatestWithNewRowsStaysPut() {
        coordinator.hasNewer = true
        coordinator.update(rows: rows(30) + [newerRow], animate: false)
        settle()
        coordinator.scrollViewWillBeginDragging(cv)
        cv.contentOffset.y = maxOffset - 20
        coordinator.scrollViewDidEndDragging(cv, willDecelerate: false)
        settle()
        let seen = coordinator.trimAnchor.anchorId ?? ""
        let before = screenFrame(seen).minY
        coordinator.hasNewer = false
        coordinator.update(rows: rows(50), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .detached)
        XCTAssertEqual(screenFrame(seen).minY, before, accuracy: 1)
    }

    /// 창을 자를 기준: 보던 칸의 첫 메시지와 따라가는지.
    func testTrimAnchorFollowsState() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        XCTAssertTrue(coordinator.trimAnchor.following)
        detachAtTop()
        XCTAssertEqual(coordinator.trimAnchor.anchorId, "m0")
        XCTAssertFalse(coordinator.trimAnchor.following)
    }

    /// 따라가는 중 맨 아래에 새 행이 붙으면 자르기를 알린다(따라감). 행 내용만 바뀌면(스트리밍) 알리지 않는다.
    func testFollowingNewRowAsksForTrim() {
        var settled: [(String?, Bool)] = []
        coordinator.onSettled = { settled.append(($0, $1)) }
        coordinator.update(rows: rows(60), animate: false)
        settle()
        coordinator.update(rows: rows(61), animate: false)
        settle()
        XCTAssertEqual(settled.count, 1)
        XCTAssertEqual(settled.first?.1, true)
        var streamed = rows(61)
        if case let .message(m, hide) = streamed[60].content {
            var grown = m
            grown.content += " 더"
            streamed[60].content = .message(grown, hideReasoning: hide)
        }
        coordinator.update(rows: streamed, animate: false)
        settle()
        XCTAssertEqual(settled.count, 1, "같은 마지막 행이 자라면 자르지 않는다")
    }

    // MARK: - 다시 연 창(최종 검토 I1)

    /// 떠날 때 창이 지워지고(최신에 붙지 않은 창) 돌아와 최신 페이지로 다시 채워지면 맨 아래를 따라간다:
    /// 남은 행이 없어 앵커가 없을 때 옛 숫자 오프셋을 새 내용에 끼워 맞추지 않는다(`↓`도 숨는다).
    func testOpenedFollowsTheRebuiltWindowToTheBottom() {
        var shown: Bool?
        coordinator.onFollowChange = { shown = $0 }
        coordinator.hasNewer = true
        coordinator.update(rows: rows(40) + [newerRow], animate: false)
        settle()
        detachAtTop()
        XCTAssertEqual(shown, true)
        coordinator.update(rows: [], animate: false)  // 떠나며 창을 지웠다
        settle()
        coordinator.opened()
        coordinator.hasNewer = false
        coordinator.update(rows: rows(from: 100, count: 50), animate: false)
        settle()
        XCTAssertEqual(coordinator.state, .following)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "최신 끝")
        XCTAssertEqual(shown, false, "`맨 아래로`가 숨는다")
    }

    /// 떠난 동안(목록이 창에 없다) 보던 행이 잘린 직후 opened(): 돌아와 처음 배치할 때 이미 맨 아래다. 돌아온 뒤
    /// .task의 await들을 지나 늦게 부르면 그 사이 옛 자리(잘린 창의 위쪽)가 먼저 보인다.
    func testOpenedWhileHiddenLandsAtTheBottomOnTheFirstLayoutBack() {
        coordinator.update(rows: rows(80), animate: false)
        settle()
        detachAtTop()
        cv.removeFromSuperview()
        coordinator.update(rows: rows(from: 30, count: 50), animate: false)  // 떠나며 줄였다: 보던 m0이 잘렸다
        coordinator.opened()
        window.addSubview(cv)
        cv.layoutIfNeeded()
        XCTAssertEqual(coordinator.state, .following)
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "돌아온 첫 배치에서 맨 아래")
    }

    // MARK: - `↓` 애니메이션(최종 검토 M4)

    /// 끝 알림(scrollViewDidEndScrollingAnimation)을 놓쳐도 0.5초 뒤 `↓` 애니메이션 표시를 풀고 따라가기 보정이 돌아온다:
    /// 그 사이 붙은 새 행까지 맨 아래로 내려간다.
    func testLostBottomAnimationEndClearsAfterATimeout() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        detachAtTop()
        coordinator.scrollToBottom(animated: true)
        XCTAssertTrue(coordinator.isAnimatingToBottom)
        cv.delegate = nil  // 끝 알림을 놓친다
        defer { cv.delegate = coordinator }
        RunLoop.main.run(until: Date().addingTimeInterval(0.42))
        XCTAssertTrue(coordinator.isAnimatingToBottom, "끝 알림이 오지 않았다")
        coordinator.update(rows: rows(62), animate: false)  // 새 행 둘
        settle(0.4)
        XCTAssertFalse(coordinator.isAnimatingToBottom, "0.5초 뒤 푼다")
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1, "새 행까지 맨 아래")
    }

    /// 애니메이션 중 목록이 창을 떠나면(다른 탭·화면) 끝 알림이 오지 않는다: 바로 풀고, 돌아오면 맨 아래다.
    func testLeavingTheWindowEndsTheBottomAnimation() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        detachAtTop()
        coordinator.scrollToBottom(animated: true)
        XCTAssertTrue(coordinator.isAnimatingToBottom)
        cv.removeFromSuperview()
        XCTAssertFalse(coordinator.isAnimatingToBottom, "창을 떠나면 푼다")
        window.addSubview(cv)
        settle()
        XCTAssertEqual(cv.contentOffset.y, maxOffset, accuracy: 1)
    }

    /// 애니메이션 중에도 끝 너머 막기는 한다: 그 사이 내용이 줄면(접힘) 빈 바탕이 보이지 않는다.
    func testBottomAnimationStillClampsWhenTheContentShrinks() {
        coordinator.update(rows: rows(60), animate: false)
        settle()
        detachAtTop()
        coordinator.scrollToBottom(animated: true)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertTrue(coordinator.isAnimatingToBottom, "가는 중")
        coordinator.update(rows: rows(10), animate: false)
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))  // 애니메이션은 옛 맨 아래로 계속 간다
        cv.layoutIfNeeded()
        XCTAssertLessThanOrEqual(cv.contentOffset.y, maxOffset + 1, "끝 너머(빈 바탕)를 보이지 않는다")
    }
}

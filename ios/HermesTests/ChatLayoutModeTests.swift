// 구현 목적: 채팅 탭 배치 규칙(ChatLayoutMode)과 화면 방향 허용(OrientationPolicy) 단위 테스트.
// 창 크기로 판단한다: 아이폰 창의 짧은 변이 600pt 이상이면 Duo 안쪽 화면(약 668×949, 세로 = 떠 있는 목록, 가로 = 옆 목록),
// 아니면(바깥 화면 약 466×678·보통 아이폰) 한 칸. 아이패드는 가로 크기 regular면 두 칸(NavigationSplitView), 아니면 한 칸.
import SwiftUI
import UIKit
import XCTest
@testable import Hermes

final class ChatLayoutModeTests: XCTestCase {
    private func phone(_ w: CGFloat, _ h: CGFloat, _ size: UserInterfaceSizeClass = .compact) -> ChatLayoutMode {
        ChatLayoutMode.mode(isPad: false, horizontalSizeClass: size, windowSize: CGSize(width: w, height: h))
    }

    func testOrdinaryIPhonesStaySingleColumn() {
        XCTAssertEqual(phone(402, 874), .single, "iPhone 17")
        XCTAssertEqual(phone(375, 667), .single, "작은 아이폰")
        XCTAssertEqual(phone(440, 956), .single, "Pro Max(440)도 한 칸")
        XCTAssertEqual(phone(420, 912), .single, "Air")
        XCTAssertEqual(phone(956, 440, .regular), .single, "보통 아이폰은 가로가 되어도(막혀 있지만) 한 칸")
        XCTAssertEqual(phone(0, 0), .single, "아직 재지 않음")
    }

    func testDuoInnerScreenPortraitFloatsAndLandscapeDocks() {
        XCTAssertEqual(phone(668, 949), .overlay, "펼친 Duo 안쪽 세로: 떠 있는 목록")
        XCTAssertEqual(phone(949, 668), .docked, "펼친 Duo 안쪽 가로: 옆 목록")
        XCTAssertEqual(phone(949, 668, .regular), .docked, "가로에서 regular를 보고해도 옆 목록")
        XCTAssertEqual(phone(466, 678), .single, "Duo 바깥(접은) 화면 = 시뮬레이터 iPhone Duo: 한 칸")
        XCTAssertEqual(phone(600, 900), .overlay, "경계값 600")
        XCTAssertEqual(phone(599, 900), .single)
    }

    func testIPadUsesTheSizeClass() {
        let pad = { (w: CGFloat, h: CGFloat, s: UserInterfaceSizeClass) in
            ChatLayoutMode.mode(isPad: true, horizontalSizeClass: s, windowSize: CGSize(width: w, height: h))
        }
        XCTAssertEqual(pad(1194, 834, .regular), .split)
        XCTAssertEqual(pad(834, 1194, .regular), .split)
        XCTAssertEqual(pad(500, 900, .compact), .single, "아이패드 좁은 창은 지금처럼 한 칸(떠 있는 목록 아님)")
    }

    func testOverlayListLeavesRoomForTheScrim() {
        XCTAssertEqual(ChatLayoutMode.overlayListWidth(windowWidth: 382), 305, "좁은 내용 폭 382 → 80%")
        XCTAssertEqual(ChatLayoutMode.overlayListWidth(windowWidth: 668), 360, "Duo 안쪽 세로 668 → 목록 칸 폭")
        XCTAssertEqual(ChatLayoutMode.overlayListWidth(windowWidth: 600), 360, "넓으면 목록 칸 폭")
    }

    // MARK: 가로 옆 목록 폭·접기, 가장자리 쓸기

    func testDockedListMaxWidthKeepsTheDetailColumn() {
        let M = ChatLayoutMode.self
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 1000), 400, "넓으면 400")
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 678), 357, "내용 폭 678: 678 − 320 − 1")
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 949), 400, "Duo 안쪽 가로 949: 400")
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 721), 400, "경계: 721 − 321 = 400")
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 500), 220, "최대가 최소보다 작으면 최소")
        XCTAssertEqual(M.dockedListMaxWidth(contentWidth: 0), 220, "아직 재지 않음")
    }

    func testDockedListWidthIsClamped() {
        let M = ChatLayoutMode.self
        XCTAssertEqual(M.clampedDockedListWidth(260, contentWidth: 678), 260, "기본값 그대로")
        XCTAssertEqual(M.clampedDockedListWidth(100, contentWidth: 678), 220, "최소")
        XCTAssertEqual(M.clampedDockedListWidth(500, contentWidth: 1000), 400, "최대")
        XCTAssertEqual(M.clampedDockedListWidth(390, contentWidth: 678), 357, "대화 칸 320 남김")
        XCTAssertEqual(M.clampedDockedListWidth(300.4, contentWidth: 678), 300, "점 단위로 반올림")
        XCTAssertEqual(M.clampedDockedListWidth(.nan, contentWidth: 678), 260, "숫자가 아니면 기본값")
        XCTAssertEqual(M.clampedDockedListWidth(260, contentWidth: 0), 260, "내용 폭을 아직 재지 않았으면 자르지 않는다(220으로 깜빡임 없음)")
        XCTAssertEqual(M.clampedDockedListWidth(330, contentWidth: 0), 330)
        XCTAssertEqual(M.dockedListWidth, 260)
    }

    func testDockedDragEndCollapsesOnlyPastTheOvershoot() {
        let M = ChatLayoutMode.self
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 159, contentWidth: 678), .collapse, "최소보다 60pt 넘게 좁힘")
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: -40, contentWidth: 678), .collapse)
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 160, contentWidth: 678), .width(220), "정확히 60pt는 접지 않고 최소")
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 200, contentWidth: 678), .width(220))
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 330, contentWidth: 678), .width(330))
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 480, contentWidth: 678), .width(357), "최대로 자름")
        XCTAssertEqual(M.dockedDragEnd(proposedWidth: 100, contentWidth: 678, canCollapse: false), .width(220),
                       "고른 대화가 없으면 접지 않고 최소 폭")
    }

    func testDockedDragWouldCollapseSignalsBeforeRelease() {
        let M = ChatLayoutMode.self
        XCTAssertTrue(M.dockedDragWouldCollapse(proposedWidth: 159))
        XCTAssertFalse(M.dockedDragWouldCollapse(proposedWidth: 160), "정확히 60pt는 아님")
        XCTAssertFalse(M.dockedDragWouldCollapse(proposedWidth: 300))
        XCTAssertFalse(M.dockedDragWouldCollapse(proposedWidth: 100, canCollapse: false), "접을 수 없으면 흐리지 않음")
    }

    func testDividerDragStartsOnlyOnTheHandleAndHorizontally() {
        let handle = CGRect(x: 238, y: 170, width: 44, height: 120)
        let starts = { (x: CGFloat, y: CGFloat, vx: CGFloat, vy: CGFloat) in
            ChatLayoutMode.startsDividerDrag(start: CGPoint(x: x, y: y), handleFrame: handle, velocity: CGPoint(x: vx, y: vy))
        }
        XCTAssertTrue(starts(260, 230, 300, 20), "손잡이에서 가로로")
        XCTAssertTrue(starts(240, 175, -300, 50), "왼쪽으로도")
        XCTAssertFalse(starts(270, 230, 20, 400), "손잡이 자리의 세로 끌기는 스크롤")
        XCTAssertFalse(starts(290, 230, 300, 0), "눌림 영역(44pt) 밖")
        XCTAssertFalse(starts(260, 100, 300, 0), "손잡이 위쪽(높이 120pt 밖)")
        XCTAssertFalse(starts(260, 230, 100, 100), "가로와 세로가 같으면 받지 않음")
    }

    func testEdgeSwipeOpensTheList() {
        let open = { (x: CGFloat, dx: CGFloat, dy: CGFloat) in
            ChatLayoutMode.opensListFromEdge(startX: x, translation: CGSize(width: dx, height: dy))
        }
        XCTAssertTrue(open(4, 80, 10), "가장자리에서 오른쪽으로 60pt 넘게")
        XCTAssertTrue(open(20, 60, 0), "경계값: 띠 20pt, 이동 60pt")
        XCTAssertFalse(open(21, 120, 0), "가장자리 띠 밖에서 시작")
        XCTAssertFalse(open(4, 59, 0), "덜 움직임")
        XCTAssertFalse(open(4, -80, 0), "왼쪽으로")
        XCTAssertFalse(open(4, 70, 90), "세로로 더 움직임(스크롤)")
    }

    func testOverlayListIsFullWidthWithoutSelection() {
        let M = ChatLayoutMode.self
        XCTAssertEqual(M.overlayList(mode: .overlay, pathIsEmpty: true, isOpen: false), .full, "고른 대화 없음: 전체 목록")
        XCTAssertEqual(M.overlayList(mode: .overlay, pathIsEmpty: true, isOpen: true), .full, "열림 표시가 남아 있어도 전체 목록")
        XCTAssertEqual(M.overlayList(mode: .overlay, pathIsEmpty: false, isOpen: true), .floating, "대화를 고른 뒤 열면 떠 있는 목록")
        XCTAssertEqual(M.overlayList(mode: .overlay, pathIsEmpty: false, isOpen: false), .hidden)
        for mode in [ChatLayoutMode.docked, .split, .single] {
            XCTAssertEqual(M.overlayList(mode: mode, pathIsEmpty: true, isOpen: true), .hidden, "\(mode)에는 세로 목록이 없다")
        }
    }

    func testTwoPaneModesShareTheSplitPathRules() {
        XCTAssertFalse(ChatLayoutMode.single.isTwoPane)
        XCTAssertTrue(ChatLayoutMode.overlay.isTwoPane)
        XCTAssertTrue(ChatLayoutMode.docked.isTwoPane)
        XCTAssertTrue(ChatLayoutMode.split.isTwoPane)
    }

    // MARK: 화면 방향

    func testOrientationGating() {
        let portraitOnly: UIInterfaceOrientationMask = .portrait
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: CGSize(width: 402, height: 874)), portraitOnly, "보통 아이폰은 세로만")
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: CGSize(width: 440, height: 956)), portraitOnly)
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: nil), portraitOnly, "창을 모르면(시작 직후) 세로")
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: CGSize(width: 466, height: 678)), portraitOnly,
                       "Duo 바깥 화면은 세로만")
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: CGSize(width: 668, height: 949)),
                       [.portrait, .landscapeLeft, .landscapeRight], "Duo 안쪽 화면은 가로 허용")
        XCTAssertEqual(OrientationPolicy.mask(isPad: false, windowSize: CGSize(width: 949, height: 668)),
                       [.portrait, .landscapeLeft, .landscapeRight], "가로로 돌린 뒤에도 같은 창")
        XCTAssertEqual(OrientationPolicy.mask(isPad: true, windowSize: CGSize(width: 834, height: 1194)), .all, "아이패드는 네 방향")
    }
}

import UIKit
import XCTest
@testable import Hermes

final class TerminalKeyBarTests: XCTestCase {
    func testScrollingKeysStartWithPasteInOrder() {
        XCTAssertEqual(TerminalKeyBarLayout.scrolling.map(\.id), [
            "terminal.key.paste", "terminal.key.esc", "terminal.key.ctrl", "terminal.key.tab",
            "terminal.key.up", "terminal.key.down", "terminal.key.left", "terminal.key.right",
            "terminal.key.pipe", "terminal.key.tilde",
        ])
    }

    func testFixedKeysAreQuickCommandsAndHide() {
        XCTAssertEqual(TerminalKeyBarLayout.fixed.map(\.id), ["terminal.quick.key", "terminal.key.hide"])
    }

    func testEveryKeyAppearsOnce() {
        let all = TerminalKeyBarLayout.scrolling + TerminalKeyBarLayout.fixed
        XCTAssertEqual(Set(all).count, TerminalKeyBar.Key.allCases.count)
        XCTAssertEqual(all.count, TerminalKeyBar.Key.allCases.count)
    }

    func testKeyWidthAndSpacing() {
        XCTAssertEqual(TerminalKeyBarLayout.keyWidth, 36)
        XCTAssertEqual(TerminalKeyBarLayout.spacing, 4)
        XCTAssertEqual(TerminalKeyBarLayout.sidePadding, 6)
    }

    func testPasteKeyLabelAndSymbol() {
        XCTAssertEqual(TerminalKeyBar.Key.paste.accessibilityLabel, "붙여넣기")
        XCTAssertEqual(TerminalKeyBar.Key.paste.symbol, "doc.on.clipboard")
        XCTAssertTrue(TerminalKeyBar.Key.paste.isAccent)
        XCTAssertTrue(TerminalKeyBar.Key.quickCommands.isAccent)
        XCTAssertFalse(TerminalKeyBar.Key.esc.isAccent)
    }

    func testExistingKeyLabelsUnchanged() {
        XCTAssertEqual(TerminalKeyBar.Key.esc.title, "esc")
        XCTAssertEqual(TerminalKeyBar.Key.ctrl.title, "ctrl")
        XCTAssertEqual(TerminalKeyBar.Key.up.symbol, "arrow.up")
        XCTAssertEqual(TerminalKeyBar.Key.hide.symbol, "keyboard.chevron.compact.down")
        XCTAssertEqual(TerminalKeyBar.Key.quickCommands.accessibilityLabel, "자주 쓰는 명령")
        XCTAssertEqual(TerminalKeyBar.Key.hide.accessibilityLabel, "키보드 숨기기")
        XCTAssertEqual(TerminalKeyBar.Key.quickCommands.id, "terminal.quick.key")
        XCTAssertEqual(TerminalKeyBar.Key.hide.id, "terminal.key.hide")
        XCTAssertEqual(TerminalKeyBar.Key.up.accessibilityLabel, "arrow.up")
        XCTAssertTrue(TerminalKeyBar.Key.up.repeats)
        XCTAssertFalse(TerminalKeyBar.Key.tab.repeats)
    }

    // MARK: - 페이드

    func testNoFadeWhenEverythingFits() {
        let f = TerminalKeyBarLayout.fades(offsetX: 0, visibleWidth: 500, contentWidth: 400)
        XCTAssertFalse(f.leading)
        XCTAssertFalse(f.trailing)
    }

    func testOnlyTrailingFadeAtStart() {
        let f = TerminalKeyBarLayout.fades(offsetX: 0, visibleWidth: 290, contentWidth: 402)
        XCTAssertFalse(f.leading)
        XCTAssertTrue(f.trailing)
    }

    func testBothFadesInTheMiddle() {
        let f = TerminalKeyBarLayout.fades(offsetX: 50, visibleWidth: 290, contentWidth: 402)
        XCTAssertTrue(f.leading)
        XCTAssertTrue(f.trailing)
    }

    func testOnlyLeadingFadeAtEnd() {
        let f = TerminalKeyBarLayout.fades(offsetX: 112, visibleWidth: 290, contentWidth: 402)
        XCTAssertTrue(f.leading)
        XCTAssertFalse(f.trailing)
    }

    func testBounceIsNotHiddenKeys() {
        let start = TerminalKeyBarLayout.fades(offsetX: -20, visibleWidth: 290, contentWidth: 402)
        XCTAssertFalse(start.leading)
        let end = TerminalKeyBarLayout.fades(offsetX: 140, visibleWidth: 290, contentWidth: 402)
        XCTAssertFalse(end.trailing)
    }

    func testSubPointOffsetsIgnored() {
        let f = TerminalKeyBarLayout.fades(offsetX: 0.4, visibleWidth: 290, contentWidth: 290.6)
        XCTAssertFalse(f.leading)
        XCTAssertFalse(f.trailing)
    }

    // MARK: - 붙여넣기 가능 상태

    func testPasteOnlyWhenConnected() {
        XCTAssertTrue(TerminalPaste.isAvailable(in: .connected))
        let others: [TerminalConnection.State] = [
            .idle, .connecting, .reconnecting, .disconnected(reason: nil),
            .disconnected(reason: TerminalConnection.droppedReason),
        ]
        for state in others { XCTAssertFalse(TerminalPaste.isAvailable(in: state), "\(state)") }
    }

    // MARK: - 스크롤 위 끌기

    @MainActor
    func testDragOverKeysCancelsControlTouches() {
        let scroll = TerminalKeyScrollView()
        XCTAssertTrue(scroll.canCancelContentTouches)
        XCTAssertTrue(scroll.delaysContentTouches)
        XCTAssertTrue(scroll.touchesShouldCancel(in: UIButton()))
        XCTAssertTrue(scroll.touchesShouldCancel(in: UIView()))
    }

    func testOffsetClampedWhenWidthGrows() {
        XCTAssertEqual(TerminalKeyBarLayout.clampedOffsetX(112, visibleWidth: 500, contentWidth: 402), 0)
        XCTAssertEqual(TerminalKeyBarLayout.clampedOffsetX(112, visibleWidth: 350, contentWidth: 402), 52)
        XCTAssertEqual(TerminalKeyBarLayout.clampedOffsetX(30, visibleWidth: 290, contentWidth: 402), 30)
        XCTAssertEqual(TerminalKeyBarLayout.clampedOffsetX(-10, visibleWidth: 290, contentWidth: 402), 0)
    }

    // MARK: - 방향키 반복

    @MainActor
    func testRepeaterFiresOnceOnStartAndStops() {
        let r = KeyRepeater()
        var count = 0
        r.start { count += 1 }
        XCTAssertEqual(count, 1)
        XCTAssertTrue(r.isRunning)
        r.stop()
        XCTAssertFalse(r.isRunning)
        spin(.default, seconds: 0.6)
        XCTAssertEqual(count, 1)
    }

    @MainActor
    func testEachKeyHasItsOwnRepeater() {
        let a = KeyRepeater(), b = KeyRepeater()
        var aCount = 0, bCount = 0
        a.start { aCount += 1 }
        b.start { bCount += 1 }
        a.stop()  // 첫 키를 떼도 두 번째 키 반복은 이어진다.
        XCTAssertFalse(a.isRunning)
        XCTAssertTrue(b.isRunning)
        spin(.default, seconds: 0.65)
        XCTAssertEqual(aCount, 1)
        XCTAssertGreaterThan(bCount, 1)
        b.stop()
    }

    @MainActor
    func testRepeatKeepsRunningWhileScrollTracking() {
        let r = KeyRepeater()
        var count = 0
        r.start { count += 1 }
        spin(.tracking, seconds: 0.7)  // 스크롤 중(tracking 모드)에도 반복한다.
        r.stop()
        XCTAssertGreaterThan(count, 2)
    }

    private func spin(_ mode: RunLoop.Mode, seconds: TimeInterval) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.current.run(mode: mode, before: min(end, Date().addingTimeInterval(0.02))) }
    }
}

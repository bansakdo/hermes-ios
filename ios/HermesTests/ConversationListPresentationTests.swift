import XCTest
@testable import Hermes

final class ConversationListPresentationTests: XCTestCase {
    private func make(_ id: String, pinned: Bool) -> Conversation {
        Conversation(chatId: id, title: id, summary: nil, createdAt: "2026-11-14T08:00:00.000000+09:00",
                     lastActiveAt: "2026-11-14T08:00:00.000000+09:00", archived: 0, lastMessage: nil, pinned: pinned)
    }

    func testSectionsSplitPinnedAndRecent() {
        let list = [make("a", pinned: false), make("b", pinned: true), make("c", pinned: false), make("d", pinned: true)]
        let s = ConversationListPresentation.sections(list)
        XCTAssertEqual(s.pinned.map(\.chatId), ["b", "d"])
        XCTAssertEqual(s.recent.map(\.chatId), ["a", "c"])
    }

    func testSectionsWithoutPinned() {
        let s = ConversationListPresentation.sections([make("a", pinned: false), make("b", pinned: false)])
        XCTAssertTrue(s.pinned.isEmpty)
        XCTAssertEqual(s.recent.map(\.chatId), ["a", "b"])
    }

    func testValidTitle() {
        XCTAssertEqual(ConversationListPresentation.validTitle("  a  "), "a")
        XCTAssertNil(ConversationListPresentation.validTitle(""))
        XCTAssertNil(ConversationListPresentation.validTitle("   "))
        XCTAssertEqual(ConversationListPresentation.validTitle(String(repeating: "가", count: 80))?.count, 80)
        XCTAssertNil(ConversationListPresentation.validTitle(String(repeating: "가", count: 81)))
        // 서버(파이썬 len)처럼 유니코드 스칼라로 센다: 👍🏽은 글자 하나지만 스칼라 둘이다.
        let thumbs = String(repeating: "👍🏽", count: 40)
        XCTAssertEqual(thumbs.count, 40)
        XCTAssertEqual(ConversationListPresentation.validTitle(thumbs), thumbs)
        XCTAssertNil(ConversationListPresentation.validTitle(thumbs + "a"))
    }
}

final class TitleEditWidthTests: XCTestCase {
    func testFieldIsAtLeastTwoThirdsAndClearsButtons() {
        for width in [375, 390, 402, 440] as [CGFloat] {
            let w = ConversationListPresentation.titleEditFieldWidth(viewWidth: width)
            XCTAssertGreaterThanOrEqual(w, width * 2 / 3, "\(width)")
            XCTAssertLessThanOrEqual(w + 2 * ConversationListPresentation.titleEditSideWidth, width, "\(width)")
        }
    }

    func testSideRailUsesContentWidthMinusMargins() {
        // iPhone Duo: 본문 382pt, 화면 466pt, 오른쪽 레일 84pt.
        let w = ConversationListPresentation.titleEditFieldWidth(viewWidth: 382, leadingInset: 0, trailingInset: 84)
        XCTAssertEqual(w, 350)
        XCTAssertGreaterThanOrEqual(w, 466 * 2 / 3)
    }

    func testLandscapePhoneInsetsAreNotARail() {
        XCTAssertFalse(ConversationListPresentation.hasSideRail(leadingInset: 59, trailingInset: 59))
        XCTAssertFalse(ConversationListPresentation.hasSideRail(leadingInset: 59, trailingInset: 0))
        XCTAssertTrue(ConversationListPresentation.hasSideRail(leadingInset: 0, trailingInset: 84))
    }

    func testEditedTitleSkipsUntouchedDraft() {
        // 편집 중 요약 제목이 와서 지금 제목이 바뀌었다: 고치지 않은 초안(옛 제목)은 저장하지 않는다.
        XCTAssertNil(ConversationListPresentation.editedTitle(draft: "첫 질문", started: "첫 질문", current: "요약 제목"))
        XCTAssertNil(ConversationListPresentation.editedTitle(draft: " 첫 질문 ", started: "첫 질문", current: "첫 질문"))
        XCTAssertEqual(ConversationListPresentation.editedTitle(draft: " 새 이름 ", started: "첫 질문", current: "요약 제목"), "새 이름")
        XCTAssertNil(ConversationListPresentation.editedTitle(draft: "요약 제목", started: "첫 질문", current: "요약 제목"))
        XCTAssertNil(ConversationListPresentation.editedTitle(draft: "  ", started: "첫 질문", current: "첫 질문"))
    }
}

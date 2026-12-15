import XCTest
@testable import Hermes

final class MessageMenuTests: XCTestCase {
    private func message(_ role: Role, _ content: String, status: Status = .final) -> ChatMessage {
        ChatMessage(id: "m_1", chatId: "c_1", role: role, content: content, status: status,
                    createdAt: "2026-01-01T00:00:00Z", updatedAt: "2026-01-01T00:00:00Z", clientMsgId: nil)
    }

    func testAssistantGetsCopySelectReadShare() {
        XCTAssertEqual(MessageMenu.items(for: message(.assistant, "답")), [.copy, .select, .readAloud, .share])
        XCTAssertEqual(MessageMenu.items(for: message(.assistant, "멈춘 답", status: .interrupted)), [.copy, .select, .readAloud, .share])
    }

    func testUserGetsCopySelectShare() {
        XCTAssertEqual(MessageMenu.items(for: message(.user, "질문")), [.copy, .select, .share])
        XCTAssertEqual(MessageMenu.items(for: message(.user, "실패한 질문", status: .failed)), [.copy, .select, .share])
    }

    func testNoMenuWhileStreamingOrEmptyOrOtherRoles() {
        XCTAssertEqual(MessageMenu.items(for: message(.assistant, "쓰는 중", status: .streaming)), [])
        XCTAssertEqual(MessageMenu.items(for: message(.assistant, "")), [])
        XCTAssertEqual(MessageMenu.items(for: message(.user, "  \n")), [], "사진만 보낸 질문")
        XCTAssertEqual(MessageMenu.items(for: message(.tool, "read_file a")), [])
        XCTAssertEqual(MessageMenu.items(for: message(.system, "답변 중단됨")), [])
    }

    func testAccessibilityActionsDropShareAndLockedReading() {
        let answer = message(.assistant, "답")
        XCTAssertEqual(MessageMenu.accessibilityItems(for: answer, canReadAloud: true), [.copy, .select, .readAloud])
        XCTAssertEqual(MessageMenu.accessibilityItems(for: answer, canReadAloud: false), [.copy, .select])
        XCTAssertEqual(MessageMenu.accessibilityItems(for: message(.user, "질문"), canReadAloud: true), [.copy, .select])
    }

    func testTitlesAreNounStyle() {
        XCTAssertEqual([MessageMenuItem.copy, .select, .readAloud, .share].map(\.title), ["복사", "텍스트 선택", "소리 내어 읽기", "공유"])
    }

    func testSelectionTextRendersMarkdownReadably() {
        let md = "## 정리\n\n**굵게** 쓴 [문서](https://example.com) 링크\n\n- 첫째\n- 둘째\n\n1. 하나\n2. 둘\n\n```swift\nlet a = 1\n```\n\n> 인용"
        let text = MessageSelectionText.attributed(message(.assistant, md))
        XCTAssertEqual(text.string, "정리\n\n굵게 쓴 문서 링크\n\n• 첫째\n• 둘째\n\n1. 하나\n2. 둘\n\nlet a = 1\n\n│ 인용")
        let linkAt = (text.string as NSString).range(of: "문서").location
        XCTAssertEqual(text.attribute(.link, at: linkAt, effectiveRange: nil) as? URL, URL(string: "https://example.com"))
        let boldAt = (text.string as NSString).range(of: "굵게").location
        let bold = text.attribute(.font, at: boldAt, effectiveRange: nil) as? UIFont
        XCTAssertTrue(bold?.fontDescriptor.symbolicTraits.contains(.traitBold) == true)
        let codeAt = (text.string as NSString).range(of: "let a").location
        let code = text.attribute(.font, at: codeAt, effectiveRange: nil) as? UIFont
        XCTAssertTrue(code?.fontDescriptor.symbolicTraits.contains(.traitMonoSpace) == true)
    }

    func testSelectionTextKeepsUserMessageAsTyped() {
        let text = MessageSelectionText.attributed(message(.user, "**그대로** 보여 줘\n둘째 줄"))
        XCTAssertEqual(text.string, "**그대로** 보여 줘\n둘째 줄")
    }

    func testSelectionTextIndentsNestedListsOnce() {
        let md = "- 바깥\n  - 안쪽 하나\n  - 안쪽 둘\n- 다음"
        let text = MessageSelectionText.attributed(markdown: md).string
        XCTAssertEqual(text, "• 바깥\n   • 안쪽 하나\n   • 안쪽 둘\n• 다음")
    }

    func testSelectionTextWritesCitationsAsBracketedNumbers() {
        let md = "설치 방법이 있습니다 ([github.com](https://github.com/a/b)). 끝"
        let text = MessageSelectionText.attributed(markdown: md)
        XCTAssertEqual(text.string, "설치 방법이 있습니다 [1]. 끝")
        let at = (text.string as NSString).range(of: "[1]").location
        XCTAssertNil(text.attribute(.link, at: at, effectiveRange: nil), "출처 번호는 링크가 아니다")
    }

    func testCopyPutsOnlyPlainTextOfSelection() {
        let view = PlainCopyTextView()
        view.attributedText = MessageSelectionText.attributed(markdown: "**굵은** 글과 나머지", color: .white)
        view.selectedRange = NSRange(location: 0, length: 5)
        view.copy(nil)
        XCTAssertEqual(UIPasteboard.general.string, "굵은 글과")
        XCTAssertEqual(UIPasteboard.general.types, ["public.utf8-plain-text"], "RTF(글자색·글꼴) 없이 평문만")
    }
}

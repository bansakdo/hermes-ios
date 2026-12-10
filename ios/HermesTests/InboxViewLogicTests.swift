import XCTest
@testable import Hermes

final class InboxViewLogicTests: XCTestCase {
    private func prompt(kind: String, state: String, answer: String? = nil) -> Prompt {
        Prompt(id: "p", kind: kind, chatId: "c", state: state, answer: answer,
               createdAt: "2026-11-14T09:00:00.000000+09:00", resolvedAt: nil, payload: PromptPayload())
    }

    func testStatusLabels() {
        XCTAssertNil(PromptText.statusLabel(prompt(kind: "approval", state: "open")))
        XCTAssertEqual(PromptText.statusLabel(prompt(kind: "approval", state: "answered", answer: "once")), "승인됨")
        XCTAssertEqual(PromptText.statusLabel(prompt(kind: "approval", state: "answered", answer: "deny")), "거절됨")
        XCTAssertEqual(PromptText.statusLabel(prompt(kind: "clarify", state: "answered", answer: "예")), "답변함")
        XCTAssertEqual(PromptText.statusLabel(prompt(kind: "approval", state: "expired")), "만료됨")
        XCTAssertEqual(PromptText.statusLabel(prompt(kind: "clarify", state: "closed")), "처리됨")
    }

    func testChoiceLabels() {
        func label(_ c: String) -> String { PromptText.choiceLabel(PromptAction(label: "원문", choice: c)) }
        XCTAssertEqual(label("once"), "한 번 허용")
        XCTAssertEqual(label("session"), "이 세션 동안 허용")
        XCTAssertEqual(label("always"), "항상 허용")
        XCTAssertEqual(label("deny"), "거절")
        XCTAssertEqual(label("other"), "원문")
    }
}

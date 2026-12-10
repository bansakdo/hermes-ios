import XCTest
@testable import Hermes

private func memoryPrompt(origin: String = "tool", target: String = "memory", profileName: String = "기본") -> Prompt {
    Prompt(id: "p_m", kind: "memory", chatId: "", state: "open", answer: nil,
           createdAt: "2026-11-24T09:00:00.000000+09:00", resolvedAt: nil,
           payload: PromptPayload(profile: "default", profileName: profileName, target: target, origin: origin,
                                  lines: [MemoryChangeLine(op: "add", text: "새 항목")], stale: false))
}

final class MemoryPromptTests: XCTestCase {
    func testHeaderMetaAndStatus() {
        var p = memoryPrompt(origin: "background_review", target: "user")
        XCTAssertEqual(MemoryPromptText.header(p), "🧠 기억 정리 요청")
        XCTAssertEqual(MemoryPromptText.meta(p), "기본 · 나에 대한 정보 · 기억 정리")
        p.payload.origin = "tool"; p.payload.target = "memory"
        XCTAssertEqual(MemoryPromptText.header(p), "🧠 기억 저장 요청")
        XCTAssertEqual(MemoryPromptText.meta(p), "기본 · 메모 · 대화 중")
        XCTAssertNil(PromptText.statusLabel(p))
        p.state = "answered"; p.answer = "approve"; XCTAssertEqual(PromptText.statusLabel(p), "승인됨")
        p.answer = "reject"; XCTAssertEqual(PromptText.statusLabel(p), "거절됨")
        p.state = "expired"; p.answer = nil; XCTAssertEqual(PromptText.statusLabel(p), "처리됨")
        p.state = "open"
        p.payload.stale = true
        XCTAssertEqual(PromptText.statusLabel(p), "오래된 요청 · 반영 불가")
        p.payload.stale = false; p.payload.error = "changed"
        XCTAssertEqual(PromptText.statusLabel(p), "반영 실패: 항목이 바뀜")
        let reasons = ["over_limit": "한도 초과", "blocked": "보안 검사", "drift": "파일 형식 오류",
                       "invalid": "잘못된 요청", "disabled": "대화에 넣기 꺼짐", "weird": "알 수 없는 오류"]
        for (code, text) in reasons {
            p.payload.error = code
            XCTAssertEqual(PromptText.statusLabel(p), "반영 실패: \(text)", code)
        }
    }

    func testDefaultProfileIdShowsAsGibon() {
        XCTAssertEqual(MemoryPromptText.profileLabel(memoryPrompt(profileName: "default")), "기본")
        XCTAssertEqual(MemoryPromptText.profileLabel(memoryPrompt(profileName: "업무")), "업무")
        var other = memoryPrompt(profileName: "default"); other.payload.profile = "support"
        XCTAssertEqual(MemoryPromptText.profileLabel(other), "default")
    }

    func testMetaShowsStagedDate() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let now = Date(serverTimestamp: "2026-11-24T15:00:00+09:00")!
        var p = memoryPrompt(origin: "background_review", target: "user")
        p.payload.stagedAt = "2026-10-09T14:03:00+09:00"
        XCTAssertEqual(MemoryPromptText.meta(p, now: now, calendar: cal), "기본 · 나에 대한 정보 · 기억 정리 · 10월 9일")
        p.payload.stagedAt = "2026-11-24T09:05:00+09:00"
        XCTAssertEqual(MemoryPromptText.meta(p, now: now, calendar: cal), "기본 · 나에 대한 정보 · 기억 정리 · 오늘 09:05")
        p.payload.stagedAt = "2025-12-31T23:00:00+09:00"
        XCTAssertEqual(MemoryPromptText.meta(p, now: now, calendar: cal), "기본 · 나에 대한 정보 · 기억 정리 · 2025년 12월 31일")
        p.payload.stagedAt = "nonsense"
        XCTAssertEqual(MemoryPromptText.meta(p, now: now, calendar: cal), "기본 · 나에 대한 정보 · 기억 정리")
        p.payload.stagedAt = nil
        XCTAssertEqual(MemoryPromptText.meta(p, now: now, calendar: cal), "기본 · 나에 대한 정보 · 기억 정리")
    }

    func testChoicesPerState() {
        var p = memoryPrompt()
        XCTAssertEqual(MemoryPromptText.choices(p), ["approve", "reject"])
        p.payload.error = "over_limit"
        XCTAssertEqual(MemoryPromptText.choices(p), ["approve", "reject"], "실패 카드는 재시도 가능")
        p.payload.stale = true
        XCTAssertEqual(MemoryPromptText.choices(p), ["reject"])
        XCTAssertEqual(PromptText.statusLabel(p), "오래된 요청 · 반영 불가", "stale이 error보다 우선")
        p.payload.stale = false; p.payload.error = nil
        p.state = "answered"; p.answer = "approve"
        XCTAssertEqual(MemoryPromptText.choices(p), [])
        p.state = "expired"
        XCTAssertEqual(MemoryPromptText.choices(p), [])
    }

    func testInboxIcon() {
        XCTAssertEqual(inboxIcon("memory"), "brain")
    }
}

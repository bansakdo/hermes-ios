import XCTest
@testable import Hermes

@MainActor
final class HomePresentationTests: XCTestCase {
    func testDateHeaderKorean() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let date = cal.date(from: DateComponents(year: 2026, month: 11, day: 17, hour: 9))!
        XCTAssertEqual(HomePresentation.dateHeader(date, calendar: cal), "11월 17일 화요일")
    }

    func testConnectionPill() {
        XCTAssertEqual(HomePresentation.connectionPill(.connected).text, "연결됨")
        XCTAssertEqual(HomePresentation.connectionPill(.connected).tone, .good)
        XCTAssertEqual(HomePresentation.connectionPill(.connecting).text, "연결 중")
        XCTAssertEqual(HomePresentation.connectionPill(.offline).text, "오프라인")
        XCTAssertEqual(HomePresentation.connectionPill(.offline).tone, .bad)
        XCTAssertEqual(HomePresentation.connectionPill(.unauthorized).text, "토큰 확인 필요")
        XCTAssertEqual(HomePresentation.connectionPill(.unauthorized).tone, .warning)
    }

    private func summary(unread: Int = 0, failing: Int = 0, running: Int = 0, waiting: Int = 0, recent: Int = 0,
                         attention: Int = 0, runningJobs: Int = 0, stale: Bool = false,
                         answering: [String] = []) -> HomeSummary {
        let t = "2026-11-17T09:00:00.000000+09:00"
        return HomeSummary(
            unread: unread, failingCount: failing, runningCount: running,
            waiting: (0..<waiting).map { InboxItem(id: "i\($0)", kind: "prompt", title: "t", body: "b", sourceJob: nil,
                chatId: nil, createdAt: t, readAt: nil, resolvedAt: nil, prompt: nil) },
            recent: (0..<recent).map { Conversation(chatId: "c\($0)", title: nil, summary: nil, createdAt: t,
                lastActiveAt: t, archived: 0, lastMessage: nil) },
            answering: answering.map { Conversation(chatId: $0, title: nil, summary: nil, createdAt: t,
                lastActiveAt: t, archived: 0, lastMessage: nil, answering: true) },
            attentionJobs: (0..<attention).map { CronJob(id: "j\($0)", name: "n", scheduleText: "s", scheduleRaw: nil,
                enabled: true, state: nil, nextRunAt: nil, lastRunAt: nil, lastResult: nil, lastStatus: nil,
                failureStreak: 1, running: false, lastError: nil) },
            runningJobs: (0..<runningJobs).map { CronJob(id: "r\($0)", name: "r", scheduleText: "s", scheduleRaw: nil,
                enabled: true, state: nil, nextRunAt: nil, lastRunAt: nil, lastResult: nil, lastStatus: nil,
                failureStreak: 0, running: true, lastError: nil) },
            tickerStale: stale)
    }

    func testGreetingBoundaries() {
        for h in [22, 23, 0, 4] { XCTAssertEqual(HomePresentation.greeting(hour: h), "좋은 밤이에요", "hour \(h)") }
        for h in [5, 10] { XCTAssertEqual(HomePresentation.greeting(hour: h), "좋은 아침이에요", "hour \(h)") }
        for h in [11, 16] { XCTAssertEqual(HomePresentation.greeting(hour: h), "좋은 오후예요", "hour \(h)") }
        for h in [17, 21] { XCTAssertEqual(HomePresentation.greeting(hour: h), "좋은 저녁이에요", "hour \(h)") }
    }

    private func sections(_ s: HomeSummary, waiting: Bool = true, recent: Bool = true, jobs: Bool = true)
        -> HomePresentation.Sections {
        HomePresentation.sections(s, showWaiting: waiting, showRecent: recent, showJobs: jobs)
    }

    private func attentionIDs(_ s: HomePresentation.Sections) -> [String] { s.attention.map(\.id) }
    private func answeringIDs(_ s: HomePresentation.Sections) -> [String] { s.answering.map(\.id) }
    private func recentIDs(_ s: HomePresentation.Sections) -> [String] { s.recent.map(\.chatId) }

    func testSectionsGroupEachKindAndKeepOrder() {
        let s = sections(summary(waiting: 2, recent: 2, attention: 2, runningJobs: 1, answering: ["a0"]))
        XCTAssertEqual(attentionIDs(s), ["prompt:i0", "prompt:i1", "job:j0", "job:j1"], "카드 먼저, 실패 작업 다음")
        XCTAssertEqual(answeringIDs(s), ["chat:a0", "job:r0"], "답변 중 대화 먼저, 실행 중 작업 다음")
        XCTAssertEqual(recentIDs(s), ["c0", "c1"])
        XCTAssertEqual(s.visible, [.attention, .answering, .recent])
    }

    func testEmptySectionsHidden() {
        XCTAssertEqual(sections(summary()).visible, [])
        XCTAssertTrue(sections(summary()).isEmpty)
        XCTAssertEqual(sections(summary(recent: 1)).visible, [.recent])
        XCTAssertEqual(sections(summary(runningJobs: 1)).visible, [.answering])
        XCTAssertEqual(sections(summary(waiting: 1)).visible, [.attention])
        // 예약 실행기 중단 안내만 있어도 확인 필요가 보인다.
        XCTAssertEqual(sections(summary(stale: true)).visible, [.attention])
        XCTAssertTrue(sections(summary(stale: true)).tickerStale)
    }

    func testRecentLimitAndExcludesConversationsShownAbove() {
        // 후보 6개 중 답변 중(c0)을 빼고 3개만.
        let s = sections(summary(recent: 6, answering: ["c0"]))
        XCTAssertEqual(answeringIDs(s), ["chat:c0"])
        XCTAssertEqual(recentIDs(s), ["c1", "c2", "c3"])
        XCTAssertEqual(HomePresentation.recentLimit, 3)
        XCTAssertEqual(recentIDs(HomePresentation.sections(summary(recent: 6), showWaiting: true, showRecent: true,
                                                           showJobs: true, recentLimit: 2)), ["c0", "c1"])
    }

    func testConversationWaitingOnCardLeavesAnsweringAndRecent() {
        // 카드 i0이 대화 c1에 달려 있다: 사용자를 기다리는 대화라 답변 중·최근 대화에 또 나오지 않는다.
        var base = summary(waiting: 1, recent: 3, answering: ["c1", "a9"])
        base.waiting[0].chatId = "c1"
        let s = sections(base)
        XCTAssertEqual(attentionIDs(s), ["prompt:i0"])
        XCTAssertEqual(answeringIDs(s), ["chat:a9"])
        XCTAssertEqual(recentIDs(s), ["c0", "c2"])
        // 카드를 숨기면(설정) 그 대화는 다시 답변 중에 나온다.
        let hidden = sections(base, waiting: false)
        XCTAssertEqual(attentionIDs(hidden), [])
        XCTAssertEqual(answeringIDs(hidden), ["chat:c1", "chat:a9"])
    }

    func testPromptChatIdPrefersPrompt() {
        let t = "2026-11-17T09:00:00.000000+09:00"
        let prompt = Prompt(id: "p", kind: "approval", chatId: "c_p", state: "open", answer: nil, createdAt: t,
                            resolvedAt: nil, payload: PromptPayload())
        var item = InboxItem(id: "i", kind: "approval", title: "t", body: "b", sourceJob: nil, chatId: "c_i",
                             createdAt: t, readAt: nil, resolvedAt: nil, prompt: prompt)
        XCTAssertEqual(HomePresentation.promptChatId(item), "c_p")
        item.prompt = nil
        XCTAssertEqual(HomePresentation.promptChatId(item), "c_i")
    }

    func testRunningAndFailingJobListedOnceAsAnswering() {
        let base = summary(attention: 1, runningJobs: 1)
        let both = HomeSummary(unread: 0, failingCount: 2, runningCount: 1, waiting: [], recent: [],
                               attentionJobs: base.runningJobs + base.attentionJobs, runningJobs: base.runningJobs,
                               tickerStale: false)
        let s = sections(both)
        XCTAssertEqual(attentionIDs(s), ["job:j0"])
        XCTAssertEqual(answeringIDs(s), ["job:r0"])
    }

    func testSectionsRespectToggles() {
        let full = summary(waiting: 1, recent: 2, attention: 1, runningJobs: 1, stale: true, answering: ["a0"])
        let noWaiting = sections(full, waiting: false)
        XCTAssertEqual(attentionIDs(noWaiting), ["job:j0"])
        let noJobs = sections(full, jobs: false)
        XCTAssertEqual(attentionIDs(noJobs), ["prompt:i0"])
        XCTAssertFalse(noJobs.tickerStale)
        XCTAssertEqual(answeringIDs(noJobs), ["chat:a0"])
        let noRecent = sections(full, recent: false)
        XCTAssertEqual(answeringIDs(noRecent), ["job:r0"], "답변 중 대화는 최근 대화 설정을 따른다")
        XCTAssertEqual(recentIDs(noRecent), [])
        XCTAssertTrue(sections(full, waiting: false, recent: false, jobs: false).isEmpty)
    }

    // MARK: 요약 칩

    func testChipCounts() {
        var s = summary(unread: 3, waiting: 1, attention: 2, runningJobs: 1, answering: ["a0", "c_1"])
        XCTAssertEqual(HomePresentation.chipCounts(s, showWaiting: true),
                       .init(unread: 3, failed: 2, answering: 3))
        // 카드를 기다리는 대화는 답변 중으로 세지 않는다(섹션과 같은 규칙).
        s.waiting[0].chatId = "c_1"
        XCTAssertEqual(HomePresentation.chipCounts(s, showWaiting: true).answering, 2)
        XCTAssertEqual(HomePresentation.chipCounts(s, showWaiting: false).answering, 3)
        XCTAssertEqual(HomePresentation.chipCounts(summary(), showWaiting: true).total, 0)
    }

    func testRowsCappedButHeaderCountsAll() {
        let s = sections(summary(waiting: 3, attention: 5, runningJobs: 3, answering: ["a0", "a1"]))
        XCTAssertEqual(attentionIDs(s), ["prompt:i0", "prompt:i1", "job:j0", "job:j1", "job:j2"])
        XCTAssertEqual(s.attentionCount, 8)
        XCTAssertEqual(answeringIDs(s), ["chat:a0", "chat:a1", "job:r0"])
        XCTAssertEqual(HomePresentation.answeringLimit, 3)
        XCTAssertEqual(s.answeringCount, 5)
    }

    /// 섹션을 모두 켜 두면 칩과 섹션 머리 숫자가 같다.
    func testChipsAgreeWithSectionCounts() {
        var base = summary(unread: 1, waiting: 2, attention: 4, runningJobs: 2, answering: ["a0", "c1", "a2"])
        base.waiting[0].chatId = "c1"
        let s = sections(base)
        let chips = HomePresentation.chipCounts(base, showWaiting: true)
        XCTAssertEqual(chips.answering, s.answeringCount)
        XCTAssertEqual(chips.answering, 4)
        XCTAssertEqual(chips.failed, s.attentionCount - base.waiting.count)
        XCTAssertEqual(chips.failed, 4)
    }

    func testRowLabel() {
        XCTAssertEqual(HomePresentation.rowLabel(title: "리포트 백업", subtitle: "실행 중"), "리포트 백업, 실행 중")
        XCTAssertEqual(HomePresentation.rowLabel(title: "새 대화", subtitle: nil), "새 대화")
        XCTAssertEqual(HomePresentation.rowLabel(title: "새 대화", subtitle: ""), "새 대화")
    }

    func testChipDestinations() {
        let full = summary(unread: 1, failing: 1, attention: 1, runningJobs: 1, answering: ["a0"])
        let fs = sections(full)
        XCTAssertEqual(HomePresentation.destination(.unread, sections: fs, summary: full), .tab(.inbox))
        XCTAssertEqual(HomePresentation.destination(.failed, sections: fs, summary: full), .section(.attention))
        XCTAssertEqual(HomePresentation.destination(.answering, sections: fs, summary: full), .section(.answering))
        // 섹션이 홈에 없으면 해당 탭으로 간다.
        let off = sections(full, recent: false, jobs: false)
        XCTAssertEqual(HomePresentation.destination(.failed, sections: off, summary: full), .tab(.jobs))
        XCTAssertEqual(HomePresentation.destination(.answering, sections: off, summary: full), .tab(.jobs))
        let chatsOnly = summary(answering: ["a0"])
        XCTAssertEqual(HomePresentation.destination(.answering, sections: sections(chatsOnly, recent: false), summary: chatsOnly),
                       .tab(.chat))
        // 카드만 있는 확인 필요는 실패 칩의 갈 곳이 아니다.
        let promptsOnly = summary(failing: 1, waiting: 1)
        XCTAssertEqual(HomePresentation.destination(.failed, sections: sections(promptsOnly), summary: promptsOnly), .tab(.jobs))
    }

    // MARK: 줄 문구

    func testPromptRowCopy() {
        let t = "2026-11-17T09:00:00.000000+09:00"
        let approval = InboxItem(id: "i", kind: "approval", title: "승인 요청: systemctl restart gw", body: "b",
                                 sourceJob: nil, chatId: "c", createdAt: t, readAt: nil, resolvedAt: nil, prompt: nil)
        XCTAssertEqual(HomePresentation.promptTitle(approval), "systemctl restart gw")
        XCTAssertEqual(HomePresentation.promptSubtitle(approval, conversationTitle: "Hermes 오류 원인 분석"),
                       "Hermes 오류 원인 분석 · 승인 요청")
        XCTAssertEqual(HomePresentation.promptSubtitle(approval, conversationTitle: nil), "승인 요청")
        var question = approval
        question.kind = "clarify"
        question.title = "질문: 어느 쪽으로 할까요?"
        XCTAssertEqual(HomePresentation.promptTitle(question), "어느 쪽으로 할까요?")
        XCTAssertEqual(HomePresentation.promptSubtitle(question, conversationTitle: ""), "질문")
        question.title = "그냥 제목"
        XCTAssertEqual(HomePresentation.promptTitle(question), "그냥 제목")
    }

    func testFailingSubtitle() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "Asia/Seoul")!
        let now = cal.date(from: DateComponents(year: 2026, month: 11, day: 20, hour: 9))!
        var job = CronJob(id: "j", name: "Server backup daily check", scheduleText: "s", scheduleRaw: nil, enabled: true,
                          state: nil, nextRunAt: nil, lastRunAt: "2026-11-20T02:00:00.000000+09:00", lastResult: "failed",
                          lastStatus: nil, failureStreak: 15, running: false, lastError: nil)
        XCTAssertEqual(HomePresentation.failingSubtitle(job, now: now, calendar: cal), "연속 실패 15회 · 마지막 02:00")
        job.lastRunAt = nil
        XCTAssertEqual(HomePresentation.failingSubtitle(job, now: now, calendar: cal), "연속 실패 15회")
    }

    func testQuietCountsRunningJobsAndChipsOnlyWhenSummaryShown() {
        XCTAssertFalse(quiet(summary(runningJobs: 1)))
        XCTAssertTrue(quiet(summary(runningJobs: 1), summary: false, jobs: false))
    }

    private func quiet(_ s: HomeSummary, summary: Bool = true, waiting: Bool = true, recent: Bool = true,
                       jobs: Bool = true) -> Bool {
        HomePresentation.isQuiet(s, showSummary: summary, showWaiting: waiting, showRecent: recent, showJobs: jobs)
    }

    func testQuietWhenEverythingEmptyWithDefaults() {
        XCTAssertTrue(quiet(summary()))
    }

    func testNotQuietWhenAnyEnabledSectionHasContent() {
        XCTAssertFalse(quiet(summary(unread: 1)))
        XCTAssertFalse(quiet(summary(answering: ["a0"])))
        XCTAssertFalse(quiet(summary(waiting: 1)))
        XCTAssertFalse(quiet(summary(recent: 1)))
        XCTAssertFalse(quiet(summary(attention: 1)))
        XCTAssertFalse(quiet(summary(stale: true)))
    }

    func testDisabledSectionsDoNotCount() {
        XCTAssertTrue(quiet(summary(unread: 2), summary: false))
        XCTAssertTrue(quiet(summary(waiting: 1), waiting: false))
        XCTAssertTrue(quiet(summary(recent: 1), recent: false))
        // 실패 작업은 칩이 세므로(칩은 설정과 상관없이 전체를 센다) 칩도 끄면 조용하다.
        XCTAssertFalse(quiet(summary(attention: 1, stale: true), jobs: false))
        XCTAssertTrue(quiet(summary(attention: 1, stale: true), summary: false, jobs: false))
    }

    func testAnsweringRespectsShowRecentInQuiet() {
        // 답변 중 칩이 대화를 세므로, 섹션을 숨겨도 칩이 보이면 조용하지 않다.
        XCTAssertFalse(quiet(summary(answering: ["a0"]), recent: false))
        XCTAssertTrue(quiet(summary(answering: ["a0"]), summary: false, recent: false))
        XCTAssertFalse(quiet(summary(answering: ["a0"]), summary: false))
    }

    func testConversationDecodesWithoutAnsweringField() throws {
        let d = JSONDecoder(); d.keyDecodingStrategy = .convertFromSnakeCase
        let base = #"{"chat_id":"c","created_at":"t","last_active_at":"t","archived":0"#
        XCTAssertFalse(try d.decode(Conversation.self, from: Data((base + "}").utf8)).answering)
        XCTAssertTrue(try d.decode(Conversation.self, from: Data((base + #","answering":true}"#).utf8)).answering)
    }
}

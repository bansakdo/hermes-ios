import XCTest
@testable import Hermes

private let t0 = "2026-11-17T09:00:00.000000+09:00"

private func homeConv(_ id: String, active: String, archived: Int = 0) -> Conversation {
    Conversation(chatId: id, title: "대화 \(id)", summary: nil, createdAt: t0, lastActiveAt: active,
                 archived: archived, lastMessage: nil)
}

private func homeJob(_ id: String, streak: Int = 0, running: Bool = false, state: String? = "scheduled") -> CronJob {
    CronJob(id: id, name: "작업 \(id)", scheduleText: "30분마다", scheduleRaw: nil, enabled: true, state: state,
            nextRunAt: nil, lastRunAt: nil, lastResult: nil, lastStatus: nil, failureStreak: streak,
            running: running, lastError: nil)
}

private func homeItem(_ id: String, created: String) -> InboxItem {
    InboxItem(id: id, kind: "prompt", title: "t", body: "b", sourceJob: nil, chatId: "c_1", createdAt: created,
              readAt: nil, resolvedAt: nil, prompt: nil)
}

/// 취소에 반응하는 문(URLSession처럼 기다리는 작업이 취소되면 CancellationError를 던진다).
private final class Latch: @unchecked Sendable {
    private let lock = NSLock()
    private var opened = false
    var isOpen: Bool { lock.withLock { opened } }
    func open() { lock.withLock { opened = true } }
    func wait() async throws {
        while !isOpen { try await Task.sleep(for: .milliseconds(5)) }
    }
}

@MainActor
private func waitUntil(_ what: String = "condition", _ condition: () -> Bool) async {
    for _ in 0..<400 {
        if condition() { return }
        try? await Task.sleep(for: .milliseconds(5))
    }
    XCTFail("timed out: \(what)")
}

@MainActor
final class HomeTests: XCTestCase {
    private func settings() -> (AppSettings, UserDefaults, String) {
        let suite = "home-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (AppSettings(defaults: defaults), defaults, suite)
    }

    // MARK: 설정

    func testStaleFirstScreenValueIsIgnored() {
        let suite = "home-mig-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("lastConversation", forKey: "firstScreen")
        let s = AppSettings(defaults: defaults)
        XCTAssertTrue(s.showSummary)
        XCTAssertNil(defaults.object(forKey: "firstScreen"))
    }

    func testSectionTogglesPersist() {
        let (s, defaults, suite) = settings()
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(s.showSummary && s.showWaiting && s.showRecent && s.showJobs)
        s.showSummary = false
        s.showWaiting = false
        s.showRecent = false
        s.showJobs = false
        let again = AppSettings(defaults: defaults)
        XCTAssertFalse(again.showSummary || again.showWaiting || again.showRecent || again.showJobs)
        again.showRecent = true
        let third = AppSettings(defaults: defaults)
        XCTAssertTrue(third.showRecent)
        XCTAssertFalse(third.showSummary)
    }

    // MARK: 요약

    func testSummaryCountsAndLimits() {
        let convs = [homeConv("a", active: "2026-11-17T08:00:00.000000+09:00"),
                     homeConv("b", active: "2026-11-17T10:00:00.000000+09:00"),
                     homeConv("c", active: "2026-11-17T09:00:00.000000+09:00")]
        let items = [homeItem("i1", created: "2026-11-17T08:00:00.000000+09:00"),
                     homeItem("i2", created: "2026-11-17T10:00:00.000000+09:00"),
                     homeItem("i3", created: "2026-11-17T09:00:00.000000+09:00")]
        let jobs = [homeJob("j1", streak: 1), homeJob("j2", streak: 5), homeJob("j3", streak: 3),
                    homeJob("j4", streak: 2, running: true), homeJob("j5", running: true)]
        let s = HomeSummary.make(conversations: convs, inboxItems: items, unread: 7, jobs: jobs, tickerStale: false)
        XCTAssertEqual(s.unread, 7)
        XCTAssertEqual(s.failingCount, 3, "실행 중인 실패 작업(j4)은 답변 중에서 센다")
        XCTAssertEqual(s.runningCount, 2)
        XCTAssertEqual(s.waiting.map(\.id), ["i2", "i3", "i1"], "카드는 자르지 않는다(섹션이 자른다)")
        XCTAssertEqual(s.recent.map(\.chatId), ["b", "c", "a"])
        XCTAssertEqual(s.attentionJobs.map(\.id), ["j2", "j3", "j1"])
        XCTAssertFalse(s.tickerStale)
    }

    /// 연속 실패 상위 작업이 모두 실행 중이어도 실행 중이 아닌 실패 작업이 확인 필요에 나온다(자르기 전에 뺀다).
    func testRunningFailingJobsDoNotCrowdOutFailingRows() {
        let jobs = [homeJob("r1", streak: 9, running: true), homeJob("r2", streak: 8, running: true),
                    homeJob("r3", streak: 7, running: true), homeJob("f4", streak: 2)]
        let s = HomeSummary.make(conversations: [], inboxItems: [], unread: 0, jobs: jobs, tickerStale: false)
        let sections = HomePresentation.sections(s, showWaiting: true, showRecent: true, showJobs: true)
        XCTAssertEqual(sections.attention.map(\.id), ["job:f4"])
        XCTAssertEqual(sections.answering.map(\.id), ["job:r1", "job:r2", "job:r3"])
        XCTAssertEqual(HomePresentation.chipCounts(s, showWaiting: true), .init(unread: 0, failed: 1, answering: 3))
    }

    func testRecentCandidatesCapped() {
        let convs = (0..<12).map { homeConv("c\($0)", active: String(format: "2026-11-17T%02d:00:00.000000+09:00", $0)) }
        let s = HomeSummary.make(conversations: convs, inboxItems: [], unread: 0, jobs: [], tickerStale: false)
        XCTAssertEqual(s.recent.count, HomeSummary.recentLimit)
        XCTAssertEqual(s.recent.first?.chatId, "c11")
    }

    /// 스토어(FakeAPI)에서 받은 값 그대로 홈 세 섹션과 칩 숫자를 만든다.
    func testSectionsFromStores() async {
        let api = FakeAPI()
        var answering = homeConv("c_busy", active: "2026-11-17T11:00:00.000000+09:00")
        answering.answering = true
        var waiting = homeConv("c_wait", active: "2026-11-17T10:30:00.000000+09:00")
        waiting.answering = true
        api.conversationsList = [answering, waiting,
                                 homeConv("c_old", active: "2026-11-17T08:00:00.000000+09:00"),
                                 homeConv("c_new", active: "2026-11-17T10:00:00.000000+09:00"),
                                 homeConv("c_mid", active: "2026-11-17T09:00:00.000000+09:00"),
                                 homeConv("c_least", active: "2026-11-17T07:00:00.000000+09:00")]
        let prompt = Prompt(id: "p1", kind: "approval", chatId: "c_wait", state: "open", answer: nil, createdAt: t0,
                            resolvedAt: nil, payload: PromptPayload(command: "systemctl restart gw"))
        api.inboxItems = [InboxItem(id: "i1", kind: "approval", title: "승인 요청: systemctl restart gw", body: "b",
                                    sourceJob: nil, chatId: "c_wait", createdAt: t0, readAt: nil, resolvedAt: nil,
                                    prompt: prompt),
                          InboxItem(id: "i2", kind: "cron", title: "보고", body: "b", sourceJob: "j", chatId: nil,
                                    createdAt: t0, readAt: nil, resolvedAt: nil, prompt: nil)]
        api.inboxUnread = 2
        api.jobsScript = [[homeJob("ha", streak: 15), homeJob("run", running: true), homeJob("ok")]]
        let store = ChatStore(api: api)
        let inbox = InboxStore(api: api)
        let jobs = JobsStore(api: api)
        await store.refresh()
        await inbox.refresh()
        await jobs.refresh()

        let summary = HomeSummary.make(conversations: store.conversations, inboxItems: inbox.openItems, unread: inbox.unread,
                                       jobs: jobs.jobs, tickerStale: jobs.tickerStale,
                                       isAnswering: { store.isAnswering($0.chatId) })
        let sections = HomePresentation.sections(summary, showWaiting: true, showRecent: true, showJobs: true)
        XCTAssertEqual(sections.attention.map(\.id), ["prompt:i1", "job:ha"])
        XCTAssertEqual(sections.answering.map(\.id), ["chat:c_busy", "job:run"])
        XCTAssertEqual(sections.recent.map(\.chatId), ["c_new", "c_mid", "c_old"])
        XCTAssertEqual(sections.visible, [.attention, .answering, .recent])
        XCTAssertEqual(HomePresentation.chipCounts(summary, showWaiting: true), .init(unread: 2, failed: 1, answering: 2))
    }

    // MARK: 홈에서 다른 탭 열기

    func testOpenJobAndOpenList() {
        let nav = AppNavigation(tab: .home)
        nav.openJob("j1")
        XCTAssertEqual(nav.tab, .jobs)
        XCTAssertEqual(nav.jobsPath.count, 1)
        nav.openList(.jobs)
        XCTAssertTrue(nav.jobsPath.isEmpty)

        nav.chatPath = [.chat("c1")]
        nav.openList(.chat)
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath, [])

        nav.inboxPath = [.item("i1")]
        nav.openList(.inbox)
        XCTAssertEqual(nav.tab, .inbox)
        XCTAssertEqual(nav.inboxPath, [])
    }

    func testSummaryExcludesCompletedJobs() {
        let jobs = [homeJob("done", streak: 2, state: "completed"), homeJob("bad", streak: 1)]
        let s = HomeSummary.make(conversations: [], inboxItems: [], unread: 0, jobs: jobs, tickerStale: false)
        XCTAssertEqual(s.failingCount, 1)
        XCTAssertEqual(s.attentionJobs.map(\.id), ["bad"])
    }

    // MARK: 보내기 요청

    func testHomeSendRequestRoutes() async {
        let api = FakeAPI()
        let store = ChatStore(api: api)
        let nav = AppNavigation()

        nav.requestSend(HomeSendRequest(text: "자동", target: .auto))
        XCTAssertEqual(nav.chatPath, [.new])
        XCTAssertEqual(nav.tab, .chat)
        let auto = nav.takePendingSend(forChat: nil)
        XCTAssertNotNil(auto)
        await auto?.dispatch(on: store)
        XCTAssertNil(nav.takePendingSend(forChat: nil))

        nav.requestSend(HomeSendRequest(text: "이어서", target: .chat("c_9")))
        XCTAssertEqual(nav.chatPath, [.chat("c_9")])
        XCTAssertNil(nav.takePendingSend(forChat: nil), "다른 화면은 소비하지 않는다")
        XCTAssertNil(nav.takePendingSend(forChat: "c_1"))
        let chat = nav.takePendingSend(forChat: "c_9")
        await chat?.dispatch(on: store)
        XCTAssertNil(nav.takePendingSend(forChat: "c_9"), "두 번 소비해도 한 번")

        nav.requestSend(HomeSendRequest(text: "새로", target: .newConversation))
        XCTAssertEqual(nav.chatPath, [.new])
        let fresh = nav.takePendingSend(forChat: nil)
        await fresh?.dispatch(on: store)
        XCTAssertNil(nav.takePendingSend(forChat: nil))

        XCTAssertEqual(api.sendCalls.count, 3)
        XCTAssertNil(api.sendCalls[0].chatId); XCTAssertEqual(api.sendCalls[0].text, "자동"); XCTAssertTrue(api.sendCalls[0].route)
        XCTAssertEqual(api.sendCalls[1].chatId, "c_9"); XCTAssertFalse(api.sendCalls[1].route)
        XCTAssertNil(api.sendCalls[2].chatId); XCTAssertEqual(api.sendCalls[2].text, "새로"); XCTAssertFalse(api.sendCalls[2].route)
    }

    /// 이미 같은 화면이 열려 있어도(경로가 같아도) 매 요청이 새 스택(세대)을 만들어 새 ChatView가 가져간다.
    func testRequestSendAlwaysForcesFreshScreen() {
        let nav = AppNavigation()
        nav.chatPath = [.chat("c_9")]
        let before = nav.chatEpoch
        nav.requestSend(HomeSendRequest(text: "같은 대화", target: .chat("c_9")))
        XCTAssertEqual(nav.chatPath, [.chat("c_9")])
        XCTAssertEqual(nav.chatEpoch, before + 1)
        XCTAssertNotNil(nav.takePendingSend(forChat: "c_9"))

        nav.chatPath = [.new]
        let before2 = nav.chatEpoch
        nav.requestSend(HomeSendRequest(text: "자동", target: .auto))
        XCTAssertEqual(nav.chatEpoch, before2 + 1)
        XCTAssertNotNil(nav.takePendingSend(forChat: nil))
        nav.requestSend(HomeSendRequest(text: "새로", target: .newConversation))
        XCTAssertEqual(nav.chatEpoch, before2 + 2)
        XCTAssertNotNil(nav.takePendingSend(forChat: nil))
    }

    /// 앞선 요청을 가져가기 전에 새 요청이 오면 새 요청이 대체한다(한 번에 하나만 보낸다).
    func testSecondRequestReplacesUnconsumedFirst() {
        let nav = AppNavigation()
        nav.requestSend(HomeSendRequest(text: "첫째", target: .auto))
        nav.requestSend(HomeSendRequest(text: "둘째", target: .chat("c_2")))
        XCTAssertNil(nav.takePendingSend(forChat: nil))
        XCTAssertEqual(nav.takePendingSend(forChat: "c_2")?.text, "둘째")
        XCTAssertNil(nav.takePendingSend(forChat: "c_2"))
    }

    /// 홈 보내기는 대상 화면(.task)의 수명과 떨어져 있다: 화면이 사라져(뒤로·탭 이동·다음 홈 보내기) 그 작업이
    /// 취소돼도 보내기는 끝까지 가서 확인되고, 연결이 오프라인으로 바뀌지 않는다.
    func testHomeSendSurvivesScreenTaskCancellation() async {
        let api = FakeAPI()
        let latch = Latch()
        api.sendGate = { try await latch.wait() }
        let store = ChatStore(api: api)
        let nav = AppNavigation()
        nav.requestSend(HomeSendRequest(text: "보내 줘", target: .auto))
        var outcome: SendOutcome?

        let screen = Task { @MainActor in
            nav.startPendingSend(forChat: nil, on: store) { outcome = $0 }
            try? await Task.sleep(for: .seconds(30))  // 화면이 떠 있는 동안
        }
        await waitUntil("send started") { api.sendCalls.count == 1 }
        XCTAssertNil(nav.takePendingSend(forChat: nil), "요청은 이미 가져갔다")
        screen.cancel()
        try? await Task.sleep(for: .milliseconds(20))
        latch.open()
        await waitUntil("send finished") { outcome != nil }

        guard case .sent(let chatId, _, _, _)? = outcome else { return XCTFail("expected .sent, got \(String(describing: outcome))") }
        XCTAssertEqual(chatId, "c_new")
        XCTAssertEqual(store.messages[chatId]?.map(\.isLocal), [false], "확인된 메시지 하나")
        XCTAssertNil(store.messages[ChatStore.draftChatId], "실패한 사본이 draft에 남지 않는다")
        XCTAssertNotEqual(store.connection, .offline)
    }
}

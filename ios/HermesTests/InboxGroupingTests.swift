// 구현 목적: 편지함 반복 알림 묶기 검증. 묶음 경계(연속·종류·제목·작업), 응답이 필요한 항목, 보이는 목록 기준(칩·검색),
// 안 읽음·시각 문구, 실시간 추가와 열린 상세, 선택 모드 개수, 묶음 읽음·삭제가 기존 일괄 경로를 쓰는지.
import XCTest
@testable import Hermes

private let seoul = TimeZone(identifier: "Asia/Seoul")!

/// 11월 28일(토) 기준 시각. day는 11월의 날짜, hour·minute은 서울 시각.
private func stamp(_ day: Int, _ hour: Int, _ minute: Int = 0) -> String {
    String(format: "2026-11-%02dT%02d:%02d:00.000000+09:00", day, hour, minute)
}

private func openPrompt(_ id: String) -> Prompt {
    Prompt(id: id, kind: "approval", chatId: "c_1", state: "open", answer: nil, createdAt: stamp(28, 9),
           resolvedAt: nil,
           payload: PromptPayload(command: "rm x", description: "삭제",
                                  actions: [PromptAction(label: "허용", choice: "once")], smartDenied: false))
}

private func item(_ id: String, kind: String = "incident", title: String = "메일 요약 작업 오류 분석",
                  job: String? = "j_mail", body: String = "b", at: String = stamp(28, 9),
                  read: Bool = false, prompt: Prompt? = nil) -> InboxItem {
    InboxItem(id: id, kind: kind, title: title, body: body, sourceJob: job, chatId: nil, createdAt: at,
              readAt: read ? at : nil, resolvedAt: nil, prompt: prompt)
}

final class InboxGroupingTests: XCTestCase {
    private func shape(_ entries: [InboxEntry]) -> [[String]] { entries.map { $0.items.map(\.id) } }

    // MARK: 묶음 경계

    func testGroupsOnlyConsecutiveSameAlerts() {
        let list = [item("a1"), item("a2"), item("b", kind: "cron", title: "아침 브리핑"), item("a3"), item("a4")]
        let entries = InboxGrouping.group(list)
        XCTAssertEqual(shape(entries), [["a1", "a2"], ["b"], ["a3", "a4"]])
        XCTAssertEqual(entries.map(\.id), ["a1", "b", "a3"], "묶음 id는 가장 최근 항목 id")
        XCTAssertEqual(entries.map(\.isGroup), [true, false, true])
        XCTAssertEqual(entries[0].latest.id, "a1")
        XCTAssertEqual(entries[0].earliest.id, "a2")
    }

    func testDifferentKindTitleOrJobSplits() {
        let list = [
            item("a"), item("kind", kind: "cron"),
            item("b"), item("title", title: "다른 오류 분석"),
            item("c"), item("job", job: "j_other"),
            item("d"), item("nojob", job: nil), item("nojob2", job: nil),
        ]
        XCTAssertEqual(shape(InboxGrouping.group(list)),
                       [["a"], ["kind"], ["b"], ["title"], ["c"], ["job"], ["d"], ["nojob", "nojob2"]])
    }

    func testGroupedKinds() {
        XCTAssertEqual(InboxGrouping.groupedKinds, ["incident", "cron", "notice"])
        let cron = [item("c1", kind: "cron", title: "백업"), item("c2", kind: "cron", title: "백업")]
        let notice = [item("n1", kind: "notice", title: "게이트웨이", job: nil),
                      item("n2", kind: "notice", title: "게이트웨이", job: nil)]
        XCTAssertEqual(shape(InboxGrouping.group(cron + notice)), [["c1", "c2"], ["n1", "n2"]])
    }

    func testResponseNeededItemsStayAlone() {
        let approvals = [item("p1", kind: "approval", title: "승인", prompt: openPrompt("x1")),
                         item("p2", kind: "approval", title: "승인", prompt: openPrompt("x2"))]
        let others = [item("m1", kind: "memory", title: "기억"), item("m2", kind: "memory", title: "기억"),
                      item("g1", kind: "group_plan", title: "계획"), item("g2", kind: "group_plan", title: "계획"),
                      item("q1", kind: "clarify", title: "질문"), item("q2", kind: "clarify", title: "질문")]
        // 묶는 종류라도 프롬프트가 달렸으면 혼자다.
        let prompted = [item("n1", kind: "notice", title: "알림", prompt: openPrompt("x3")),
                        item("n2", kind: "notice", title: "알림")]
        let entries = InboxGrouping.group(approvals + others + prompted)
        XCTAssertTrue(entries.allSatisfy { !$0.isGroup })
        XCTAssertEqual(entries.count, 10)
    }

    // MARK: 보이는 목록 기준

    func testGroupsAfterChipFilter() {
        // 전체에서는 작업 결과가 끼어 둘로 나뉘고, `오류 분석` 칩에서는 하나로 묶인다.
        let all = [item("a1"), item("a2"), item("b", kind: "cron", title: "아침 브리핑"), item("a3")]
        XCTAssertEqual(shape(InboxGrouping.group(all)), [["a1", "a2"], ["b"], ["a3"]])
        let incident = InboxFilter.apply(all, chip: .incident, job: nil, query: "") { _ in false }
        XCTAssertEqual(shape(InboxGrouping.group(incident)), [["a1", "a2", "a3"]])
        // 칩과 탭의 개수는 항목 수 그대로다.
        XCTAssertEqual(InboxFilter.counts(all, job: nil) { _ in false }[.incident], 3)
    }

    func testGroupsAfterSearchAndSummaryIsLatestVisible() {
        let list = [item("x1", body: "IMAP 시간 초과", at: stamp(28, 14)),
                    item("y", title: "디스크 경고", body: "디스크 부족", at: stamp(28, 9)),
                    item("x2", body: "IMAP 로그인 실패", at: stamp(27, 14))]
        XCTAssertEqual(shape(InboxGrouping.group(list)), [["x1"], ["y"], ["x2"]])
        // 검색으로 가운데가 빠지면 남은 둘이 붙어 묶인다.
        let searched = InboxFilter.apply(list, chip: .all, job: nil, query: "IMAP") { _ in false }
        let entries = InboxGrouping.group(searched)
        XCTAssertEqual(shape(entries), [["x1", "x2"]])
        XCTAssertEqual(entries[0].latest.body, "IMAP 시간 초과")
        // 한 항목만 맞으면 혼자(배지 없음, 누르면 기존 상세).
        let one = InboxGrouping.group(InboxFilter.apply(list, chip: .all, job: nil, query: "디스크") { _ in false })
        XCTAssertEqual(shape(one), [["y"]])
        XCTAssertFalse(one[0].isGroup)
    }

    // MARK: 안 읽음·시각

    func testUnreadWhenAnyItemUnread() {
        let mixed = InboxGrouping.group([item("a", read: true), item("b"), item("c", read: true)])[0]
        XCTAssertTrue(mixed.hasUnread)
        let read = InboxGrouping.group([item("a", read: true), item("b", read: true)])[0]
        XCTAssertFalse(read.hasUnread)
    }

    func testTimeTexts() {
        let entry = InboxGrouping.group([item("a", at: stamp(28, 14, 3)), item("b", at: stamp(27, 9, 1)),
                                         item("c", at: stamp(20, 9, 12))])[0]
        let now = Date(serverTimestamp: stamp(28, 18))!
        XCTAssertEqual(InboxGrouping.countBadge(entry.count), "3회")
        XCTAssertEqual(InboxGrouping.rowDateLine(entry, now: now, timeZone: seoul), "오후 2:03 · 11월 20일부터")
        let yesterday = Date(serverTimestamp: stamp(29, 10))!
        XCTAssertEqual(InboxGrouping.rowDateLine(entry, now: yesterday, timeZone: seoul), "11월 28일 · 11월 20일부터")
        XCTAssertEqual(InboxGrouping.headerCount(entry.count), "3회 발생")
        XCTAssertEqual(InboxGrouping.headerRange(entry, timeZone: seoul), "11월 20일 오전 9:12 ~ 11월 28일 오후 2:03")
        XCTAssertEqual(InboxGrouping.latestLabel(entry, timeZone: seoul), "가장 최근 · 11월 28일 오후 2:03")
        XCTAssertEqual(InboxGrouping.historyTitle(entry.count), "발생 기록 · 3회")
        XCTAssertEqual(InboxGrouping.fullReportText, "보고서 전체 보기 ›")
        XCTAssertEqual(InboxGrouping.occurrenceText(entry.items[0], timeZone: seoul), "11월 28일 (토) 오후 2:03")
        XCTAssertEqual(InboxGrouping.occurrenceText(entry.items[1], timeZone: seoul), "11월 27일 (금) 오전 9:01")
    }

    func testOccurrencesShowFiveThenExpand() {
        let seven = InboxGrouping.group((1...7).map { item("i\($0)", at: stamp(28 - $0, 9)) })[0]
        XCTAssertEqual(InboxGrouping.historyPreviewCount, 5)
        XCTAssertEqual(InboxGrouping.occurrences(seven, expanded: false).map(\.id), ["i1", "i2", "i3", "i4", "i5"])
        XCTAssertEqual(InboxGrouping.hiddenCount(seven, expanded: false), 2)
        XCTAssertEqual(InboxGrouping.moreText(2), "+ 2회 더 보기")
        XCTAssertEqual(InboxGrouping.occurrences(seven, expanded: true).count, 7)
        XCTAssertEqual(InboxGrouping.hiddenCount(seven, expanded: true), 0)
        let five = InboxGrouping.group((1...5).map { item("i\($0)") })[0]
        XCTAssertEqual(InboxGrouping.hiddenCount(five, expanded: false), 0)
    }

    // MARK: 열린 상세

    func testOpenDetailFollowsNewArrivalAndStaysAfterRead() {
        let list = [item("a1"), item("a2"), item("b", kind: "cron", title: "아침 브리핑"), item("a3")]
        let opened = Set(["a1", "a2"])
        // 새 알림이 맨 위에 오면 열린 묶음에 붙는다.
        let grown = [item("a0")] + list
        let entry = InboxGrouping.entry(containing: opened, in: grown, visible: Set(grown.map(\.id)))
        XCTAssertEqual(entry?.items.map(\.id), ["a0", "a1", "a2"])
        // `안 읽음` 칩에서 열어 다 읽어도(칩에서 빠져도) 열린 상세는 그 묶음을 계속 보인다.
        let readList = [item("a1", read: true), item("a2", read: true), item("d", title: "디스크 경고")]
        let unreadOnly = Set(readList.filter { $0.readAt == nil }.map(\.id))
        XCTAssertEqual(InboxGrouping.entry(containing: opened, in: readList, visible: unreadOnly)?.items.map(\.id),
                       ["a1", "a2"])
        // 다 지워졌으면 없다.
        XCTAssertNil(InboxGrouping.entry(containing: opened, in: [item("a3")], visible: ["a3"]))
        // 연 묶음이 한 개만 남아도 그 항목을 보인다.
        XCTAssertEqual(InboxGrouping.entry(containing: opened, in: [item("a2")], visible: [])?.items.map(\.id), ["a2"])
    }

    func testIdsToMarkReadSkipsReadAndAttempted() {
        let entry = InboxGrouping.group([item("a"), item("b", read: true), item("c")])[0]
        XCTAssertEqual(InboxGrouping.idsToMarkRead(entry, attempted: []), ["a", "c"])
        XCTAssertEqual(InboxGrouping.idsToMarkRead(entry, attempted: ["a"]), ["c"])
    }

    // MARK: 삭제

    func testDeleteOnlyDeletableAndConfirmForMany() {
        let entry = InboxEntry(items: [item("a"), item("p", prompt: openPrompt("x")), item("b")])
        XCTAssertEqual(InboxGrouping.deletableIds(entry) { $0.prompt?.isOpen != true }, ["a", "b"])
        XCTAssertFalse(InboxGrouping.deleteNeedsConfirmation(1))
        XCTAssertTrue(InboxGrouping.deleteNeedsConfirmation(2))
        XCTAssertEqual(InboxSelection.deleteTitle(21), "21개 삭제")
    }

    func testGroupReadToggleAction() {
        XCTAssertEqual(InboxBatchAction.toggle(for: [item("a", read: true), item("b")]), .read)
        XCTAssertEqual(InboxBatchAction.toggle(for: [item("a", read: true), item("b", read: true)]), .unread)
    }

    // MARK: 선택 모드

    func testSelectionPicksWholeGroupAndCountsItems() {
        let list = [item("a1"), item("a2"), item("a3"), item("b", kind: "cron", title: "아침 브리핑")]
        let entries = InboxGrouping.group(list)
        var s = InboxSelection()
        s.toggle(entries[0].ids)
        XCTAssertEqual(s.count, 3)
        XCTAssertEqual(InboxSelection.title(s.count), "3개 선택")
        XCTAssertEqual(s.mark(entries[0].ids), .all)
        XCTAssertEqual(s.mark(entries[1].ids), .none)
        s.toggle(entries[1].ids)
        XCTAssertEqual(s.count, 4)
        XCTAssertTrue(s.allSelected(list))
        s.toggle(entries[0].ids)
        XCTAssertEqual(s.ids, ["b"])
        // 일부만 골랐으면(그사이 새 항목이 묶음에 붙음) 누를 때 묶음 전체를 고른다.
        s.ids = ["a1"]
        XCTAssertEqual(s.mark(entries[0].ids), .partial)
        s.toggle(entries[0].ids)
        XCTAssertEqual(s.ids, ["a1", "a2", "a3"])
        // 전체 선택은 보이는 묶음의 모든 항목이다.
        s.clear()
        s.selectAll(list)
        XCTAssertEqual(s.count, 4)
    }
}

@MainActor
final class InboxGroupStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: InboxStore!

    override func setUp() async throws {
        api = FakeAPI()
        store = InboxStore(api: api)
    }

    private func load(_ items: [InboxItem]) async {
        api.inboxItems = items
        api.inboxUnread = items.filter { $0.readAt == nil }.count
        await store.refresh()
    }

    func testLiveArrivalJoinsTopGroup() async {
        await load([item("a1"), item("a2"), item("b", kind: "cron", title: "아침 브리핑")])
        XCTAssertEqual(InboxGrouping.group(store.items).first?.count, 2)
        store.apply(.inboxCreated(item("a0")))
        let entries = InboxGrouping.group(store.items)
        XCTAssertEqual(entries.first?.items.map(\.id), ["a0", "a1", "a2"])
        XCTAssertEqual(entries.first?.id, "a0")
        XCTAssertEqual(store.unread, 4)
    }

    func testGroupToggleReadUsesBatchBothWays() async {
        await load([item("a1", read: true), item("a2"), item("a3")])
        await store.toggleRead(["a1", "a2", "a3"])
        XCTAssertEqual(api.batchCalls.map(\.action), [.read])
        XCTAssertEqual(api.batchCalls.last?.ids, ["a2", "a3"], "새로 읽는 항목만 보낸다")
        XCTAssertTrue(store.items.allSatisfy { $0.readAt != nil })
        XCTAssertEqual(store.unread, 0)
        await store.toggleRead(["a1", "a2", "a3"])
        XCTAssertEqual(api.batchCalls.last?.action, .unread)
        XCTAssertEqual(api.batchCalls.last?.ids, ["a1", "a2", "a3"])
        XCTAssertTrue(store.items.allSatisfy { $0.readAt == nil })
        XCTAssertEqual(store.unread, 3)
        XCTAssertTrue(api.markReadCalls.isEmpty)
    }

    func testMarkGroupReadOnOpenIsQuietOnFailure() async {
        await load([item("a1"), item("a2", read: true), item("a3")])
        await store.markRead(["a1", "a2", "a3"])
        XCTAssertEqual(api.batchCalls.last?.ids, ["a1", "a3"])
        XCTAssertEqual(store.unread, 0)
        // 이미 다 읽었으면 부르지 않는다.
        await store.markRead(["a1", "a2", "a3"])
        XCTAssertEqual(api.batchCalls.count, 1)
        // 실패하면 되돌리되(상세 읽음 표시처럼) 안내 띠는 띄우지 않는다.
        await load([item("b1"), item("b2")])
        api.batchError = .unreachable
        await store.markRead(["b1", "b2"])
        XCTAssertNil(store.notice)
        XCTAssertEqual(store.unread, 2)
    }

    func testGroupDeleteUsesBatchAndKeepsUndeletable() async {
        await load([item("a1"), item("p", kind: "approval", prompt: openPrompt("x")), item("a2"), item("z")])
        await store.delete(["a1", "p", "a2"])
        XCTAssertEqual(api.batchCalls.map(\.action), [.delete])
        XCTAssertEqual(api.batchCalls.last?.ids, ["a1", "a2"], "지울 수 있는 것만 보낸다")
        XCTAssertEqual(store.items.map(\.id), ["p", "z"])
        XCTAssertNil(store.notice)
        XCTAssertTrue(api.deleteInboxCalls.isEmpty)
    }

    func testGroupDeleteFailureRestoresAndWarns() async {
        await load([item("a1"), item("a2")])
        api.batchError = .unreachable
        await store.delete(["a1", "a2"])
        XCTAssertEqual(store.items.map(\.id), ["a1", "a2"])
        XCTAssertEqual(store.notice?.text, InboxStore.deleteFailedText)
    }

    func testSingleIdsKeepSinglePaths() async {
        await load([item("a"), item("b")])
        await store.toggleRead(["a"])
        XCTAssertEqual(api.markReadCalls, ["a"])
        await store.delete(["b"])
        XCTAssertEqual(api.deleteInboxCalls, ["b"])
        XCTAssertTrue(api.batchCalls.isEmpty)
    }
}

@MainActor
final class InboxRouteTests: XCTestCase {
    func testItemAndGroupRoutesAreDistinct() {
        let nav = AppNavigation(tab: .home)
        nav.openInboxItem("i_1")
        XCTAssertEqual(nav.inboxPath, [.item("i_1")])
        let route = InboxGroupRoute(ids: ["a1", "a2"], chip: .incident, job: nil, query: "")
        nav.inboxPath.append(.group(route))
        XCTAssertEqual(nav.inboxPath.last, .group(route))
        XCTAssertNotEqual(InboxRoute.item("a1"), InboxRoute.group(route))
    }

    func testRouteForEntry() {
        let entries = InboxGrouping.group([item("a1"), item("a2"), item("b", kind: "cron", title: "아침 브리핑")])
        XCTAssertEqual(InboxRoute.for(entries[0], chip: .all, job: "j", query: "q"),
                       .group(InboxGroupRoute(ids: ["a1", "a2"], chip: .all, job: "j", query: "q")))
        XCTAssertEqual(InboxRoute.for(entries[1], chip: .all, job: nil, query: ""), .item("b"))
    }
}

/// 묶음 상세의 상태(보인 항목·읽음 요청 중인 항목). 리뷰 #2·#3.
final class InboxGroupDetailModelTests: XCTestCase {
    func testKeepsShownItemsAfterTheyLeaveTheChip() throws {
        var model = InboxGroupDetailModel(ids: ["a1", "a2"])
        // `안 읽음` 칩: 새 알림 a0이 붙어 보인다.
        let arrived = [item("a0"), item("a1", read: true), item("a2", read: true)]
        let entry = model.entry(in: arrived, visible: ["a0"])
        XCTAssertEqual(entry?.ids, ["a0", "a1", "a2"])
        _ = model.beginRead(try XCTUnwrap(entry))
        // 상세가 a0을 읽어 칩에서 빠져도 묶음에 남는다.
        let read = [item("a0", read: true), item("a1", read: true), item("a2", read: true)]
        XCTAssertEqual(model.entry(in: read, visible: [])?.ids, ["a0", "a1", "a2"])
    }

    func testInFlightIdsAreNotResentAndRevertedIdsAreRetried() throws {
        var model = InboxGroupDetailModel(ids: ["a1", "a2"])
        let first = try XCTUnwrap(model.entry(in: [item("a1"), item("a2")], visible: ["a1", "a2"]))
        XCTAssertEqual(model.beginRead(first), ["a1", "a2"])
        // 요청 중에 새 알림이 붙으면 새 것만 보낸다.
        let grown = try XCTUnwrap(model.entry(in: [item("a0"), item("a1"), item("a2")], visible: ["a0", "a1", "a2"]))
        XCTAssertEqual(model.beginRead(grown), ["a0"])
        // 앞 요청이 끝났는데(실패로 되돌아가) 아직 안 읽음이면 다음 기회에 다시 보낸다.
        model.endRead(["a1", "a2"])
        XCTAssertEqual(model.beginRead(grown), ["a1", "a2"])
        // 이미 읽은 것은 보내지 않는다.
        model.endRead(["a0", "a1", "a2"])
        let done = try XCTUnwrap(model.entry(in: [item("a0", read: true), item("a1", read: true), item("a2", read: true)],
                                             visible: []))
        XCTAssertEqual(model.beginRead(done), [])
    }
}

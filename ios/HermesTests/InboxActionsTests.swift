// 구현 목적: 편지함 읽음·안 읽음·삭제(스와이프·다중 선택) 검증. 선택 규칙(순수), 동작 결정, 스토어 반영(일괄 결과·건너뜀·실패), 이벤트, API 요청 모양.
import XCTest
@testable import Hermes

private let t0 = "2026-11-14T09:00:00.000000+09:00"

private func openPrompt(_ id: String = "p_1", state: String = "open") -> Prompt {
    Prompt(id: id, kind: "approval", chatId: "c_1", state: state, answer: nil, createdAt: t0,
           resolvedAt: state == "open" ? nil : t0,
           payload: PromptPayload(command: "rm x", description: "삭제",
                                  actions: [PromptAction(label: "허용", choice: "once")], smartDenied: false))
}

private func item(_ id: String, read: Bool = false, prompt: Prompt? = nil, job: String? = nil,
                  kind: String = "cron") -> InboxItem {
    InboxItem(id: id, kind: prompt == nil ? kind : "approval", title: "t \(id)", body: "b", sourceJob: job,
              chatId: nil, createdAt: t0, readAt: read ? t0 : nil, resolvedAt: nil, prompt: prompt)
}

@MainActor
final class InboxSelectionTests: XCTestCase {
    func testToggleSelectAllKeepAndAllSelected() {
        let list = [item("a"), item("b"), item("c")]
        var s = InboxSelection()
        XCTAssertFalse(s.allSelected(list))
        XCTAssertFalse(s.allSelected([]))
        s.toggle("a")
        s.toggle("b")
        s.toggle("b")
        XCTAssertEqual(s.ids, ["a"])
        s.selectAll(list)
        XCTAssertEqual(s.count, 3)
        XCTAssertTrue(s.allSelected(list))
        // 거르기가 바뀌면 보이는 것만 남는다.
        s.keep([item("b"), item("z")])
        XCTAssertEqual(s.ids, ["b"])
        XCTAssertTrue(s.allSelected([item("b")]))
        XCTAssertEqual(s.selected(in: list).map(\.id), ["b"])
        s.clear()
        XCTAssertEqual(s.count, 0)
    }

    func testSelectedKeepsListOrder() {
        var s = InboxSelection()
        s.toggle("c")
        s.toggle("a")
        XCTAssertEqual(s.selected(in: [item("a"), item("b"), item("c")]).map(\.id), ["a", "c"])
    }

    func testReadActionsFollowSelection() {
        XCTAssertEqual(InboxSelection.readActions(for: []), [.read])
        XCTAssertEqual(InboxSelection.readActions(for: [item("a"), item("b")]), [.read])
        XCTAssertEqual(InboxSelection.readActions(for: [item("a", read: true)]), [.unread])
        XCTAssertEqual(InboxSelection.readActions(for: [item("a", read: true), item("b")]), [.read, .unread])
    }

    func testDeletableSkipsOpenPrompts() {
        let open = item("p", prompt: openPrompt())
        let closed = item("q", prompt: openPrompt("p_2", state: "answered"))
        let list = [open, closed, item("a")]
        let deletable = InboxSelection.deletable(list) { $0.prompt?.isOpen == true }
        XCTAssertEqual(deletable.map(\.id), ["q", "a"])
    }

    func testCopyAndActionMapping() {
        XCTAssertEqual(InboxSelection.title(3), "3개 선택")
        XCTAssertEqual(InboxSelection.deleteTitle(2), "2개 삭제")
        XCTAssertEqual(InboxSelection.deleteMessage, "삭제한 항목은 되돌릴 수 없음")
        XCTAssertEqual(InboxStore.skippedText(2), "확인 필요 항목 2개 제외")
        XCTAssertEqual([InboxBatchAction.read, .unread, .delete].map(\.title), ["읽음", "안 읽음", "삭제"])
        XCTAssertEqual(InboxBatchAction.toggle(for: item("a")), .read)
        XCTAssertEqual(InboxBatchAction.toggle(for: item("a", read: true)), .unread)
        XCTAssertEqual(InboxBatchAction.delete.rawValue, "delete")
    }
}

@MainActor
final class InboxStoreActionTests: XCTestCase {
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

    func testToggleReadSwitchesBothWays() async {
        await load([item("a"), item("b", read: true)])
        await store.toggleRead("a")
        XCTAssertNotNil(store.items[0].readAt)
        XCTAssertEqual(store.unread, 0)
        await store.toggleRead("b")
        XCTAssertNil(store.items[1].readAt)
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(api.markReadCalls, ["a"])
        XCTAssertEqual(api.markUnreadCalls, ["b"])
    }

    func testMarkUnreadFailureRefreshes() async {
        await load([item("a", read: true)])
        api.markUnreadError = .unreachable
        let before = api.inboxCalls
        await store.markUnread("a")
        XCTAssertEqual(api.inboxCalls, before + 1)
        XCTAssertNotNil(store.items[0].readAt)  // 서버 상태(읽음)로 돌아온다
        XCTAssertEqual(store.unread, 0)
    }

    func testSwipeDeleteRemovesAndCountsUnread() async {
        await load([item("a"), item("b", read: true)])
        await store.delete("a")
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertEqual(store.unread, 0)
        XCTAssertEqual(api.deleteInboxCalls, ["a"])
        XCTAssertNil(store.notice)  // 한 건 삭제는 안내 없음
    }

    func testDeleteRefusesOpenPromptLocally() async {
        await load([item("p", prompt: openPrompt())])
        XCTAssertFalse(store.canDelete(store.items[0]))
        await store.delete("p")
        XCTAssertEqual(store.items.map(\.id), ["p"])
        XCTAssertTrue(api.deleteInboxCalls.isEmpty)
    }

    func testDeleteConflictRestoresAndNotes() async {
        await load([item("a")])
        api.deleteInboxError = .conflict(nil)
        await store.delete("a")
        XCTAssertEqual(store.items.map(\.id), ["a"])
        XCTAssertEqual(store.notice, InboxNotice(kind: .info, text: "확인 필요 항목 1개 제외"))
    }

    func testDeleteFailureRestoresAndWarns() async {
        await load([item("a")])
        api.deleteInboxError = .unreachable
        await store.delete("a")
        XCTAssertEqual(store.items.map(\.id), ["a"])
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(store.notice, InboxNotice(kind: .error, text: "삭제 실패 · 연결 확인 필요"))
        store.clearNotice()
        XCTAssertNil(store.notice)
    }

    func testDeleteNotFoundCountsAsDeleted() async {
        await load([item("a")])
        api.deleteInboxError = .notFound
        let before = api.inboxCalls
        await store.delete("a")
        XCTAssertTrue(store.items.isEmpty)
        XCTAssertEqual(api.inboxCalls, before)
        XCTAssertNil(store.notice)
    }

    // MARK: 오프라인 되돌리기(동작과 목록 다시 받기가 모두 실패)

    func testOfflineSwipeDeleteRestoresInPlace() async {
        await load([item("a"), item("b"), item("c", read: true)])
        api.deleteInboxError = .unreachable
        api.inboxError = .unreachable
        await store.delete("b")
        XCTAssertEqual(store.items.map(\.id), ["a", "b", "c"])
        XCTAssertEqual(store.unread, 2)
        XCTAssertEqual(store.notice?.text, "삭제 실패 · 연결 확인 필요")
    }

    func testOfflineToggleReadRestoresAndWarns() async {
        await load([item("a"), item("b", read: true)])
        api.markReadError = .unreachable
        api.markUnreadError = .unreachable
        api.inboxError = .unreachable
        await store.toggleRead("a")
        XCTAssertNil(store.items[0].readAt)
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(store.notice, InboxNotice(kind: .error, text: "변경 실패 · 연결 확인 필요"))
        let seq = store.noticeSeq
        await store.toggleRead("b")
        XCTAssertEqual(store.items[1].readAt, t0)
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(store.noticeSeq, seq + 1)  // 같은 문구라도 다시 띄운다(타이머 새로)
    }

    func testOfflineMarkReadFromDetailRestoresWithoutNotice() async {
        await load([item("a")])
        api.markReadError = .unreachable
        api.inboxError = .unreachable
        let ok = await store.markRead("a")
        XCTAssertFalse(ok)
        XCTAssertNil(store.items[0].readAt)
        XCTAssertEqual(store.unread, 1)
        XCTAssertNil(store.notice)
    }

    func testOfflineBulkDeleteRestoresOrderAndCount() async {
        await load([item("a"), item("b", read: true), item("c"), item("d")])
        api.batchError = .unreachable
        api.inboxError = .unreachable
        await store.bulk(.delete, ids: ["a", "b", "d"])
        XCTAssertEqual(store.items.map(\.id), ["a", "b", "c", "d"])
        XCTAssertEqual(store.unread, 3)
        XCTAssertEqual(store.notice?.text, "삭제 실패 · 연결 확인 필요")
    }

    func testOfflineBulkReadAndUnreadRestore() async {
        await load([item("a"), item("b", read: true)])
        api.batchError = .unreachable
        api.inboxError = .unreachable
        await store.bulk(.read, ids: ["a", "b"])
        XCTAssertNil(store.items[0].readAt)
        XCTAssertEqual(store.items[1].readAt, t0)
        XCTAssertEqual(store.unread, 1)
        await store.bulk(.unread, ids: ["a", "b"])
        XCTAssertEqual(store.items[1].readAt, t0)
        XCTAssertEqual(store.unread, 1)
    }

    func testRestoreKeepsEventItemsAndOrder() async {
        await load([item("a"), item("b")])
        api.deleteInboxError = .unreachable
        api.inboxError = .unreachable
        // 이벤트로 받은 새 항목은 되돌리기 뒤에도 맨 위에 남는다.
        store.apply(.inboxCreated(item("n")))
        await store.delete("b")
        XCTAssertEqual(store.items.map(\.id), ["n", "a", "b"])
        XCTAssertEqual(store.unread, 3)
    }

    func testMidwayChunkFailureKeepsConfirmedAndRestoresRest() async {
        let many = (0..<600).map { item("i_\($0)") }
        await load(many)
        api.batchFailAfter = 1
        api.inboxError = .unreachable
        await store.bulk(.delete, ids: many.map(\.id))
        // 첫 500개는 서버가 지웠고, 나머지 100개는 되돌린다.
        XCTAssertEqual(store.items.map(\.id), (500..<600).map { "i_\($0)" })
        XCTAssertEqual(store.unread, 100)
        XCTAssertEqual(store.notice?.text, "삭제 실패 · 연결 확인 필요")
    }

    func testServerSkippedItemsComeBackInPlace() async {
        // 서버는 승인이 아직 열려 있다고 보지만, 이 기기는 닫힌 것으로 알고 있다(낡은 상태).
        await load([item("a"), item("p", prompt: openPrompt()), item("b")])
        store.apply(.promptResolved(openPrompt(state: "answered")))
        XCTAssertTrue(store.canDelete(store.items[1]))
        let r = await store.bulk(.delete, ids: ["a", "p", "b"])
        XCTAssertEqual(r?.skipped, ["p"])
        XCTAssertEqual(store.items.map(\.id), ["p"])
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(store.notice, InboxNotice(kind: .info, text: "확인 필요 항목 1개 제외"))
    }

    func testStaleRefreshDoesNotResurrectDeletedItem() async {
        await load([item("a"), item("b")])
        var release: CheckedContinuation<Void, Never>?
        api.inboxHook = { await withCheckedContinuation { release = $0 } }
        let pending = Task { await store.refresh() }
        while release == nil { await Task.yield() }
        api.inboxHook = nil
        await store.delete("a")  // 서버에서 지워짐
        release?.resume()
        await pending.value
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertEqual(store.unread, 1)
        await store.refresh()  // 그 뒤의 refresh는 그대로 반영된다
        XCTAssertEqual(store.items.map(\.id), ["b"])
    }

    func testBulkReadUsesServerTimeAndCount() async {
        await load([item("a"), item("b"), item("c", read: true)])
        let r = await store.bulk(.read, ids: ["a", "c"])
        XCTAssertEqual(r?.ids, ["a", "c"])
        XCTAssertEqual(api.batchCalls.map(\.action), [.read])
        XCTAssertEqual(store.items[0].readAt, api.batchReadAt)
        XCTAssertEqual(store.items[2].readAt, t0)  // 이미 읽은 항목은 예전 시각
        XCTAssertNil(store.items[1].readAt)
        XCTAssertEqual(store.unread, 1)
    }

    func testBulkUnread() async {
        await load([item("a", read: true), item("b", read: true)])
        await store.bulk(.unread, ids: ["a", "b"])
        XCTAssertTrue(store.items.allSatisfy { $0.readAt == nil })
        XCTAssertEqual(store.unread, 2)
    }

    func testBulkDeleteSkipsOpenPromptsAndNotes() async {
        await load([item("p", prompt: openPrompt()), item("a"), item("b", read: true)])
        let r = await store.bulk(.delete, ids: ["p", "a", "b"])
        XCTAssertEqual(api.batchCalls.first?.ids, ["p", "a", "b"])
        XCTAssertEqual(r?.skipped, ["p"])
        XCTAssertEqual(store.items.map(\.id), ["p"])
        XCTAssertEqual(store.unread, 1)
        XCTAssertEqual(store.notice, InboxNotice(kind: .info, text: "확인 필요 항목 1개 제외"))
    }

    func testBulkDeleteWithoutSkipsHasNoNotice() async {
        await load([item("a"), item("b")])
        await store.bulk(.delete, ids: ["a"])
        XCTAssertEqual(store.items.map(\.id), ["b"])
        XCTAssertNil(store.notice)
    }

    func testBulkDropsUnknownIds() async {
        await load([item("a"), item("b")])
        api.inboxItems.removeAll { $0.id == "b" }  // 다른 기기에서 지움
        let r = await store.bulk(.read, ids: ["a", "b"])
        XCTAssertEqual(r?.unknown, ["b"])
        XCTAssertEqual(store.items.map(\.id), ["a"])
        XCTAssertEqual(store.unread, 0)
    }

    func testBulkFailureRestoresAndWarns() async {
        await load([item("a"), item("b")])
        api.batchError = .unreachable
        let r = await store.bulk(.delete, ids: ["a", "b"])
        XCTAssertNil(r)
        XCTAssertEqual(store.items.map(\.id), ["a", "b"])
        XCTAssertEqual(store.unread, 2)
        XCTAssertEqual(store.notice?.text, "삭제 실패 · 연결 확인 필요")
        await store.bulk(.read, ids: ["a"])
        XCTAssertEqual(store.notice, InboxNotice(kind: .error, text: "변경 실패 · 연결 확인 필요"))
        XCTAssertNil(store.items[0].readAt)
    }

    func testBulkSplitsIntoServerSizedChunks() async {
        let many = (0..<1_001).map { item("i_\($0)") }
        await load(many)
        await store.bulk(.read, ids: many.map(\.id))
        XCTAssertEqual(api.batchCalls.map(\.ids.count), [500, 500, 1])
        XCTAssertEqual(store.unread, 0)
    }

    func testBulkEmptyDoesNothing() async {
        let r = await store.bulk(.delete, ids: [])
        XCTAssertNil(r)
        XCTAssertTrue(api.batchCalls.isEmpty)
    }

    func testEventsFromOtherClients() async {
        await load([item("a"), item("b"), item("c", read: true)])
        store.apply(.inboxRead(ids: ["a", "zz"], readAt: "r1", unread: 7))
        XCTAssertEqual(store.items[0].readAt, "r1")
        XCTAssertEqual(store.unread, 7)  // 서버의 안 읽음 수(목록 밖 항목 포함)를 그대로 쓴다
        store.apply(.inboxRead(ids: ["c"], readAt: "r2", unread: 7))
        XCTAssertEqual(store.items[2].readAt, t0)
        store.apply(.inboxUnread(ids: ["a", "c"], unread: 9))
        XCTAssertNil(store.items[0].readAt)
        XCTAssertNil(store.items[2].readAt)
        XCTAssertEqual(store.unread, 9)
        store.apply(.inboxDeleted(ids: ["a", "b"], unread: 1))
        XCTAssertEqual(store.items.map(\.id), ["c"])
        XCTAssertEqual(store.unread, 1)
        // 같은 이벤트가 다시 와도 그대로.
        store.apply(.inboxDeleted(ids: ["a"], unread: 1))
        XCTAssertEqual(store.items.map(\.id), ["c"])
    }

    func testChipCountsFollowActions() async {
        await load([item("a"), item("b"), item("p", prompt: openPrompt())])
        await store.bulk(.read, ids: ["a", "p"])
        let counts = InboxFilter.counts(store.items, job: nil, isOpen: store.isOpen)
        XCTAssertEqual(counts[.unread], 1)
        await store.bulk(.delete, ids: ["a", "b", "p"])
        let after = InboxFilter.counts(store.items, job: nil, isOpen: store.isOpen)
        XCTAssertEqual(after[.all], 1)
        XCTAssertEqual(after[.needsAction], 1)
    }

    func testDecodesInboxActionEvents() {
        XCTAssertEqual(EventStream.decode(#"{"type":"inbox.read","data":{"ids":["a"],"read_at":"r","unread":2}}"#),
                       .inboxRead(ids: ["a"], readAt: "r", unread: 2))
        XCTAssertEqual(EventStream.decode(#"{"type":"inbox.unread","data":{"ids":["a","b"],"unread":3}}"#),
                       .inboxUnread(ids: ["a", "b"], unread: 3))
        XCTAssertEqual(EventStream.decode(#"{"type":"inbox.deleted","data":{"ids":["a"],"unread":0}}"#),
                       .inboxDeleted(ids: ["a"], unread: 0))
        XCTAssertEqual(EventStream.decode(#"{"type":"inbox.deleted","data":{"ids":"a"}}"#), .unknown)
    }

    func testChatStoreForwardsInboxActionEvents() {
        let chat = ChatStore(api: api)
        var forwarded: [ServerEvent] = []
        chat.onInboxEvent = { forwarded.append($0) }
        chat.apply(.inboxDeleted(ids: ["a"], unread: 0))
        chat.apply(.inboxRead(ids: ["a"], readAt: nil, unread: 0))
        chat.apply(.inboxUnread(ids: ["a"], unread: 1))
        XCTAssertEqual(forwarded.count, 3)
    }
}

final class InboxActionsAPITests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastBody = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() {
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        try? keychain.set("", for: "token")
    }

    func testBatchPostsIdsAndActionAndDecodes() async throws {
        StubURLProtocol.handler = { _ in
            (200, Data(#"{"action":"delete","ids":["a"],"skipped":["p"],"unknown":["x"],"unread":4}"#.utf8))
        }
        let r = try await client.inboxBatch(ids: ["a", "p", "x"], action: .delete)
        XCTAssertEqual(r, InboxBatchResult(action: .delete, ids: ["a"], skipped: ["p"], unknown: ["x"], unread: 4,
                                           readAt: nil))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/inbox/batch")
        let body = try JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any]
        XCTAssertEqual(body?["ids"] as? [String], ["a", "p", "x"])
        XCTAssertEqual(body?["action"] as? String, "delete")
        StubURLProtocol.handler = { _ in
            (200, Data(#"{"action":"read","ids":["a"],"skipped":[],"unknown":[],"unread":0,"read_at":"r"}"#.utf8))
        }
        let read = try await client.inboxBatch(ids: ["a"], action: .read)
        XCTAssertEqual(read.readAt, "r")
    }

    func testDeleteItemSendsDeleteAndMaps409() async throws {
        StubURLProtocol.handler = { _ in (204, Data()) }
        try await client.deleteInboxItem(id: "i_1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/inbox/i_1")
        StubURLProtocol.handler = { _ in (409, Data(#"{"error":"prompt open"}"#.utf8)) }
        do { try await client.deleteInboxItem(id: "i_1"); XCTFail("409는 실패") }
        catch let e as APIError { XCTAssertEqual(e, .conflict(nil)) }
    }

    func testMarkUnreadPosts() async throws {
        let json = #"{"id":"i_1","kind":"cron","title":"t","body":"b","created_at":"t","read_at":null}"#
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let item = try await client.markInboxUnread(id: "i_1")
        XCTAssertNil(item.readAt)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/inbox/i_1/unread")
    }
}

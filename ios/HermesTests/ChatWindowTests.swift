import XCTest
@testable import Hermes

/// 창 자르기 경계(ChatWindowTrim)와 창 상태(ChatWindow) 갱신 규칙.
final class ChatWindowTests: XCTestCase {
    /// 작은 창: 10개 넘으면 6개쯤으로, 앵커 앞뒤 2개는 지킨다.
    private let small = ChatWindowPolicy(max: 10, keep: 6, page: 3, protect: 2)

    private func stamp(_ seconds: Int) -> String {
        String(format: "2026-11-26T09:%02d:%02d.000000+09:00", seconds / 60, seconds % 60)
    }

    private func row(_ id: String, _ role: Role = .assistant, at seconds: Int) -> ChatMessage {
        ChatMessage(id: id, chatId: "c_1", role: role, content: id, status: .final,
                    createdAt: stamp(seconds), updatedAt: stamp(seconds), clientMsgId: nil)
    }

    /// 턴 n개: 질문(q) · 도구(t) · 답(a), 행마다 다른 시각.
    private func turns(_ n: Int) -> [ChatMessage] {
        (0..<n).flatMap { i in
            [row("q\(i)", .user, at: i * 3), row("t\(i)", .tool, at: i * 3 + 1), row("a\(i)", at: i * 3 + 2)]
        }
    }

    private func local(_ id: String) -> ChatMessage {
        ChatMessage(id: id, chatId: "c_1", role: .user, content: id, status: .failed,
                    createdAt: "", updatedAt: "", clientMsgId: id)
    }

    /// 남는 행: 위 dropTop개와, 맨 끝 내 로컬·대기 행 바로 앞의 확인된 행 dropBottom개를 뺀다(내 행은 늘 남는다).
    private func kept(_ list: [ChatMessage], _ cut: (dropTop: Int, dropBottom: Int)) -> [ChatMessage] {
        let mine = list.reversed().prefix { $0.isLocal || $0.isQueued }.count
        let end = list.count - mine
        return Array(list[cut.dropTop..<(end - cut.dropBottom)]) + Array(list[end...])
    }

    // MARK: - 자르는 경계

    func testUnderMaxCutsNothing() {
        let list = turns(3) // 9개
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertEqual(cut.dropTop, 0)
        XCTAssertEqual(cut.dropBottom, 0)
    }

    func testFollowingCutsTopRightBeforeAQuestion() {
        let list = turns(6) // 18개, 따라가는 중(앵커 = 마지막 행)
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertEqual(cut.dropBottom, 0)
        // 12개를 버리면 6개가 남고, 그 자리(q4 앞)가 질문 앞이다.
        XCTAssertEqual(cut.dropTop, 12)
        XCTAssertEqual(kept(list, cut).first?.id, "q4")
    }

    func testCutPrefersQuestionOverNearerCreatedAtChange() {
        // 질문이 5행마다(긴 도구 턴): 버릴 목표(14 - 6 = 8)는 created_at 변경점이지만 질문 앞이 아니다.
        // 그 범위(4…11) 안의 질문 앞 5·10 중 목표에 가까운 10에서 자른다.
        let list = (0..<14).map { i in row("r\(i)", i % 5 == 0 ? .user : .tool, at: i) }
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertEqual(kept(list, cut).first?.role, .user)
        XCTAssertEqual(cut.dropTop, 10)
    }

    func testFollowingNeverCutsBottomEvenWithAnchorNearTop() {
        let list = turns(6)
        let cut = ChatWindowTrim.cut(list, keepingAround: "q0", policy: small, following: true)
        XCTAssertEqual(cut.dropBottom, 0)
    }

    func testGroupWithoutQuestionsCutsWhereCreatedAtChangesNotInsideSiblings() {
        // 그룹 대화: 질문 없이 멤버 답이 같은 created_at 셋씩 묶여 온다(형제 행).
        let list = (0..<18).map { i in row("g\(i)", at: i / 3) }
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertGreaterThan(cut.dropTop, 0)
        XCTAssertEqual(cut.dropTop % 3, 0, "같은 created_at 형제 사이를 잘랐다")
        let rest = kept(list, cut)
        XCTAssertNotEqual(rest.first?.createdAt, list[cut.dropTop - 1].createdAt)
    }

    func testOneHugeSiblingGroupIsNeverSplit() {
        // 한 묶음(같은 created_at)이 전부라 자를 곳이 없다.
        let list = (0..<14).map { i in row("g\(i)", at: 0) }
        let cut = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertEqual(cut.dropTop, 0)
        XCTAssertEqual(cut.dropBottom, 0)
    }

    func testAnchorNearTopCutsBottomBeforeAQuestion() {
        let list = turns(6)
        let cut = ChatWindowTrim.cut(list, keepingAround: "t0", policy: small, following: false)
        XCTAssertEqual(cut.dropTop, 0)
        XCTAssertGreaterThan(cut.dropBottom, 0)
        // 아래를 자를 때도 질문 바로 앞에서 끊는다: 버린 첫 행이 질문.
        XCTAssertEqual(list[list.count - cut.dropBottom].role, .user)
        XCTAssertEqual(kept(list, cut).count, 6)
    }

    /// 방금 뒤 페이지를 받았으면 앵커가 위쪽 절반이어도 받은 페이지(아래)는 자르지 않고 위를 자른다.
    func testFetchedNewerCutsTopEvenWhenAnchorIsInTheUpperHalf() {
        let policy = ChatWindowPolicy(max: 60, keep: 40, page: 20, protect: 5)
        let list = turns(21) // 63개
        let anchor = list[21].id // 위쪽 절반: 먼 쪽 규칙이면 아래(받은 페이지)를 자른다
        XCTAssertGreaterThan(ChatWindowTrim.cut(list, keepingAround: anchor, policy: policy, following: false).dropBottom, 0)
        let cut = ChatWindowTrim.cut(list, keepingAround: anchor, policy: policy, following: false, fetched: .newer)
        XCTAssertEqual(cut.dropBottom, 0)
        XCTAssertGreaterThanOrEqual(cut.dropTop, 3)
        XCTAssertLessThanOrEqual(cut.dropTop, 16, "앵커 앞 보호 5행은 남긴다")
        XCTAssertEqual(list[cut.dropTop].role, .user, "질문 앞에서 끊는다")
    }

    /// 방금 앞 페이지를 받았으면 앵커가 아래쪽 절반이어도 받은 페이지(위)는 자르지 않고 아래를 자른다.
    func testFetchedOlderCutsBottomEvenWhenAnchorIsInTheLowerHalf() {
        let policy = ChatWindowPolicy(max: 60, keep: 40, page: 20, protect: 5)
        let list = turns(21) // 63개
        let anchor = list[36].id // 아래쪽 절반: 먼 쪽 규칙이면 위(받은 페이지)를 자른다
        XCTAssertGreaterThan(ChatWindowTrim.cut(list, keepingAround: anchor, policy: policy, following: false).dropTop, 0)
        let cut = ChatWindowTrim.cut(list, keepingAround: anchor, policy: policy, following: false, fetched: .older)
        XCTAssertEqual(cut.dropTop, 0)
        XCTAssertGreaterThanOrEqual(cut.dropBottom, 3)
        XCTAssertGreaterThanOrEqual(kept(list, cut).count, 36 + 5 + 1, "앵커 뒤 보호 5행은 남긴다")
    }

    /// 받은 쪽의 반대쪽을 보호 범위에 들어가지 않고는 자를 수 없으면 자르지 않는다(max를 잠깐 넘긴다):
    /// 보호를 줄이지도, 방금 받은 페이지를 버리지도 않는다.
    func testFetchedSkipsTheTrimWhenTheOtherSideIsProtected() {
        let policy = ChatWindowPolicy(max: 60, keep: 40, page: 20, protect: 20)
        let list = turns(21)
        let newer = ChatWindowTrim.cut(list, keepingAround: list[18].id, policy: policy, following: false, fetched: .newer)
        XCTAssertEqual(newer.dropTop, 0)
        XCTAssertEqual(newer.dropBottom, 0)
        let older = ChatWindowTrim.cut(list, keepingAround: list[44].id, policy: policy, following: false, fetched: .older)
        XCTAssertEqual(older.dropTop, 0)
        XCTAssertEqual(older.dropBottom, 0)
    }

    func testProtectKeepsRowsAroundAnchor() {
        // 앵커 q3(인덱스 9) 앞 protect(5)개는 남긴다: 9 - 5 = 4행보다 많이 버리지 않는다.
        let policy = ChatWindowPolicy(max: 10, keep: 4, page: 3, protect: 5)
        let list = turns(5) // 15개, q3은 인덱스 9
        let cut = ChatWindowTrim.cut(list, keepingAround: "q3", policy: policy, following: false)
        XCTAssertEqual(cut.dropBottom, 0)
        XCTAssertLessThanOrEqual(cut.dropTop, 4)
        XCTAssertEqual(cut.dropTop, 3) // 4 안에서 가장 가까운 질문 앞(q1)
        let rest = kept(list, cut)
        let anchor = rest.firstIndex { $0.id == "q3" }!
        XCTAssertGreaterThanOrEqual(anchor, policy.protect)
    }

    func testStandardProtectIsSixtyRows() {
        XCTAssertEqual(ChatWindowPolicy.standard.max, 300)
        XCTAssertEqual(ChatWindowPolicy.standard.keep, 200)
        XCTAssertEqual(ChatWindowPolicy.standard.page, 50)
        XCTAssertEqual(ChatWindowPolicy.standard.protect, 60)
        // 400행, 앵커 인덱스 100, 따라가지 않음: 위는 40행 넘게 못 버린다 → 먼 쪽(아래)을 자른다.
        let list = (0..<400).map { i in row("r\(i)", i % 4 == 0 ? .user : .tool, at: i) }
        let cut = ChatWindowTrim.cut(list, keepingAround: "r100", policy: .standard, following: false)
        XCTAssertEqual(cut.dropTop, 0)
        XCTAssertEqual(list.count - cut.dropBottom, 200)
        // 앵커 뒤 60행은 남는다.
        let near = ChatWindowTrim.cut(list, keepingAround: "r380", policy: .standard, following: false)
        XCTAssertEqual(near.dropBottom, 0)
        XCTAssertLessThanOrEqual(near.dropTop, 380 - 60)
    }

    func testLocalAndQueuedRowsAreNeverCut() {
        var queued = row("qq", .user, at: 100)
        queued.dispatchState = "queued"
        let list = turns(6) + [queued, local("l1")]
        // 앵커가 위라 먼 쪽(아래)을 자르지만, 맨 끝의 내 대기·로컬 메시지는 남긴다.
        let cut = ChatWindowTrim.cut(list, keepingAround: "q0", policy: small, following: false)
        let rest = kept(list, cut)
        XCTAssertEqual(ChatWindowTrim.kept(list, cut: cut).map(\.id), rest.map(\.id))
        XCTAssertTrue(rest.contains { $0.id == "qq" })
        XCTAssertTrue(rest.contains { $0.id == "l1" })
        // 따라가는 중(위 자르기)에도 남는다.
        let top = ChatWindowTrim.cut(list, keepingAround: nil, policy: small, following: true)
        XCTAssertGreaterThan(top.dropTop, 0)
        XCTAssertTrue(kept(list, top).suffix(2).map(\.id) == ["qq", "l1"])
    }

    /// 끝에 실패·대기 메시지가 있어도 그 위의 확인된 행은 아래에서 자른다(최종 검토 M3): 그 메시지를 다시 보내거나
    /// 지우기 전까지 위로 올라갈수록 창이 끝없이 커지지 않게. 내 메시지는 남고, 자른 자리는 질문 앞이다.
    func testBottomCutSkipsOverMyPendingRowsAtTheEnd() {
        var queued = row("qq", .user, at: 100)
        queued.dispatchState = "queued"
        let list = turns(6) + [queued, local("l1")]  // 20개(확인된 행 18 + 내 행 2)
        for fetched in [nil, ChatWindowEdge.older] {
            let cut = ChatWindowTrim.cut(list, keepingAround: "q0", policy: small, following: false, fetched: fetched)
            XCTAssertEqual(cut.dropTop, 0)
            XCTAssertGreaterThan(cut.dropBottom, 0, "fetched=\(String(describing: fetched))")
            let rest = ChatWindowTrim.kept(list, cut: cut)
            XCTAssertEqual(rest.suffix(2).map(\.id), ["qq", "l1"], "내 대기·로컬 메시지는 끝에 남는다")
            XCTAssertLessThanOrEqual(rest.count, small.max)
            XCTAssertEqual(list[18 - cut.dropBottom].role, .user, "버린 첫 행이 질문(질문 앞에서 끊는다)")
            XCTAssertTrue(rest.contains { $0.id == "q0" }, "앵커는 남는다")
        }
    }

    // MARK: - 창 상태

    private func page(_ rows: [ChatMessage], older: Bool?, newer: Bool?) -> MessagesPage {
        MessagesPage(messages: rows, hasOlder: older, hasNewer: newer)
    }

    func testWindowFromLatestPage() {
        let rows = turns(2)
        let w = ChatWindow(page: page(rows, older: true, newer: false), pageSize: 50)
        XCTAssertTrue(w.windowed)
        XCTAssertEqual(w.floor, rows.first?.createdAt)
        XCTAssertNil(w.ceiling, "최신까지 붙은 창은 ceiling이 없다")
        XCTAssertTrue(w.hasOlder)
        XCTAssertFalse(w.hasNewer)
    }

    func testWindowFromMiddlePageHasCeiling() {
        let rows = turns(2)
        let w = ChatWindow(page: page(rows, older: true, newer: true), pageSize: 50)
        XCTAssertEqual(w.ceiling, rows.last?.createdAt)
        XCTAssertTrue(w.hasNewer)
    }

    func testOldServerWindowUsesPageCountRule() {
        let full = ChatWindow(page: page(turns(2), older: nil, newer: nil), pageSize: 6)
        XCTAssertFalse(full.windowed)
        XCTAssertTrue(full.hasOlder)
        XCTAssertFalse(full.hasNewer)
        let short = ChatWindow(page: page(turns(1), older: nil, newer: nil), pageSize: 6)
        XCTAssertFalse(short.hasOlder)
    }

    func testExtendOlderMovesFloor() {
        let rows = turns(4)
        var w = ChatWindow(page: page(Array(rows[6...]), older: true, newer: false), pageSize: 50)
        w.extendOlder(with: page(Array(rows[3..<6]), older: true, newer: true), pageSize: 50)
        XCTAssertEqual(w.floor, rows[3].createdAt)
        XCTAssertTrue(w.hasOlder)
        w.extendOlder(with: page(Array(rows[..<3]), older: false, newer: true), pageSize: 50)
        XCTAssertEqual(w.floor, rows[0].createdAt)
        XCTAssertFalse(w.hasOlder)
        XCTAssertNil(w.ceiling, "위로 늘려도 아래 끝은 그대로")
    }

    func testExtendNewerAttachesWhenNoMoreNewer() {
        let rows = turns(4)
        var w = ChatWindow(page: page(Array(rows[..<3]), older: false, newer: true), pageSize: 50)
        w.extendNewer(with: page(Array(rows[3..<6]), older: true, newer: true))
        XCTAssertEqual(w.ceiling, rows[5].createdAt)
        XCTAssertTrue(w.hasNewer)
        w.extendNewer(with: page(Array(rows[6...]), older: true, newer: false))
        XCTAssertNil(w.ceiling)
        XCTAssertFalse(w.hasNewer)
    }

    func testTrimmedTopAndBottomSetEdges() {
        let rows = turns(4)
        var w = ChatWindow(page: page(rows, older: false, newer: false), pageSize: 50)
        w.trimmed(to: Array(rows[3...]), top: true, bottom: false)
        XCTAssertEqual(w.floor, rows[3].createdAt)
        XCTAssertTrue(w.hasOlder)
        XCTAssertNil(w.ceiling)
        w.trimmed(to: Array(rows[3..<9]), top: false, bottom: true)
        XCTAssertEqual(w.ceiling, rows[8].createdAt)
        XCTAssertTrue(w.hasNewer)
    }

    func testAdmitsFiltersOutsideWindowOnlyForNewRows() {
        let rows = turns(4)
        let w = ChatWindow(page: page(Array(rows[3..<9]), older: true, newer: true), pageSize: 50)
        // floor 앞의 처음 보는 행은 버리고(나중에 before로 받는다), ceiling 뒤의 처음 보는 행도 버린다.
        XCTAssertFalse(w.admits(rows[0], known: false))
        XCTAssertFalse(w.admits(rows[11], known: false))
        // 창 안의 처음 보는 행, 이미 있는 행의 갱신은 받는다.
        XCTAssertTrue(w.admits(rows[5], known: false))
        XCTAssertTrue(w.admits(rows[11], known: true))
        // 끝까지 붙어 있으면(hasOlder/hasNewer 아님) 거르지 않는다.
        let open = ChatWindow(page: page(Array(rows[3..<9]), older: false, newer: false), pageSize: 50)
        XCTAssertTrue(open.admits(rows[0], known: false))
        XCTAssertTrue(open.admits(rows[11], known: false))
        // 구 서버 창은 거르지 않는다(지금처럼 동작).
        let old = ChatWindow(page: page(Array(rows[3..<9]), older: nil, newer: nil), pageSize: 6)
        XCTAssertTrue(old.admits(rows[0], known: false))
    }

    // MARK: - 정책

    func testPolicyFromEnvironment() {
        #if DEBUG
        let p = ChatWindowPolicy.fromEnvironment(["HERMES_UITEST_WINDOW": "60,40,20"])
        XCTAssertEqual(p.max, 60)
        XCTAssertEqual(p.keep, 40)
        XCTAssertEqual(p.page, 20)
        // 작은 창에선 protect가 keep의 절반을 넘지 않는다(넘으면 자를 수 없다).
        XCTAssertEqual(p.protect, 20)
        #endif
        XCTAssertEqual(ChatWindowPolicy.fromEnvironment([:]), .standard)
        XCTAssertEqual(ChatWindowPolicy.fromEnvironment(["HERMES_UITEST_WINDOW": "abc"]), .standard)
        XCTAssertEqual(ChatWindowPolicy.fromEnvironment(["HERMES_UITEST_WINDOW": "40,60,20"]), .standard)
    }
}

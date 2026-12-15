// 구현 목적: 목록 셀(ChatHostingCell + UIHostingConfiguration) 안에서 모든 행 종류가 ChatRowEnvironment만으로 그려지는지(설계 위험 R1,
// Review Focus 3). 호스팅 셀은 ChatView 환경을 물려받지 않아 `@Environment(InboxStore.self)` 같은 읽기가 빠지면 그 자리에서 멈춘다.
// 각 행을 창에 붙인 셀에 그려 배치·실측하고, 높이가 0보다 큰지 본다(멈추면 테스트 프로세스가 죽는다).
import SwiftUI
import UIKit
import XCTest
@testable import Hermes

@MainActor
final class ChatRowSmokeTests: XCTestCase {
    private var window: UIWindow!
    private var environment: ChatRowEnvironment!
    private var inbox: InboxStore!
    private var memory: ChatRowMemory!
    private let t0 = "2026-11-26T09:00:00.000000+09:00"

    override func setUp() {
        super.setUp()
        let api = FakeAPI()
        let store = ChatStore(api: api)
        inbox = InboxStore(api: api)
        let suite = "row-smoke-\(UUID().uuidString)"
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        let speech = SpeechReader(synthesizer: QuietSynth())
        let calls = VoiceCallController(store: store, settings: settings, speech: speech)
        let terminal = TerminalPresenter(makeConnection: {
            TerminalConnection(settings: TerminalSettings(defaults: UserDefaults(suiteName: suite)!,
                                                          serverURL: URL(string: "http://example.test")!))
        })
        memory = ChatRowMemory()
        environment = ChatRowEnvironment(store: store, inbox: inbox, navigation: AppNavigation(), terminal: terminal,
                                         speech: speech, calls: calls, memory: memory, openURL: OpenURLAction { _ in .handled })
        let scene = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first!
        window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.makeKeyAndVisible()
    }

    override func tearDown() {
        window.isHidden = true
        window = nil
        super.tearDown()
    }

    private final class QuietSynth: SpeechSynthesizing {
        var voiceLanguages: [String] = ["ko-KR"]
        func speak(_ text: String, language: String?, rate: Float,
                   onRange: @escaping (NSRange) -> Void, onFinish: @escaping () -> Void) {}
        func pause() {}
        func resume() {}
        func stop() {}
    }

    private func message(_ id: String, _ role: Role, _ content: String, promptId: String? = nil,
                         configure: (inout ChatMessage) -> Void = { _ in }) -> ChatMessage {
        var m = ChatMessage(id: id, chatId: "c_1", role: role, content: content, status: .final,
                            createdAt: t0, updatedAt: t0, clientMsgId: nil)
        m.promptId = promptId
        configure(&m)
        return m
    }

    private func prompt(_ id: String, kind: String, payload: PromptPayload) -> Prompt {
        Prompt(id: id, kind: kind, chatId: "c_1", state: "open", answer: nil, createdAt: t0, resolvedAt: nil, payload: payload)
    }

    /// 셀에 그려 창에서 배치하고 실측 높이를 돌려준다.
    @discardableResult
    private func render(_ model: ChatRowModel, y: CGFloat = 0, file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        let cell = ChatHostingCell(frame: CGRect(x: 0, y: y, width: 390, height: 44))
        cell.host(AnyView(ChatRowView(model: model, actions: ChatRowActions())), environment: environment, id: model.id)
        window.addSubview(cell)
        defer { cell.removeFromSuperview() }
        cell.layoutIfNeeded()
        let attributes = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: 0, section: 0))
        attributes.frame = cell.frame
        let height = cell.preferredLayoutAttributesFitting(attributes).frame.height
        XCTAssertGreaterThan(height, 0, "\(model.id) 높이", file: file, line: line)
        return height
    }

    private func row(_ m: ChatMessage, context: ChatRowContext = ChatRowContext(), hideReasoning: Bool = false) -> ChatRowModel {
        ChatRowModel(id: m.id, content: .message(m, hideReasoning: hideReasoning), context: context)
    }

    func testMessageRowsRender() {
        render(row(message("u", .user, "질문")))
        var queued = message("uq", .user, "대기") { $0.dispatchState = "queued" }
        render(row(queued))
        queued = message("uf", .user, "실패") { $0.status = .failed }
        render(row(queued))
        render(row(message("uv", .user, "음성") { $0.via = ChatMessage.voiceVia }))
        render(row(message("a", .assistant, "**답**과 [링크](https://example.com)\n\n- 하나\n- 둘") {
            $0.reasoning = "생각"
            $0.reasoningMs = 1200
        }))
        render(row(message("as", .assistant, "흘러오는 답") { $0.status = .streaming }))
        render(row(message("s", .system, "멈춤")))
        render(row(message("r", .system, "\(InboxReport.prefix)리포트 제목\n\n본문 **굵게**")))
        render(row(message("lt", .tool, "옛 도구 줄")))
    }

    func testToolCardRenders() {
        render(row(message("t", .tool, "") {
            $0.tool = ToolCall(name: "terminal", status: "ok")
        }))
    }

    /// 도구 묶음 칸: 도는 중 알약·요약 줄, 줄을 누르면(runKey) 목록, 목록 한 줄을 누르면(toolKey) 카드. 입력 중 `생각 중` 칸.
    func testToolRunRowsRenderLiveSettledAndExpanded() {
        let ok = message("t1", .tool, "") { $0.tool = ToolCall(name: "read_file", summary: "read_file a/config.yaml", status: "ok", durationMs: 200) }
        let failed = message("t2", .tool, "") {
            $0.tool = ToolCall(name: "terminal", args: #"{"command": "ls"}"#, status: "failed", result: "{\"output\": \"denied\"}")
        }
        let legacy = message("lt", .tool, "옛 도구 줄")
        let running = message("t3", .tool, "") { $0.tool = ToolCall(name: "web_search", summary: "web_search hermes", status: "running") }
        render(ChatRowModel(id: "tools:t1", content: .tools(ToolRun(id: "t1", messages: [ok, running], live: true))))
        let settled = ChatRowModel(id: "tools:t1", content: .tools(ToolRun(id: "t1", messages: [ok, failed, legacy])))
        let line = render(settled)
        memory.toggle(ChatRowMemory.runKey("t1"))
        let list = render(settled)
        XCTAssertGreaterThan(list, line + 100, "펼치면 도구 목록 세 줄")
        memory.toggle(ChatRowMemory.toolKey("t2"))
        XCTAssertGreaterThan(render(settled), list + 30, "목록 한 줄을 누르면 그 자리에 카드")
        render(ChatRowModel(id: ChatRowModel.typingId, content: .typing))
        let group = ChatRowContext(isGroup: true, groupNames: ["coder": "코더"])
        render(ChatRowModel(id: "tools:t1", content: .tools(ToolRun(id: "t1", messages: [ok], author: "coder")), context: group))
    }

    func testTurnActivityGroupRendersExpandedAndFolded() {
        let tool = message("t1", .tool, "") { $0.tool = ToolCall(name: "terminal", status: "ok") }
        let middle = message("a0", .assistant, "중간 답")
        let activity = TurnActivity(id: "t1", finalId: "a1", messages: [tool, middle], reasoning: "생각", reasoningMs: 900,
                                    toolCount: 1, failedCount: 0, elapsedMs: 4000)
        let folded = ChatRowModel(id: "activity:t1", content: .activity(activity))
        let low = render(folded)
        var open = folded
        open.expanded = true
        XCTAssertGreaterThan(render(open), low, "펼치면 안의 카드까지 그려 더 높다")
    }

    func testPromptAndGroupCardsRenderWithInboxFromTheRowEnvironment() {
        inbox.apply(.promptCreated(prompt("p_ok", kind: "approval",
                                          payload: PromptPayload(command: "rm -rf x", description: "삭제",
                                                                 actions: [PromptAction(label: "허용", choice: "once")],
                                                                 smartDenied: false))))
        inbox.apply(.promptCreated(prompt("p_plan", kind: "group_plan", payload: PromptPayload(requestId: "rq_1", note: "계획"))))
        let group = ChatRowContext(isGroup: true, groupNames: ["coder": "코더"])
        render(row(message("pc", .assistant, "승인 요청", promptId: "p_ok")))
        render(row(message("pl", .assistant, "계획", promptId: "p_plan"), context: group))
        render(row(message("wl", .system, "코더 승인 대기", promptId: "p_ok"), context: group))
        render(row(message("ga", .assistant, "멤버 답") { $0.authorProfile = "coder" }, context: group))
    }

    // MARK: - 그룹 제안(M16b): 일반 대화의 제안 카드와 `그룹으로 이어감` 줄

    private func proposal(state: String = "open", brief: String = "배포 지연 봐 줘") -> Prompt {
        prompt("p_g", kind: "group_proposal",
               payload: PromptPayload(title: "배포 점검", facilitator: "default", members: ["dev", "ops"], planConfirm: true,
                                      brief: brief))
    }

    /// 제안 카드는 일반 대화(isGroup false)에 달린 prompt 행이다: 셀 환경(InboxStore·AppNavigation·ChatStore)만으로 그려진다.
    /// 닫히면(만들어짐) 같은 셀에서 상태 줄로 바뀐다.
    func testGroupProposalCardRendersInACell() {
        inbox.apply(.promptCreated(proposal()))
        let card = row(message("gp", .assistant, "그룹을 제안했어요", promptId: "p_g"))
        let open = render(card)
        XCTAssertGreaterThan(open, 150, "제목·구성·요청·버튼 셋")
        var answered = proposal()
        answered.state = "answered"
        answered.answer = "create"
        inbox.apply(.promptResolved(answered))
        XCTAssertLessThan(render(card), open, "닫힌 카드는 버튼 대신 상태 줄")
    }

    /// 넘길 요청의 펼침도 화면(ChatRowMemory)이 prompt id로 든다: 새 셀에 다시 그려도 펼친 그대로다.
    func testGroupProposalBriefExpansionSurvivesRedrawing() {
        inbox.apply(.promptCreated(proposal(brief: String(repeating: "배포가 늦어지는 까닭을 같이 봐 줘. ", count: 12))))
        let card = row(message("gp", .assistant, "그룹을 제안했어요", promptId: "p_g"))
        let folded = render(card)
        memory.toggle(ChatRowMemory.briefKey("p_g"))
        XCTAssertGreaterThan(render(card), folded + 20, "새 셀에서도 펼친 요청")
    }

    /// `그룹으로 이어감` 줄(link_chat_id가 있는 시스템 줄)은 셀 안에서 누를 수 있는 버튼 줄(높이 36 이상)로 그려진다.
    /// 링크가 없는 같은 글의 시스템 줄은 그냥 알림 줄이다. 누르면 행 동작 openLink → navigation.openChat(UI 확인은 보고서).
    func testLinkLineRendersAsATappableRow() {
        let link = render(row(message("ll", .system, GroupProposalText.linkLine) { $0.linkChatId = "g_9" }))
        let plain = render(row(message("pl", .system, GroupProposalText.linkLine)))
        XCTAssertGreaterThanOrEqual(link, 36, "누를 수 있는 높이")
        XCTAssertGreaterThan(link, plain, "링크 줄은 버튼 줄")
    }

    func testSpecialRowsRender() {
        render(ChatRowModel(id: ChatRowModel.loadOlderId, content: .loadOlder(loading: false)))
        render(ChatRowModel(id: ChatRowModel.loadOlderId, content: .loadOlder(loading: true)))
        render(ChatRowModel(id: ChatRowModel.loadNewerId, content: .loadNewer(loading: false)))
        render(ChatRowModel(id: ChatRowModel.loadNewerId, content: .loadNewer(loading: true)))
        render(ChatRowModel(id: ChatRowModel.typingId, content: .typing))
    }

    /// 실측 높이는 셀이 화면 어디에 있든 같다: 상태 막대·홈 표시(안전 영역) 밑에 걸친 셀이 그만큼 더 크게 재어지면
    /// 같은 행의 높이가 스크롤 자리에 따라 달라져, 앞 페이지가 붙을 때 보던 행이 밀린다.
    func testMeasuredHeightIgnoresSafeAreaOverlap() {
        XCTAssertGreaterThan(window.safeAreaInsets.top, 0, "창 위쪽에 안전 영역이 있어야 겹침을 볼 수 있다")
        let question = row(message("u", .user, "질문"))
        let answer = row(message("a", .assistant, "답"))
        let middle = window.bounds.midY
        XCTAssertEqual(render(question, y: 0), render(question, y: middle), "상태 막대 밑의 질문")
        XCTAssertEqual(render(answer, y: 10), render(answer, y: middle), "상태 막대 밑의 답")
        XCTAssertEqual(render(answer, y: window.bounds.maxY - 20), render(answer, y: middle), "홈 표시에 걸친 답")
    }

    /// `이전·이후 메시지 더 보기` 칸은 받는 중(진행 표시)이든 아니든 짐작 높이 그대로 44pt다: 맨 위에서 높이가 바뀌면
    /// 오프셋이 받아낼 자리가 없어 보던 행이 밀린다.
    func testLoadRowsKeepOneHeightWhileLoading() {
        for loading in [false, true] {
            let older = ChatRowModel(id: ChatRowModel.loadOlderId, content: .loadOlder(loading: loading))
            let newer = ChatRowModel(id: ChatRowModel.loadNewerId, content: .loadNewer(loading: loading))
            XCTAssertEqual(render(older, y: 300), older.estimatedHeight, "이전(loading=\(loading))")
            XCTAssertEqual(render(newer, y: 300), newer.estimatedHeight, "이후(loading=\(loading))")
        }
    }

    // MARK: - 셀을 다시 써도 남는 카드 상태(최종 검토 I2)

    /// UICollectionView는 화면을 벗어난 셀을 다른 행에 다시 쓴다: 돌아온 행은 새 셀(새 SwiftUI 상태)에 그려진다.
    /// 도구 카드·생각 과정의 펼침은 화면이 든 ChatRowMemory에 남아, 처음 보는 셀에 다시 그려도(칸 값을 다시 만들어도) 펼친 그대로다.
    func testExpandedCardsSurviveRedrawingInAFreshCell() {
        let tool = row(message("t", .tool, "") {
            $0.tool = ToolCall(name: "terminal", args: #"{"command": "ls -la /mnt/share"}"#, status: "ok", result: "total 0")
        })
        let folded = render(tool)
        memory.toggle(ChatRowMemory.toolKey("t"))
        XCTAssertTrue(memory.isExpanded(ChatRowMemory.toolKey("t")))
        XCTAssertGreaterThan(render(tool), folded + 20, "새 셀에서도 펼친 도구 카드")

        let answer = row(message("a", .assistant, "답") { $0.reasoning = String(repeating: "생각을 길게 적는다. ", count: 20) })
        let closed = render(answer)
        memory.toggle(ChatRowMemory.reasoningKey("a"))
        XCTAssertGreaterThan(render(answer), closed + 20, "새 셀에서도 펼친 생각 과정")
        // 칸 값을 다시 만들어도(스트리밍 갱신·창 교체) 같다: 상태는 칸 값이 아니라 화면에 있다.
        let rebuilt = row(message("a", .assistant, "답") { $0.reasoning = String(repeating: "생각을 길게 적는다. ", count: 20) })
        XCTAssertGreaterThan(render(rebuilt), closed + 20)

        memory.toggle(ChatRowMemory.toolKey("t"))
        XCTAssertEqual(render(tool), folded, accuracy: 1, "다시 접으면 접힌 높이")
    }

    /// 묶음 안 생각 과정(최종 답변의 생각 과정이라 최종 답변 id)도 같다.
    func testExpandedReasoningInsideAGroupSurvivesRedrawing() {
        let tool = message("t1", .tool, "") { $0.tool = ToolCall(name: "terminal", status: "ok") }
        let activity = TurnActivity(id: "t1", finalId: "a1", messages: [tool], reasoning: String(repeating: "묶음 생각. ", count: 30),
                                    reasoningMs: 900, toolCount: 1, failedCount: 0, elapsedMs: 4000)
        var open = ChatRowModel(id: "activity:t1", content: .activity(activity))
        open.expanded = true
        let closed = render(open)
        memory.toggle(ChatRowMemory.reasoningKey("a1"))
        XCTAssertGreaterThan(render(open), closed + 20)
    }

    /// 묶음 id는 첫 묶인 메시지 id라 중간 답일 수 있다: 그 답의 생각 과정을 펼쳐도 묶음의 생각 과정(최종 답변의 것)은
    /// 펼쳐지지 않는다(펼침 키가 겹치지 않는다).
    func testGroupReasoningKeyDoesNotCollideWithTheFirstGroupedAnswer() {
        let middle = message("a0", .assistant, "중간 답")
        let activity = TurnActivity(id: "a0", finalId: "a1", messages: [middle],
                                    reasoning: String(repeating: "최종 답의 생각. ", count: 30),
                                    reasoningMs: 900, toolCount: 0, failedCount: 0, elapsedMs: 4000)
        var open = ChatRowModel(id: "activity:a0", content: .activity(activity))
        open.expanded = true
        let closed = render(open)
        memory.toggle(ChatRowMemory.reasoningKey("a0"))
        XCTAssertEqual(render(open), closed, accuracy: 1, "중간 답의 키로 묶음의 생각 과정이 펼쳐졌다")
        memory.toggle(ChatRowMemory.reasoningKey("a0"))
        memory.toggle(ChatRowMemory.reasoningKey("a1"))
        XCTAssertGreaterThan(render(open), closed + 20, "최종 답변 키로 펼친다")
    }

    /// 승인·질문 카드의 직접 입력 글은 prompt id로 화면에 남는다(셀이 바뀌어도 적던 글이 사라지지 않는다).
    func testPromptDraftLivesInTheRowMemory() {
        XCTAssertEqual(memory.draft("p_1"), "")
        memory.setDraft("05시로 옮겨", for: "p_1")
        XCTAssertEqual(memory.draft("p_1"), "05시로 옮겨")
        XCTAssertEqual(memory.draft("p_2"), "", "다른 카드와 섞이지 않는다")
        memory.setDraft("", for: "p_1")
        XCTAssertEqual(memory.draft("p_1"), "")
    }
}

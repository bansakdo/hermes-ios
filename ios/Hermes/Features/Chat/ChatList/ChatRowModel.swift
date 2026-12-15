// 구현 목적: 대화 목록 한 칸(셀)에 넘기는 값(설계 §3.2). 화면 상태(강조·펼침·고치기)는 그 칸에 해당하는 것만 담아,
// 이전 값과 다른 칸만 다시 구성(reconfigure)한다. 스트리밍 답은 조각마다 그 한 칸만 바뀐다. ChatView가 만든다(순수, 단위 테스트).
import CoreGraphics

/// 화면 전체에 같은 값. 바뀌면(드묾) 모든 칸을 다시 구성한다.
struct ChatRowContext: Equatable {
    var isGroup = false
    /// 그룹 대화의 프로필 표시 이름(그룹이 아니면 비움).
    var groupNames: [String: String] = [:]
    /// 프로필을 쓸 수 없는 대화(읽기 전용)에서는 다시 보내기를 숨긴다.
    var canRetry = true
    /// 소리 내어 읽기를 쓸 수 있는지(음성 통화 중에는 꺼진다).
    var canReadAloud = true
    /// 이어짐 카드가 아직 요약을 만드는 중(보낸 메시지 아래 `요약 끝나면 전송`).
    var handoffSummarizing = false
}

struct ChatRowModel: Equatable, Identifiable {
    enum Content: Equatable {
        case message(ChatMessage, hideReasoning: Bool)
        case activity(TurnActivity)
        /// 잇단 도구 묶음(도는 중 한 줄 또는 요약 줄, 펼침은 ChatRowMemory.runKey).
        case tools(ToolRun)
        /// 맨 위 `이전 메시지 더 보기`(불러오는 중이면 진행 표시).
        case loadOlder(loading: Bool)
        /// 맨 아래 `이후 메시지 더 보기`(창이 최신에 붙지 않았을 때. 불러오는 중이면 진행 표시).
        case loadNewer(loading: Bool)
        /// 맨 아래 입력 중 표시(`생각 중` 줄).
        case typing
    }

    static let loadOlderId = "chat.loadOlder"
    static let typingId = "chat.typing"
    static let loadNewerId = "chat.loadNewer"

    let id: String
    var content: Content
    /// 새 턴을 여는 질문(위에 간격을 더한다).
    var isTurnStart = false
    /// 이 칸 안에서 강조할 메시지(검색 이동).
    var highlightedId: String?
    /// 펼친 턴 묶음.
    var expanded = false
    /// 이 칸 안에서 펼친 편지함 리포트 카드(메시지 id).
    var expandedReports: Set<String> = []
    /// 이 칸 안의 계획 카드가 `고치기` 중이면 그 prompt id.
    var revisingPlan: String?
    var context = ChatRowContext()

    /// 앵커(화면을 지킬 행)가 될 수 있는 일반 행(메시지·묶음). 맨 위·아래 버튼과 입력 중 표시는 아니다.
    var isRegular: Bool {
        switch content {
        case .message, .activity, .tools: true
        case .loadOlder, .loadNewer, .typing: false
        }
    }

    /// 아직 실측하지 않은 행의 높이(셀 위아래 여백 포함): 질문 60, 도구 44, 답 240, 도구 묶음·생각 중 54.
    var estimatedHeight: CGFloat {
        switch content {
        case let .message(m, _):
            switch m.role {
            case .user: 60
            case .assistant: 240
            case .system where m.isHandoffCard: 140
            case .tool, .system: 44
            }
        case .activity, .loadOlder, .loadNewer: 44
        // 활동 줄(최소 44) + 셀 위아래 여백 10.
        case .tools, .typing: 54
        }
    }

    /// 이 칸에 든 메시지들(묶음이면 안의 메시지 전부).
    var messages: [ChatMessage] {
        switch content {
        case let .message(m, _): [m]
        case let .activity(a): a.messages
        case let .tools(r): r.messages
        case .loadOlder, .loadNewer, .typing: []
        }
    }

    /// 목록 항목과 화면 상태로 칸 값을 만든다. 맨 위 버튼은 hasOlder일 때, 맨 아래 버튼은 hasNewer일 때,
    /// 입력 중 표시는 typing일 때 붙는다. 다만 도는 중 도구 줄이 있으면(그 줄이 `생각 중`을 대신 보인다) 또는
    /// 맨 아래가 흘러오는 답이면(글이 보이는 중) 붙이지 않는다: 활동 줄은 늘 하나.
    static func rows(items: [ChatListItem], hasOlder: Bool = false, loadingOlder: Bool = false,
                     hasNewer: Bool = false, loadingNewer: Bool = false, typing: Bool = false,
                     highlightedId: String? = nil, expandedTurns: Set<String> = [], expandedReports: Set<String> = [],
                     revisingPlan: String? = nil, context: ChatRowContext = ChatRowContext()) -> [ChatRowModel] {
        var turnStarts = ChatTurnSpacing.newTurnIds(items)
        // 창 위에 앞 턴이 더 있으면 첫 질문도 새 턴이다: 앞 페이지가 붙을 때 그 칸 위에 간격이 새로 생겨 아래가 밀리지 않게.
        if hasOlder, let first = items.first, case let .message(m, _) = first, m.role == .user { turnStarts.insert(first.id) }
        var rows: [ChatRowModel] = []
        rows.reserveCapacity(items.count + 2)
        if hasOlder { rows.append(ChatRowModel(id: loadOlderId, content: .loadOlder(loading: loadingOlder), context: context)) }
        var seen = Set<String>()
        for item in items where seen.insert(item.id).inserted {  // 같은 id가 둘이면 diffable이 멈춘다: 첫 것만
            var row: ChatRowModel
            switch item {
            case let .message(m, hide):
                row = ChatRowModel(id: item.id, content: .message(m, hideReasoning: hide), context: context)
                row.isTurnStart = turnStarts.contains(item.id)
            case let .activity(a):
                row = ChatRowModel(id: item.id, content: .activity(a), context: context)
                row.expanded = expandedTurns.contains(a.id)
            case let .tools(r):
                row = ChatRowModel(id: item.id, content: .tools(r), context: context)
            }
            let inside = row.messages
            if let highlightedId, inside.contains(where: { $0.id == highlightedId }) { row.highlightedId = highlightedId }
            if !expandedReports.isEmpty { row.expandedReports = expandedReports.intersection(inside.map(\.id)) }
            if let revisingPlan, inside.contains(where: { $0.promptId == revisingPlan }) { row.revisingPlan = revisingPlan }
            rows.append(row)
        }
        if hasNewer { rows.append(ChatRowModel(id: loadNewerId, content: .loadNewer(loading: loadingNewer), context: context)) }
        if typing && !showsActivity(items) { rows.append(ChatRowModel(id: typingId, content: .typing, context: context)) }
        return rows
    }

    /// 입력 중 칸 대신 이미 활동이 보이는가: 진행 중인 턴의 활동 줄이 있거나(중간 답 아래에 있지 않아도), 맨 아래
    /// 항목(대기·로컬 내 메시지는 건너뜀)이 도는 중 도구 줄이거나 흘러오는 답.
    private static func showsActivity(_ items: [ChatListItem]) -> Bool {
        if items.contains(where: { if case let .tools(r) = $0 { r.turnId != nil } else { false } }) { return true }
        guard let i = ToolActivity.bottomIndex(items) else { return false }
        switch items[i] {
        case let .tools(r): return r.live
        case let .message(m, _): return m.role == .assistant && m.status == .streaming
        case .activity: return false
        }
    }

    /// 다시 구성할 칸: 앞뒤 모두 있고 값이 바뀐 id(새로 생기거나 빠진 칸은 넣기·지우기로 처리한다). new 순서.
    static func reconfigureIds(old: [ChatRowModel], new: [ChatRowModel]) -> [String] {
        let before = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return new.compactMap { row in
            guard let previous = before[row.id], previous != row else { return nil }
            return row.id
        }
    }
}

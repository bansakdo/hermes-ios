// 구현 목적: 끝난 턴의 도구 호출·생각 과정·중간 답을 최종 답변 위 접힘 줄 하나로 묶는다(D4). 화면과 분리한 순수 함수라 단위 테스트한다.
import SwiftUI

/// 대화 목록 한 줄: 메시지 그대로이거나, 끝난 턴의 묶음.
enum ChatListItem: Equatable, Identifiable {
    /// hideReasoning: 최종 답변의 생각 과정이 묶음으로 옮겨가 답변에서는 그리지 않는다.
    case message(ChatMessage, hideReasoning: Bool)
    case activity(TurnActivity)
    /// 잇단 도구 메시지 묶음(ToolActivity.items가 만든다): 도는 중 한 줄 또는 `도구 N개` 요약 줄.
    case tools(ToolRun)

    var id: String {
        switch self {
        case let .message(m, _): m.id
        case let .activity(a): "activity:" + a.id
        case let .tools(r): r.turnId.map { "activity:" + $0 } ?? "tools:" + r.id
        }
    }
}

struct TurnActivity: Equatable {
    /// 턴을 여는 질문 id(잘린 기록처럼 질문이 없으면 첫 묶인 메시지, 그것도 없으면 최종 답변 id). 목록 칸 id의 바탕.
    /// 진행 중 활동 줄(TurnGrouping.liveRun)과 같은 칸 id라, 턴이 끝날 때 줄을 빼고 넣지 않고 그 칸의 내용만 바뀐다.
    var id: String
    /// 최종 답변 id. 묶음의 생각 과정(최종 답변의 reasoning)을 펼친 상태의 키: id는 중간 답 id일 수 있어 그 답의 생각 과정과 겹친다.
    var finalId: String
    var messages: [ChatMessage]
    var reasoning: String?
    var reasoningMs: Int?
    var toolCount: Int
    var failedCount: Int
    var elapsedMs: Int?

    /// 승인 대기로 넘긴 기억 저장 수.
    var stagedCount: Int { messages.filter { $0.tool.map(ToolCallPresentation.isStagedMemory) ?? false }.count }

    /// 최종 답변이나 묶인 중간 답에 생각 과정 글이 있다.
    var hasReasoning: Bool {
        func present(_ text: String?) -> Bool { !(text ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return present(reasoning) || messages.contains { $0.role == .assistant && present($0.reasoning) }
    }
}

enum TurnGrouping {
    /// 화면이 열린 채 지켜본 마지막 턴의 접기 단계(ChatView가 들고 있다). 기록에서 읽은 끝난 턴에는 쓰지 않는다.
    /// 최종 답변이 나오기 시작하면: 접기 전(펼친 채, 답 숨김) → 접는 중(묶음, 답 숨김) → 답 보임.
    struct LiveFold: Equatable {
        /// 턴의 첫 메시지 id(lastTurn의 id).
        var turnId: String
        /// 펼친 모양일 때 이미 보이던 마지막 assistant. 그 답은 접을 때도 숨기지 않는다(깜빡임 방지:
        /// 끝난 뒤 남은 도는 카드가 정리되거나 생각 과정이 늦게 붙어 접히는 경우).
        var shownFinalId: String?
        /// 접기 애니메이션을 시작했다.
        var folded = false
        /// 접기가 끝나 최종 답변을 보여도 된다.
        var revealed = false
    }

    /// 마지막 턴: 첫 메시지 id, 지금 접히는 모양인가(최종 답변이 나오기 시작했고 도는 도구가 없다), 마지막 assistant id.
    struct LastTurn: Equatable {
        var id: String
        var collapses: Bool
        var finalId: String?
    }

    /// 턴은 user 메시지부터 다음 user 메시지 직전까지다. 대기 중인 user 메시지와, 답변 중에 보낸 아직 확인 안 된
    /// user 메시지(대기열로 갈 수 있다)는 턴을 시작하지 않는다. 첫 user 앞의 메시지(잘린 기록)도 한 턴으로 본다.
    /// answering은 마지막 턴에만 적용한다. 호출하는 쪽은 방금 보낸 로컬 메시지를 뺀 답변 중 여부를 넘긴다.
    /// 접는 조건: 턴의 마지막 assistant(최종 답변) 앞에 도는 도구가 없다. 스트리밍 중인 최종 답변은 마지막 턴에서만
    /// 접는다(답이 나오기 시작하면 접는다). 마지막 턴에서 최종 답변 뒤에 도는 도구가 있거나, 답변 중인데 뒤에 도구가
    /// 있으면 그 답은 중간 답이라 펼친다. 앞 턴에서 최종 답변 뒤에 도는 도구(예전 자체 점검)는 턴을 다시 펼치지 않고
    /// 최종 답변 아래에 그대로 보인다. 끝난 뒤의 도구는 묶음에 들어간다.
    /// 묶음에는 최종 답변을 뺀 도구·중간 답이 들어가고 최종 답변의 생각 과정도 옮겨 간다. 묶음은 최종 답변 위
    /// (첫 묶인 메시지 자리 또는 최종 답변 바로 앞)에 놓고, user·system 줄은 제자리에 둔다.
    /// 다만 진행 중인 마지막 턴(liveRun: 도구를 썼고 답변 중이거나 도는 도구가 있다)은 접지 않고 활동 줄 하나로 보인다:
    /// 도구 사이 중간 답마다 접혔다 펼쳐지지 않게, 접기는 턴이 끝날 때 한 번이다.
    /// live: 지켜본 마지막 턴의 접기 단계(LiveFold). 그 턴이 접히는 모양일 때만 쓴다.
    /// waiting: 서버가 지금 이 턴을 처리 중이라고 알린다(입력 중 틱이 오고 있거나 열린 턴). 첫 도구 전 빈 `생각 중` 줄은
    /// 이때만 보인다(답변 중이어도 에이전트가 응답하지 않으면 돌지 않게).
    static func items(messages: [ChatMessage], answering: Bool, waiting: Bool = false, live: LiveFold? = nil) -> [ChatListItem] {
        let starts = turnStarts(messages, answering: answering)
        var result: [ChatListItem] = []
        result.reserveCapacity(messages.count)
        for (n, start) in starts.enumerated() where start < messages.count {
            let end = n + 1 < starts.count ? starts[n + 1] : messages.count
            let isLast = n == starts.count - 1
            let turn = messages[start..<end]
            if isLast, let run = liveRun(turn, answering: answering, waiting: waiting) {
                appendLive(turn, run: run, to: &result)
                continue
            }
            let phase = isLast && live?.turnId == turn.first?.id ? live : nil
            append(turn, fold: fold(turn, isLast: isLast, answering: answering), live: phase, to: &result)
        }
        return result
    }

    static func lastTurn(messages: [ChatMessage], answering: Bool, waiting: Bool = false) -> LastTurn? {
        guard let start = turnStarts(messages, answering: answering).last, start < messages.count else { return nil }
        let turn = messages[start...]
        let collapses = liveRun(turn, answering: answering, waiting: waiting) == nil && fold(turn, isLast: true, answering: answering) != nil
        return LastTurn(id: messages[start].id, collapses: collapses,
                        finalId: turn.last(where: { $0.role == .assistant })?.id)
    }

    private static func turnStarts(_ messages: [ChatMessage], answering: Bool) -> [Int] {
        var starts: [Int] = []
        for (i, m) in messages.enumerated() where m.role == .user && !m.isQueued && !(answering && m.isLocal) {
            starts.append(i)
        }
        if starts.first != 0 { starts.insert(0, at: 0) }
        return starts
    }

    private struct Fold: Equatable {
        var final: ChatMessage
        var activity: TurnActivity
    }

    private static func running(_ m: ChatMessage) -> Bool { m.tool?.status == "running" }

    /// 활동 줄에 모이는 도구(승인 카드가 달린 도구 줄은 제자리에 둔다).
    private static func joinsLive(_ m: ChatMessage) -> Bool { m.role == .tool && m.promptId == nil }

    /// 진행 중인 마지막 턴의 활동 줄: 턴의 도구를 모두 모은 도는 중 알약 하나. 턴이 끝날 때까지(답변 중이 꺼지고 도는
    /// 도구도 없을 때까지) 같은 칸에 있고 글만 바뀐다(`생각 중` → `config.yaml 읽는 중` → `생각 중` …). 도구 사이에 중간
    /// 답이 오거나 답변 중 표시가 잠깐 꺼져도 접었다 펼쳤다 하지 않는다(깜빡임). 끝나면 같은 칸 id의 턴 묶음 줄이 된다.
    /// 질문으로 시작하는 턴만: 도구가 있거나, 서버가 처리 중(waiting)인데 아직 아무 답·도구도 없을 때(첫 `생각 중`).
    /// 도구 없이 답이 나오기 시작한 턴은 nil(예전처럼 답이 보이고, 입력 중 칸도 붙지 않는다). 질문으로 시작하지 않는 턴(창
    /// 위가 잘린 기록)도 nil이라 예전 접기 규칙(fold)을 그대로 따른다.
    /// 답변 중이 아닐 때 `running`으로 남은 도구는 뒤에 끝난 답이 없을 때만(답 뒤에 막 시작된 도구) 턴을 열어 둔다. 끝난
    /// 답 앞에 남은 도구는 멈춘·끊긴 턴의 흔적이라 열어 두지 않는다(펼친 모양에서 요약 줄이 `중단`으로 센다).
    static func liveRun(_ turn: ArraySlice<ChatMessage>, answering: Bool, waiting: Bool = false) -> ToolRun? {
        guard let first = turn.first, first.role == .user else { return nil }
        let tools = turn.filter(joinsLive)
        let open = answering || turn.indices.contains { i in
            running(turn[i]) && !turn[(i + 1)...].contains { $0.role == .assistant && $0.status != .streaming }
        }
        guard open else { return nil }
        if tools.isEmpty {
            guard answering, waiting, !turn.contains(where: { $0.role == .assistant || $0.role == .tool }) else { return nil }
        }
        // id는 질문 id: 첫 도구가 와도 바뀌지 않는다(펼침 키 ChatRowMemory.runKey가 그대로).
        return ToolRun(id: first.id, messages: tools, live: true, turnId: first.id)
    }

    /// 진행 중인 턴: 활동 줄을 첫 도구·답 자리(없으면 질문 바로 아래)에 두고, 도구는 그 줄에 모으고, 답(중간 답 포함)과
    /// 승인 카드 도구 줄·대기 중인 내 메시지는 그대로 보인다.
    private static func appendLive(_ turn: ArraySlice<ChatMessage>, run: ToolRun, to result: inout [ChatListItem]) {
        let at = turn.firstIndex { $0.role == .tool || $0.role == .assistant } ?? turn.startIndex + 1
        for i in turn.indices {
            if i == at { result.append(.tools(run)) }
            if !joinsLive(turn[i]) { result.append(.message(turn[i], hideReasoning: false)) }
        }
        if at == turn.endIndex { result.append(.tools(run)) }
    }

    /// 이 턴을 접는다면 최종 답변과 묶음. 접지 않으면 nil.
    private static func fold(_ turn: ArraySlice<ChatMessage>, isLast: Bool, answering: Bool) -> Fold? {
        guard let finalIndex = turn.lastIndex(where: { $0.role == .assistant }) else { return nil }
        let final = turn[finalIndex]
        guard final.status != .streaming || isLast, !turn[..<finalIndex].contains(where: running) else { return nil }
        // 마지막 턴에서 답 뒤에 도구가 시작됐으면(도는 중이거나, 답변 중) 그 답은 중간 답이다. 중간 답이 끝나면
        // 입력 중 표시가 다음 틱까지 꺼져 답변 중이 잠깐 거짓일 수 있어, 도는 도구는 답변 중과 상관없이 본다.
        if isLast && turn[finalIndex...].contains(where: { $0.role == .tool && (answering || running($0)) }) { return nil }
        let grouped = turn.filter { $0.id != final.id && ($0.role == .tool || $0.role == .assistant) && !running($0) }
        let reasoning = final.reasoning.flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard !grouped.isEmpty || reasoning != nil else { return nil }
        let tools = grouped.filter { $0.role == .tool }
        // 시간은 최종 답변이 끝나고 답변 중도 아닐 때만 보인다(중간 답이 끝날 때마다 나타났다 사라지지 않게).
        let settled = final.status != .streaming && !(isLast && answering)
        let start = turn.first.flatMap { $0.role == .user && settled ? Date(serverTimestamp: $0.createdAt) : nil }
        let elapsed = start.flatMap { s in Date(serverTimestamp: final.updatedAt).map { Int(($0.timeIntervalSince(s) * 1000).rounded()) } }
        let turnId = turn.first.flatMap { $0.role == .user ? $0.id : nil }
        let activity = TurnActivity(id: turnId ?? grouped.first?.id ?? final.id, finalId: final.id, messages: grouped, reasoning: reasoning,
                                    reasoningMs: final.reasoningMs, toolCount: tools.count,
                                    failedCount: tools.filter { $0.tool?.status == "failed" }.count,
                                    elapsedMs: elapsed.map { max($0, 0) })
        return Fold(final: final, activity: activity)
    }

    private static func append(_ turn: ArraySlice<ChatMessage>, fold: Fold?, live: LiveFold?,
                               to result: inout [ChatListItem]) {
        guard let fold else { return result.append(contentsOf: turn.map { .message($0, hideReasoning: false) }) }
        let final = fold.final
        // 막 나오기 시작한 답만 접기가 끝날 때까지 숨긴다. 이미 보이던 답은 그대로 둔다.
        let holdFinal = live.map { !$0.revealed && $0.shownFinalId != final.id } ?? false
        let showFinal = !holdFinal
        guard live?.folded ?? true else {
            // 접기 전: 펼친 그대로 둔다.
            result.append(contentsOf: turn.filter { showFinal || $0.id != final.id }.map { .message($0, hideReasoning: false) })
            return
        }
        let groupedIds = Set(fold.activity.messages.map(\.id))
        // 묶음은 첫 묶인 메시지와 최종 답변 중 앞선 자리에 둔다(늘 최종 답변 위).
        var placed = false
        for m in turn {
            if !placed, m.id == final.id || groupedIds.contains(m.id) {
                result.append(.activity(fold.activity))
                placed = true
            }
            if m.id == final.id {
                if showFinal { result.append(.message(m, hideReasoning: true)) }
            } else if !groupedIds.contains(m.id) {
                result.append(.message(m, hideReasoning: false))
            }
        }
    }
}

enum TurnActivitySummary {
    struct Part: Equatable {
        var text: String
        var isWarning = false
    }

    /// `도구 N개`(있을 때, 도구 없이 중간 답만 있으면 `중간 답변 N개`) · `실패 N`(0이면 뺌, warn) · `승인 대기 N`(0이면 뺌)
    /// · `생각 과정`(있을 때) · 걸린 시간(알 때).
    static func parts(_ activity: TurnActivity) -> [Part] {
        var parts: [Part] = []
        let interim = activity.messages.filter { $0.role == .assistant }.count
        if activity.toolCount > 0 {
            parts.append(Part(text: "도구 \(activity.toolCount)개"))
        } else if interim > 0 {
            parts.append(Part(text: "중간 답변 \(interim)개"))
        }
        if activity.failedCount > 0 { parts.append(Part(text: "실패 \(activity.failedCount)", isWarning: true)) }
        let staged = activity.stagedCount
        if staged > 0 { parts.append(Part(text: "승인 대기 \(staged)")) }
        if activity.hasReasoning { parts.append(Part(text: "생각 과정")) }
        if let ms = activity.elapsedMs { parts.append(Part(text: duration(ms))) }
        return parts
    }

    /// 모두 muted, `실패 M`만 warn. 사이 ` · `는 더 흐리게(턴 묶음 줄과 도구 묶음 요약 줄이 같이 쓴다).
    static func styled(_ parts: [Part]) -> Text {
        parts.enumerated().reduce(Text("")) { text, element in
            let (i, part) = element
            let separator = i == 0 ? Text("") : Text(" · ").foregroundStyle(Theme.muted.opacity(0.7))
            let piece = Text(part.text).foregroundStyle(part.isWarning ? Theme.warn : Theme.muted)
            return Text("\(text)\(separator)\(piece)")
        }
    }

    static func text(_ activity: TurnActivity) -> String {
        parts(activity).map(\.text).joined(separator: " · ")
    }

    /// 60초 아래는 `48초`, 그 이상은 `1분 15초`(1초 아래는 1초).
    static func duration(_ ms: Int) -> String {
        let total = max(1, Int((Double(ms) / 1000).rounded()))
        return total < 60 ? "\(total)초" : "\(total / 60)분 \(total % 60)초"
    }
}

/// 턴 사이 간격(시안 `바꾼 뒤 1`): 앞 메시지가 있는 질문 앞은 32pt, 턴 안의 항목 사이는 목록 간격 10pt 그대로.
enum ChatTurnSpacing {
    /// 목록 간격(10pt)에 더하는 값: 10 + 22 = 32pt.
    static let extraBeforeQuestion: CGFloat = 22

    /// 새 턴을 여는 질문(user 메시지): 바로 앞 항목이 있고 그 항목은 질문이 아니다. 첫 항목은 빼고, 질문이 잇달아 오면(대기 중 질문) 첫 질문만 띄운다.
    static func newTurnIds(_ items: [ChatListItem]) -> Set<String> {
        var ids = Set<String>()
        for (previous, item) in zip(items, items.dropFirst()) where isQuestion(item) && !isQuestion(previous) {
            ids.insert(item.id)
        }
        return ids
    }

    private static func isQuestion(_ item: ChatListItem) -> Bool {
        if case let .message(message, _) = item { return message.role == .user }
        return false
    }
}

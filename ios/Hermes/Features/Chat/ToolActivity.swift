// 구현 목적: 도구 카드를 줄마다 쌓지 않고, 잇단 도구 메시지를 한 묶음(ToolRun)으로 모아 한 줄로 보인다.
// 답변 중에는 지금 하는 일(`config.yaml 읽는 중`, 도구 사이는 `생각 중`), 끝나면 `도구 N개 · 실패 M` 요약 줄.
// 화면과 분리한 순수 함수라 단위 테스트한다(ToolActivityTests). 뷰는 ToolActivityViews.swift.
import Foundation

/// 잇단 도구 메시지 묶음(한 턴 안에서 다른 메시지 사이에 낀 도구들).
struct ToolRun: Equatable {
    /// 첫 도구 메시지 id. 도구가 늘어도 같은 칸·같은 펼침 키.
    var id: String
    var messages: [ChatMessage]
    /// 도는 중: 맨 아래 묶음이고(대기·로컬 내 메시지는 건너뛴다) 답변 중이거나 도는 도구가 있다(도구 사이 `생각 중`).
    /// 앞 턴에 `running`으로 남은 도구(멈춘·끊긴 턴)는 도는 중으로 보지 않는다: 요약에 `중단`으로 센다.
    var live = false
    /// 그룹 대화에서 이 도구들을 쓴 멤버(그 밖에는 nil).
    var author: String?
    /// 진행 중인 턴의 활동 줄이면 그 턴을 여는 질문 id(TurnGrouping.liveRun). 목록 칸 id가 턴이 끝난 뒤의 턴 묶음 줄과
    /// 같아(`activity:` + 질문 id) 끝날 때 줄이 빠졌다 들어오지 않고 내용만 바뀐다. 첫 도구 전에는 도구가 없다(`생각 중`).
    var turnId: String?

    var toolCount: Int { messages.count }
    var failedCount: Int { messages.filter { $0.tool?.status == "failed" }.count }
    var stagedCount: Int { messages.filter { $0.tool.map(ToolCallPresentation.isStagedMemory) ?? false }.count }
    /// 지금 도는 도구(여럿이면 마지막). 도는 중 묶음에서만 뜻이 있다.
    var runningCall: ToolCall? { messages.last { $0.tool?.status == "running" }?.tool }
    /// 끝난 묶음에 `running`으로 남은 도구(멈춘·끊긴 턴). 도는 중 묶음이면 0.
    var stuckCount: Int { live ? 0 : messages.filter { $0.tool?.status == "running" }.count }
}

enum ToolActivity {
    static let thinking = "생각 중"
    /// 문구에 붙이는 세부(명령·검색어)의 최대 글자 수. 넘으면 `…`.
    static let detailLimit = 60

    // MARK: - 묶기

    /// 목록 항목의 잇단 도구 메시지를 `.tools` 한 칸으로 모은다. 턴 묶음(.activity)은 그대로 둔다(안은 segments로 나눈다).
    /// 그룹 대화: `→ 멤버` 질문 줄은 따로 보이고, 작성자가 바뀌면 새 묶음. 승인 카드가 달린 도구 줄(promptId)도 그대로 둔다.
    /// active(답변 중): 맨 아래 묶음은 도는 중이다. 뒤에 대기 중이거나 방금 보낸 내 메시지만 있어도 맨 아래로 본다.
    static func items(_ items: [ChatListItem], active: Bool, isGroup: Bool = false) -> [ChatListItem] {
        var result: [ChatListItem] = []
        result.reserveCapacity(items.count)
        var run: ToolRun?
        func flush() {
            if let r = run { result.append(.tools(r)) }
            run = nil
        }
        for item in items {
            guard case let .message(m, _) = item, joins(m, isGroup: isGroup) else {
                flush()
                result.append(item)
                continue
            }
            let author = isGroup ? m.authorProfile : nil
            if run != nil, run?.author == author {
                run?.messages.append(m)
            } else {
                flush()
                run = ToolRun(id: m.id, messages: [m], author: author)
            }
        }
        flush()
        // 도는 중 표시: 맨 아래 묶음만(뒤에 대기·로컬 내 메시지만 있어도 맨 아래), 답변 중이거나 도는 도구가 있을 때.
        if let i = bottomIndex(result), case var .tools(r) = result[i], active || r.runningCall != nil {
            r.live = true
            result[i] = .tools(r)
        }
        return result
    }

    /// 맨 아래 항목의 자리(대기 중이거나 방금 보낸 내 메시지는 건너뛴다). 활동 줄은 이 자리에만 있을 수 있다.
    static func bottomIndex(_ items: [ChatListItem]) -> Int? {
        items.lastIndex {
            if case let .message(m, _) = $0, m.role == .user, m.isQueued || m.isLocal { return false }
            return true
        }
    }

    private static func joins(_ m: ChatMessage, isGroup: Bool) -> Bool {
        guard m.role == .tool, m.promptId == nil else { return false }
        if isGroup, let call = m.tool, GroupPresentation.askMember(call) != nil { return false }
        return true
    }

    enum Segment: Equatable, Identifiable {
        case tools(ToolRun)
        case message(ChatMessage)

        var id: String {
            switch self {
            case let .tools(r): "tools:" + r.id
            case let .message(m): m.id
            }
        }
    }

    /// 턴 묶음(TurnActivity) 안: 잇단 도구는 목록 하나, 중간 답은 그대로.
    static func segments(_ messages: [ChatMessage]) -> [Segment] {
        var result: [Segment] = []
        for m in messages {
            if m.role == .tool, m.promptId == nil {
                if case var .tools(r) = result.last {
                    r.messages.append(m)
                    result[result.count - 1] = .tools(r)
                } else {
                    result.append(.tools(ToolRun(id: m.id, messages: [m])))
                }
            } else {
                result.append(.message(m))
            }
        }
        return result
    }

    // MARK: - 문구

    /// 도는 중 줄의 글: 도는 도구의 문구, 없으면(도구 사이) `생각 중`.
    static func livePhrase(_ run: ToolRun) -> String {
        run.runningCall.map(phrase) ?? thinking
    }

    /// 도는 도구 하나의 문구(명사형 `~ 중`). 모르는 도구는 `<표시 이름> 실행 중`.
    static func phrase(_ call: ToolCall) -> String {
        let name = call.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let detail = ToolCallPresentation.detail(call).flatMap(oneLine)
        func file(_ verb: String, _ fallback: String) -> String {
            let path = argument(call, "path").flatMap(oneLine) ?? detail
            return path.flatMap(fileName).map { "\($0) \(verb)" } ?? fallback
        }
        func with(_ base: String, _ extra: String?) -> String {
            extra.map { "\(base) · \(clip($0))" } ?? base
        }
        switch name {
        case "read_file": return file("읽는 중", "파일 읽는 중")
        case "write_file": return file("쓰는 중", "파일 쓰는 중")
        case "patch": return file("수정 중", "파일 수정 중")
        case "search_files": return with("파일 검색 중", argument(call, "pattern").flatMap(oneLine) ?? detail)
        case "web_search": return with("웹에서 검색 중", argument(call, "query").flatMap(oneLine) ?? detail)
        case "x_search": return with("X에서 검색 중", argument(call, "query").flatMap(oneLine) ?? detail)
        case "web_extract", "web_fetch", "fetch":
            return (argument(call, "url").flatMap(oneLine) ?? detail).flatMap(host).map { "\($0) 읽는 중" } ?? "웹 페이지 읽는 중"
        case "terminal", "bash", "shell":
            return with("명령 실행 중", argument(call, "command").flatMap(oneLine) ?? detail)
        default:
            return "\(ToolCallPresentation.displayName(call.name)) 실행 중"
        }
    }

    /// args JSON의 글 값(없거나 비면 nil).
    private static func argument(_ call: ToolCall, _ key: String) -> String? {
        guard let data = call.args?.data(using: .utf8),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let value = obj[key] as? String else { return nil }
        return value
    }

    /// 첫 번째 비지 않은 줄, 겹친 공백은 하나로. 비면 nil.
    static func oneLine(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            if !words.isEmpty { return words.joined(separator: " ") }
        }
        return nil
    }

    private static func clip(_ text: String) -> String {
        text.count > detailLimit ? String(text.prefix(detailLimit - 1)) + "…" : text
    }

    private static func fileName(_ path: String) -> String? {
        path.split(separator: "/").last.map(String.init).map(clip)
    }

    private static func host(_ text: String) -> String? {
        URL(string: text)?.host()
    }

    // MARK: - 요약

    /// `도구 N개` · `실패 M`(warn, 0이면 뺌) · `중단 S`(끝난 묶음에 도는 중으로 남은 도구) · `승인 대기 K`(0이면 뺌).
    static func summaryParts(_ run: ToolRun) -> [TurnActivitySummary.Part] {
        guard run.toolCount > 0 else { return [] }  // 첫 도구 전의 활동 줄(`생각 중`)
        var parts = [TurnActivitySummary.Part(text: "도구 \(run.toolCount)개")]
        if run.failedCount > 0 { parts.append(TurnActivitySummary.Part(text: "실패 \(run.failedCount)", isWarning: true)) }
        if run.stuckCount > 0 { parts.append(TurnActivitySummary.Part(text: "중단 \(run.stuckCount)")) }
        if run.stagedCount > 0 { parts.append(TurnActivitySummary.Part(text: "승인 대기 \(run.stagedCount)")) }
        return parts
    }

    static func summaryText(_ run: ToolRun) -> String {
        summaryParts(run).map(\.text).joined(separator: " · ")
    }

    /// 줄 버튼의 접근성 이름: 도는 중이면 문구를 앞에 둔다. 누르면 하는 일은 accessibilityHint.
    static func accessibilityLabel(_ run: ToolRun) -> String {
        var parts = summaryParts(run).map(\.text)
        if run.live { parts.insert(livePhrase(run), at: 0) }
        return parts.joined(separator: ", ")
    }

    static func accessibilityHint(expanded: Bool) -> String { expanded ? "내역 접기" : "내역 펼치기" }

    /// 펼친 목록 한 줄의 오른쪽 글: 걸린 시간(`0.4초`), 실패, 실행 중(끝난 묶음에 남았으면 중단), 승인 대기, 시간 모르면 완료.
    static func rowStatus(_ call: ToolCall, live: Bool = true) -> (text: String, isFailure: Bool) {
        switch call.status {
        case "running": return (live ? "실행 중" : "중단", false)
        case "failed": return ("실패", true)
        default:
            if ToolCallPresentation.isStagedMemory(call) { return ("승인 대기", false) }
            return (call.durationMs.map { "\(ToolCallPresentation.seconds($0))초" } ?? "완료", false)
        }
    }
}

/// 도는 중 문구가 바뀔 때 VoiceOver 알림을 너무 자주 내지 않는다: 마지막 알림 뒤 interval이 지나야 다시 알린다.
struct AnnouncementThrottle {
    var interval: TimeInterval = 3
    private(set) var last: Date?

    mutating func shouldAnnounce(at now: Date) -> Bool {
        if let last, now.timeIntervalSince(last) < interval { return false }
        last = now
        return true
    }
}

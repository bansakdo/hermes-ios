// 구현 목적: 홈 화면의 표시 규칙(날짜 머리글, 연결 알약, 세 섹션 나누기, 요약 칩 숫자와 갈 곳)을 화면 없이 검증할 수 있게 순수 함수로 둔다.
import Foundation
import SwiftUI

enum HomePresentation {
    /// `11월 17일 월요일` 형식(ko_KR).
    static func dateHeader(_ date: Date, calendar: Calendar = .current) -> String {
        var cal = calendar
        cal.locale = Locale(identifier: "ko_KR")
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.calendar = cal
        formatter.timeZone = cal.timeZone
        formatter.dateFormat = "M월 d일 EEEE"
        return formatter.string(from: date)
    }

    /// 보이는(켜 둔) 섹션이 모두 비었는지. 요약 칩은 숫자가 모두 0이면 빈 것으로 센다.
    static func isQuiet(_ s: HomeSummary, showSummary: Bool, showWaiting: Bool, showRecent: Bool,
                        showJobs: Bool) -> Bool {
        (!showSummary || chipCounts(s, showWaiting: showWaiting).total == 0)
            && sections(s, showWaiting: showWaiting, showRecent: showRecent, showJobs: showJobs).isEmpty
    }

    /// 시간대 인사말. 05·11·17·22시가 각각 새 구간의 시작이다.
    static func greeting(hour: Int) -> String {
        switch hour {
        case 5..<11: "좋은 아침이에요"
        case 11..<17: "좋은 오후예요"
        case 17..<22: "좋은 저녁이에요"
        default: "좋은 밤이에요"
        }
    }

    // MARK: 섹션 (확인 필요 · 답변 중 · 최근 대화)

    enum Section: String, Hashable, CaseIterable {
        case attention, answering, recent
    }

    /// 확인 필요: 사용자가 손대야 하는 것.
    enum AttentionRow: Equatable, Identifiable {
        /// 답을 기다리는 승인·질문 카드가 달린 편지함 항목.
        case prompt(InboxItem)
        /// 연속 실패 중인 작업.
        case failing(CronJob)

        var id: String {
            switch self {
            case .prompt(let item): "prompt:\(item.id)"
            case .failing(let job): "job:\(job.id)"
            }
        }
    }

    /// 답변 중: Hermes가 지금 일하고 있는 대화·작업.
    enum AnsweringRow: Equatable, Identifiable {
        case conversation(Conversation)
        case job(CronJob)

        var id: String {
            switch self {
            case .conversation(let c): "chat:\(c.chatId)"
            case .job(let job): "job:\(job.id)"
            }
        }
    }

    struct Sections: Equatable {
        var attention: [AttentionRow] = []
        /// 예약 실행기 중단 안내(확인 필요 섹션 맨 위).
        var tickerStale = false
        var answering: [AnsweringRow] = []
        var recent: [Conversation] = []
        /// 섹션 머리 숫자: 줄 수를 자르기 전 전체 개수. 답변 중 칩과 같은 규칙으로 센다.
        var attentionCount = 0
        var answeringCount = 0

        /// 비어 있지 않은 섹션(화면 순서). 빈 섹션은 숨긴다.
        var visible: [Section] {
            var out: [Section] = []
            if !attention.isEmpty || tickerStale { out.append(.attention) }
            if !answering.isEmpty { out.append(.answering) }
            if !recent.isEmpty { out.append(.recent) }
            return out
        }

        var isEmpty: Bool { visible.isEmpty }
        var hasFailingJobs: Bool { attention.contains { if case .failing = $0 { true } else { false } } }
    }

    static let recentLimit = 3
    /// 답변 중 섹션 줄 수. 넘치는 것은 머리 숫자와 칩(→ 채팅·작업 탭)으로 알린다.
    static let answeringLimit = 3

    /// 프롬프트가 달린 대화 id(프롬프트의 chat_id, 없으면 항목의 chat_id).
    static func promptChatId(_ item: InboxItem) -> String? { item.prompt?.chatId ?? item.chatId }

    /// 답을 기다리는 카드가 달린 대화. 카드를 보이는 동안(showWaiting) 이 대화는 답변 중·최근 대화에서 빠진다.
    private static func waitingChats(_ s: HomeSummary, showWaiting: Bool) -> Set<String> {
        showWaiting ? Set(s.waiting.compactMap(promptChatId)) : []
    }

    /// 답변 중으로 셀 대화(카드를 기다리는 대화 제외)와 작업. 섹션과 칩이 같이 쓴다.
    private static func answeringItems(_ s: HomeSummary, showWaiting: Bool, showRecent: Bool,
                                       showJobs: Bool) -> [AnsweringRow] {
        let waiting = waitingChats(s, showWaiting: showWaiting)
        var rows: [AnsweringRow] = []
        if showRecent { rows += s.answering.filter { !waiting.contains($0.chatId) }.map(AnsweringRow.conversation) }
        if showJobs { rows += s.runningJobs.map(AnsweringRow.job) }
        return rows
    }

    /// 실패 중이고 실행 중이 아닌 작업(실행 중이면 답변 중에 나온다).
    private static func failingJobs(_ s: HomeSummary) -> [CronJob] {
        let running = Set(s.runningJobs.map(\.id))
        return s.attentionJobs.filter { !running.contains($0.id) }
    }

    /// 홈 세 섹션. 한 대화·작업은 한 섹션에만 나온다. 줄 수는 자르고, 머리 숫자는 전체를 센다.
    /// - 확인 필요: 승인·질문 카드(showWaiting, 최대 waitingLimit) → 실패 중 작업(showJobs, 최대 attentionLimit).
    ///   실행 중이면서 실패 중인 작업은 답변 중에만 나온다.
    /// - 답변 중: 답변 중인 대화(showRecent) → 실행 중 작업(showJobs), 최대 answeringLimit. 카드를 기다리는 대화는 빠진다.
    /// - 최근 대화(showRecent): 위 두 섹션의 대화(답변 중 대화·카드 대화)를 뺀 최근 대화 limit개.
    static func sections(_ s: HomeSummary, showWaiting: Bool, showRecent: Bool, showJobs: Bool,
                         recentLimit: Int = recentLimit, answeringLimit: Int = answeringLimit) -> Sections {
        var out = Sections()
        let waiting = waitingChats(s, showWaiting: showWaiting)
        if showWaiting {
            out.attention += s.waiting.prefix(HomeSummary.waitingLimit).map(AttentionRow.prompt)
            out.attentionCount += s.waiting.count
        }
        if showJobs {
            let failing = failingJobs(s)
            out.attention += failing.prefix(HomeSummary.attentionLimit).map(AttentionRow.failing)
            out.attentionCount += failing.count
            out.tickerStale = s.tickerStale
        }
        let answering = answeringItems(s, showWaiting: showWaiting, showRecent: showRecent, showJobs: showJobs)
        out.answering = Array(answering.prefix(answeringLimit))
        out.answeringCount = answering.count
        if showRecent {
            let shown = waiting.union(s.answering.map(\.chatId))
            out.recent = Array(s.recent.filter { !shown.contains($0.chatId) }.prefix(recentLimit))
        }
        return out
    }

    // MARK: 줄 문구

    /// 승인·질문·계획 줄 제목. 편지함 제목의 `승인 요청: `·`질문: `·`계획 확인: ` 머리는 아래 줄에 따로 보이므로 뗀다.
    static func promptTitle(_ item: InboxItem) -> String {
        for prefix in ["승인 요청: ", "질문: ", "계획 확인: "] where item.title.hasPrefix(prefix) {
            let rest = item.title.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            return rest.isEmpty ? item.title : rest
        }
        return item.title
    }

    /// 승인·질문·계획 줄 아래 줄: `<대화 제목> · 승인 요청`·`· 질문`·`· 계획 확인`. 대화 제목을 모르거나 줄 제목과
    /// 같으면(계획 카드 제목은 그룹 이름) 종류만.
    static func promptSubtitle(_ item: InboxItem, conversationTitle: String?) -> String {
        let kind = switch item.prompt?.kind ?? item.kind {
        case "approval": "승인 요청"
        case "group_plan": "계획 확인"
        case "group_proposal": "그룹 제안"
        default: "질문"
        }
        guard let title = conversationTitle, !title.isEmpty, title != promptTitle(item) else { return kind }
        return "\(title) · \(kind)"
    }

    /// 실패 중 작업 줄 아래 줄: `연속 실패 15회 · 마지막 02:00`(마지막 실행 시각을 모르면 앞부분만).
    static func failingSubtitle(_ job: CronJob, now: Date = Date(), calendar: Calendar = .current) -> String {
        let streak = "연속 실패 \(job.failureStreak)회"
        guard let last = job.lastRunAt else { return streak }
        return "\(streak) · 마지막 \(JobTimeFormat.short(last, now: now, calendar: calendar))"
    }

    /// 줄 버튼의 VoiceOver 이름: `제목, 아래 줄`(아래 줄이 없으면 제목만).
    static func rowLabel(title: String, subtitle: String?) -> String {
        AccessibilityText.row(title: title, subtitle: subtitle)
    }

    // MARK: 요약 칩

    /// 칩 숫자. 섹션 설정(토글)과 상관없이 전체를 센다: 섹션을 꺼 둬도 칩은 해당 탭으로 가는 지름길이라서다.
    /// 섹션을 모두 켜 두면 `답변 중` 칩 = 답변 중 머리 숫자, `실패` 칩 = 확인 필요 안의 실패 작업 수(카드는 따로)와 같다.
    struct ChipCounts: Equatable {
        var unread: Int
        /// 실패 중이고 실행 중이 아닌 작업(실행 중이면 답변 중에서 센다).
        var failed: Int
        /// 답변 중인 대화(카드를 기다리는 대화 제외) + 실행 중 작업.
        var answering: Int
        var total: Int { unread + failed + answering }
    }

    static func chipCounts(_ s: HomeSummary, showWaiting: Bool) -> ChipCounts {
        ChipCounts(unread: s.unread, failed: failingJobs(s).count,
                   answering: answeringItems(s, showWaiting: showWaiting, showRecent: true, showJobs: true).count)
    }

    enum Chip: Hashable { case unread, failed, answering }

    enum ChipDestination: Equatable {
        case tab(AppNavigation.Tab)
        case section(Section)
    }

    /// 칩을 눌렀을 때 갈 곳. 해당 섹션이 홈에 보이면 그 섹션으로 스크롤하고, 아니면 해당 탭을 연다.
    static func destination(_ chip: Chip, sections: Sections, summary s: HomeSummary) -> ChipDestination {
        switch chip {
        case .unread:
            return .tab(.inbox)
        case .failed:
            return sections.hasFailingJobs ? .section(.attention) : .tab(.jobs)
        case .answering:
            if !sections.answering.isEmpty { return .section(.answering) }
            return s.runningJobs.isEmpty && !s.answering.isEmpty ? .tab(.chat) : .tab(.jobs)
        }
    }

    enum PillTone: Equatable { case good, neutral, bad, warning }

    static func connectionPill(_ state: ConnectionState) -> (text: String, tone: PillTone) {
        switch state {
        case .connected: ("연결됨", .good)
        case .connecting: ("연결 중", .neutral)
        case .offline: ("오프라인", .bad)
        case .unauthorized: ("토큰 확인 필요", .warning)
        }
    }
}

extension HomePresentation.PillTone {
    var color: Color {
        switch self {
        case .good: Theme.live
        case .neutral: Theme.muted
        case .bad, .warning: Theme.warn
        }
    }
}

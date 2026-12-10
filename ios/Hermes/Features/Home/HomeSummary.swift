// 구현 목적: 홈 화면 데이터(요약 숫자·기다리는 카드·최근 대화·살펴볼 작업)를 스토어 값에서 계산하는 순수 함수와, 홈에서 채팅으로 넘기는 보내기 요청.
import Foundation

/// 목록은 자르지 않는다(섹션 줄 수는 HomePresentation.sections가 자른다). 그래야 칩·섹션 머리 숫자가 전체를 센다.
struct HomeSummary: Equatable {
    /// 확인 필요에 보일 카드 줄 수.
    static let waitingLimit = 2
    /// 최근 대화 후보 수. 홈은 위 섹션에 이미 나온 대화를 빼고 몇 개만 고르므로(HomePresentation.recentLimit) 넉넉히 둔다.
    static let recentLimit = 8
    /// 확인 필요에 보일 실패 작업 줄 수.
    static let attentionLimit = 3

    var unread: Int
    /// 실패 중이고 지금 실행 중이 아닌 작업 수(= attentionJobs.count). 실행 중인 작업은 답변 중에서 센다.
    var failingCount: Int
    var runningCount: Int
    /// 답을 기다리는 카드 항목 전체(최근 순).
    var waiting: [InboxItem]
    /// 최근 활동 순 대화(최대 recentLimit).
    var recent: [Conversation]
    /// 지금 답변이 만들어지는 대화(답변 중 섹션).
    var answering: [Conversation] = []
    /// 실패 중이고 실행 중이 아닌 작업 전체(연속 실패가 많은 순).
    var attentionJobs: [CronJob]
    /// 지금 실행 중인 작업(답변 중 섹션).
    var runningJobs: [CronJob] = []
    var tickerStale: Bool

    /// inboxItems는 열린 프롬프트 항목(`InboxStore.openItems`)이다.
    static func make(conversations: [Conversation], inboxItems: [InboxItem], unread: Int,
                     jobs: [CronJob], tickerStale: Bool,
                     isAnswering: (Conversation) -> Bool = { $0.answering }) -> HomeSummary {
        // 실행 중인 작업을 먼저 빼고 순서를 매긴다(자른 뒤에 빼면 실행 중 작업이 자리를 차지해 실패 줄이 빈다).
        let failing = jobs.filter { $0.failureStreak >= 1 && $0.state != "completed" && !$0.running }
        return HomeSummary(
            unread: unread,
            failingCount: failing.count,
            runningCount: jobs.filter(\.running).count,
            waiting: inboxItems.sorted { $0.createdAt > $1.createdAt },
            recent: Array(conversations.sorted { $0.lastActiveAt > $1.lastActiveAt }.prefix(recentLimit)),
            answering: conversations.filter { $0.archived == 0 && isAnswering($0) }.sorted { $0.lastActiveAt > $1.lastActiveAt },
            attentionJobs: failing.enumerated()
                .sorted { ($0.element.failureStreak, $1.offset) > ($1.element.failureStreak, $0.offset) }
                .map(\.element),
            runningJobs: jobs.filter(\.running),
            tickerStale: tickerStale)
    }
}

/// 홈 입력창에서 채팅으로 넘기는 보내기 요청. id가 달라서 같은 글을 다시 보내도 별개의 요청이다.
struct HomeSendRequest: Equatable, Identifiable {
    enum Target: Equatable {
        case auto               // chat_id 없이 라우팅
        case chat(String)       // 그 대화로
        case newConversation    // 라우팅 없이 새 대화로
    }

    let id = UUID()
    var text: String
    var target: Target
    var attachments: [DraftAttachment] = []

    /// 이 요청을 보낼 화면인가(chatId nil은 새 대화 화면).
    func matches(chatId: String?) -> Bool {
        switch target {
        case .chat(let id): chatId == id
        case .auto, .newConversation: chatId == nil
        }
    }

    @MainActor @discardableResult
    func dispatch(on store: ChatStore) async -> SendOutcome {
        switch target {
        case .auto: await store.send(text: text, attachments: attachments, in: nil)
        case .chat(let id): await store.send(text: text, attachments: attachments, in: id)
        case .newConversation: await store.send(text: text, attachments: attachments, in: nil, route: false)
        }
    }
}

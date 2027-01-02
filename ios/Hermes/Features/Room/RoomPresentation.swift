// 구현 목적: 단체방 화면의 문구·버튼 조건·보낼 곳 판정을 화면에서 떼어 낸 순수 함수. 상태와 결과는 명사형으로 쓴다.
import Foundation

enum RoomPresentation {
    /// 상태 글의 색. 빨강은 쓰지 않는다(삭제·안 읽음 전용).
    enum Tone: Equatable { case accent, warn, muted, text }

    struct Line: Equatable {
        var text: String
        var tone: Tone
    }

    static let noConclusion = "결론 없음"
    static let noMoreOpinions = "추가 의견 없음"
    static let queued = "토론 뒤 전달"
    static let sendFailed = "전송 실패"
    static let runTwiceWarning = "같은 작업이 두 번 실행될 수 있음"
    /// 503: 앱과 서버는 이어져 있으나 서버가 Hermes에 닿지 못한다.
    static let serverOffline = "Hermes 연결 끊김\n잠시 후 다시"
    static let goneDiscussion = "없어진 토론"
    static let attachmentsStay = "첨부는 단체방으로 옮겨지지 않음"
    static let slowServer = "서버 응답 지연"
    static let cannotCreate = "단체방 만들기 불가\n서버에 참여 허용 프로필 설정 필요"
    static let notSeatable = "단체방 참여 불가"
    static let minMembers = 2

    // MARK: - 첫 문장

    /// 대장 글을 그대로 두고 첫 문장만 떼어 크게 보인다. 글이 목록·표·코드로 시작하면 떼지 않는다(first nil).
    /// 굵게·코드·링크 표시 안에서는 끊지 않는다.
    static func split(_ text: String) -> (first: String?, rest: String) {
        let whole = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !whole.isEmpty, !startsWithBlock(whole) else { return (nil, whole) }
        let lineEnd = whole.firstIndex(of: "\n") ?? whole.endIndex
        var line = whole[..<lineEnd]
        if line.first == "#" {
            // 제목 줄로 시작하면 그 줄이 첫 문장이다.
            line = line.drop { $0 == "#" }
            return (line.trimmingCharacters(in: .whitespaces), rest(whole, from: lineEnd))
        }
        var i = line.startIndex
        while i < line.endIndex {
            guard ".!?。！？".contains(line[i]) else { i = line.index(after: i); continue }
            var end = line.index(after: i)
            while end < line.endIndex, ".!?。！？\"'”’」』)*_".contains(line[end]) { end = line.index(after: end) }
            let atBreak = end == line.endIndex || line[end].isWhitespace || "。！？".contains(line[i])
            if atBreak, isBalanced(line[..<end]) { return (String(line[..<end]), rest(whole, from: end)) }
            i = end
        }
        return (line.trimmingCharacters(in: .whitespaces), rest(whole, from: lineEnd))
    }

    private static func rest(_ whole: String, from index: String.Index) -> String {
        whole[index...].trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func startsWithBlock(_ text: String) -> Bool {
        for mark in ["- ", "* ", "+ ", ">", "|", "```", "~~~"] where text.hasPrefix(mark) { return true }
        let digits = text.prefix { $0.isNumber }
        guard !digits.isEmpty else { return false }
        let after = text.dropFirst(digits.count)
        return after.hasPrefix(". ") || after.hasPrefix(") ")
    }

    private static func isBalanced(_ text: Substring) -> Bool {
        text.components(separatedBy: "**").count % 2 == 1
            && text.filter { $0 == "`" }.count % 2 == 0
            && text.filter { $0 == "[" }.count == text.filter { $0 == "]" }.count
            && text.filter { $0 == "(" }.count <= text.filter { $0 == ")" }.count
    }

    // MARK: - 카드

    static func isRunning(_ state: RoomCardState) -> Bool {
        switch state {
        case .approval, .uncertain, .stopping, .question, .concluding, .collecting: true
        case .conclusion, .answer, .noConclusion, .idle: false
        }
    }

    /// 카드 큰 제목. 결론·답·질문·승인은 글 자체가 제목이라 nil.
    static func title(_ card: RoomCard) -> String? {
        switch card.state {
        case .collecting: "의견 모으는 중"
        case .concluding: card.failedCount > 0 ? "일부 실패" : "결론 쓰는 중"
        case .stopping: "중지 확인 중"
        case .uncertain: "실행 여부 불명"
        case .noConclusion: noConclusion
        case .question, .approval, .conclusion, .answer, .idle: nil
        }
    }

    static func reasonText(_ reason: String?) -> String? {
        switch reason {
        case "max_rounds": "토론 한도 도달"
        case "max_messages": "메시지 한도 도달"
        case "no_opinions": "의견 없음"
        case "stopped": "토론 중지"
        case "lead_failed": "대장 결론 실패"
        case "not_called": "대장 호출 없음"
        case "deferred": "보류된 답 있음"
        case "conclude_failed": "결론 요청 실패"
        default: nil
        }
    }

    /// 의견 모으는 카드에만 보이는 임시 결론의 첫 문장. 결론이 오면 없다.
    static func provisionalText(_ card: RoomCard) -> String? {
        guard card.state == .collecting, card.conclusion == nil, let text = card.provisional?.text else { return nil }
        let parts = split(text)
        let first = MarkdownPlain.text(parts.first ?? String(parts.rest.prefix { $0 != "\n" }))
        return first.isEmpty ? nil : first
    }

    static func noteText(_ card: RoomCard) -> String? { card.note == "no_more_opinions" ? noMoreOpinions : nil }

    static func approvalTitle(_ approval: RoomCard.Approval) -> String {
        guard let text = approval.description?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return "명령 실행 확인" }
        return text
    }

    /// 멤버 줄의 둘째 줄.
    static func memberLine(_ member: RoomCard.Member, card: RoomCard, now: Date) -> Line {
        if let task = card.uncertain.first(where: { $0.memberId == member.memberId && $0.kind != .deferred }) {
            return Line(text: taskText(task), tone: .warn)
        }
        if card.state == .stopping, [.waiting, .writing, .slow, .concluding].contains(member.state) {
            return Line(text: "중지 확인 중", tone: .muted)
        }
        switch member.state {
        case .waiting: return Line(text: "차례 대기", tone: .muted)
        case .writing: return Line(text: timed("쓰는 중", since: member.since, now: now), tone: .accent)
        case .slow: return Line(text: timed("응답 지연", since: member.since, now: now), tone: .warn)
        case .concluding: return Line(text: "결론 쓰는 중", tone: .accent)
        case .done: return Line(text: member.line ?? "의견 완료", tone: .text)
        case .passed: return Line(text: "통과", tone: .muted)
        case .failed: return Line(text: member.failure == "usage_limit" ? "사용 한도 도달" : "응답 실패", tone: .warn)
        case .deferred: return Line(text: "답 보류", tone: .warn)
        case .cancelled: return Line(text: "중지", tone: .muted)
        }
    }

    static func taskText(_ task: RoomCard.UncertainTask) -> String {
        switch task.kind {
        case .unknown: "응답 끊김"
        case .deferred: "답 보류"
        case .prepare: "준비 멈춤"
        }
    }

    /// 다시 시도하면 두 번 실행될 수 있는 작업. 보류된 답과 시작 전에 멈춘 작업은 아니다.
    static func mayRunTwice(_ task: RoomCard.UncertainTask) -> Bool { task.kind == .unknown && task.actions.contains(.retry) }

    /// 동작 버튼 위에 누구의 일인지 적을지: 여럿이거나 카드에 멤버 줄이 없을 때.
    static func namesTasks(_ card: RoomCard) -> Bool {
        card.uncertain.count > 1 || card.uncertain.contains { task in !shownMembers(card).contains { $0.memberId == task.memberId } }
    }

    private static func timed(_ text: String, since: String?, now: Date) -> String {
        guard let since, let start = Date(serverTimestamp: since) else { return text }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return seconds < 60 ? "\(text) \(seconds)초" : "\(text) \(seconds / 60)분"
    }

    /// 앞선 토론의 결론을 카드 아래쪽에 함께 보일지: 이어진 토론이 진행 중이거나 결론 없이 끝나도 앞 결론은 사라지지 않는다.
    static func showsPreviousConclusion(_ card: RoomCard) -> Bool {
        guard card.conclusion != nil else { return false }
        return switch card.state {
        case .noConclusion, .answer, .collecting, .concluding, .stopping, .uncertain: true
        case .question, .approval, .conclusion, .idle: false
        }
    }

    /// 접힌 토론 줄의 글. 의견도 통과도 없으면 nil(줄을 두지 않는다). 한 명의 답변은 카드에 다 보이므로 줄이 없다
    /// (앞 토론의 결론이 있으면 그 토론을 열 수 있게 둔다).
    static func discussionLabel(_ card: RoomCard) -> String? {
        guard !card.opinions.isEmpty, card.state != .answer || card.conclusion != nil else { return nil }
        if card.opinionCount == 0 { return "토론 보기" }  // 통과만 있다
        switch card.state {
        case .question where card.members.contains(where: { [.waiting, .writing, .slow].contains($0.state) }): return "의견은 계속 모으는 중"
        case .noConclusion: return "토론 보기"
        case .conclusion: return "토론 \(card.opinionCount)개"
        default: return "의견 \(card.opinionCount)개"
        }
    }

    /// 멤버 줄을 카드에 펼칠지: 결론·질문·승인 카드는 본문이 먼저라 접는다.
    static func shownMembers(_ card: RoomCard) -> [RoomCard.Member] {
        switch card.state {
        case .collecting, .concluding, .stopping, .uncertain, .noConclusion: card.members
        case .answer: card.members.filter { $0.memberId != card.answer?.memberId }
        case .question, .approval, .conclusion, .idle: []
        }
    }

    static func concludeTitle(_ card: RoomCard, leadName: String) -> String {
        card.conclusion == nil ? "\(leadName)에게 결론 요청" : "결론 다시 요청"
    }

    static func conflictText(_ code: String) -> String {
        switch code {
        case "not_paused": "이어 할 토론 없음"
        case "used_up": "이어 하기 횟수 소진"
        case "superseded": "새 글로 토론 종료"
        case "no_longer_pending": "이미 처리된 확인"
        default: "지금은 불가"
        }
    }

    /// 카드 동작(중지·결론·승인 등)이 안 됐을 때.
    static func actionFailureText(_ error: Error) -> String {
        switch error {
        case APIError.roomConflict(let code): conflictText(code)
        case APIError.notFound: "이미 없어진 항목"
        case APIError.server(403): "권한 없음"
        case APIError.server(503): serverOffline
        default: "전송 실패\n연결 확인 필요"
        }
    }

    /// 토론 화면의 한 줄: 의견이나 통과, 또는 내가 쓴 답.
    enum TimelineItem: Identifiable, Equatable {
        case opinion(RoomCard.Opinion)
        case reply(index: Int, RoomCard.Reply)

        var id: String {
            switch self {
            case .opinion(let o): "o\(o.seq)"
            case .reply(let index, _): "r\(index)"
            }
        }
        var at: String {
            switch self {
            case .opinion(let o): o.at
            case .reply(_, let r): r.at
            }
        }
    }

    /// 의견과 내 답을 시간순으로 섞는다. 같은 때면 의견이 먼저다.
    static func timeline(_ card: RoomCard) -> [TimelineItem] {
        let items = card.opinions.map(TimelineItem.opinion) + card.replies.enumerated().map { .reply(index: $0.offset, $0.element) }
        return items.enumerated()
            .sorted { (RoomListMerge.date($0.element.at), $0.offset) < (RoomListMerge.date($1.element.at), $1.offset) }
            .map(\.element)
    }

    // MARK: - 목록 줄

    /// `결론:`은 첫 문장과 함께 흐리게, 진행은 강조색, 사용자 차례는 경고색.
    static func rowLine(_ room: Room) -> Line {
        guard let status = room.status else { return Line(text: "질문 없음", tone: .muted) }
        let name = room.member(status.memberId)?.name
        switch status.state {
        case .collecting: return Line(text: "의견 모으는 중", tone: .accent)
        case .concluding: return Line(text: "결론 쓰는 중", tone: .accent)
        case .question: return Line(text: name.map { "\($0) 질문" } ?? "질문", tone: .warn)
        case .approval: return Line(text: name.map { "\($0) 확인 필요" } ?? "확인 필요", tone: .warn)
        case .uncertain: return Line(text: "실행 여부 불명", tone: .warn)
        case .stopping: return Line(text: "중지 확인 중", tone: .muted)
        case .conclusion: return Line(text: status.text.map { "결론: \(MarkdownPlain.text($0))" } ?? "결론", tone: .muted)
        case .answer: return Line(text: status.text.map { "답변: \(MarkdownPlain.text($0))" } ?? "답변", tone: .muted)
        case .noConclusion: return Line(text: [noConclusion, reasonText(status.reason)].compactMap { $0 }.joined(separator: "  "), tone: .muted)
        case .idle: return Line(text: "질문 없음", tone: .muted)
        }
    }

    // MARK: - 보내기

    static func pendingText(_ state: RoomPending.State) -> String {
        switch state {
        case .waitingTurn: queued
        case .waitingConnection: "연결 대기"
        case .sending: "전송 중"
        case .refused: sendFailed
        }
    }

    /// 방 화면에서 쓴 글이 붙을 카드: 답을 기다리는 질문이 먼저, 아니면 진행 중인 마지막 카드. 없으면 새 질문(nil).
    static func replyTarget(_ cards: [RoomCard]) -> RoomCard? {
        cards.last { $0.state == .question } ?? cards.last.flatMap { isRunning($0.state) ? $0 : nil }
    }

    struct Destination: Equatable {
        var cardId: String?
        var to: String?
    }

    /// 적는 중이면 적기 시작할 때 붙든 곳. inCard: 토론 화면이면 그 카드(끝난 토론도 같은 카드에 이어 쓴다).
    static func destination(_ draft: RoomDraft, cards: [RoomCard], inCard: RoomCard?) -> Destination {
        if let fixed = draft.fixed { return fixed }
        let card = inCard ?? (draft.asNewQuestion ? nil : replyTarget(cards))
        let to: String? = switch draft.recipient {
        case .member(let id): id
        case .everyone: nil
        case nil: card?.state == .question ? card?.ask?.memberId : nil
        }
        return Destination(cardId: card?.cardId, to: to)
    }

    static func placeholder(_ destination: Destination, cards: [RoomCard], room: Room) -> String {
        guard let name = room.member(destination.to)?.name else { return "모두에게" }
        let asking = cards.first { $0.cardId == destination.cardId }.flatMap { $0.state == .question ? $0.ask?.memberId : nil }
        return asking == destination.to ? "\(name)에게 답하기" : "\(name)에게"
    }

    /// `새 질문으로 보내기`를 둘지: 지금 카드에 붙어 갈 글이거나, 새 질문에서 이어 쓸 카드로 되돌릴 수 있을 때.
    static func offersNewQuestion(_ destination: Destination, cards: [RoomCard]) -> Bool {
        destination.cardId != nil || replyTarget(cards) != nil
    }

    /// 방 화면에서 적는 동안 입력창 위에 보이는 받을 곳(적으면 자리 글이 사라진다).
    static func destinationText(_ destination: Destination, cards: [RoomCard], room: Room) -> String {
        let to = placeholder(destination, cards: cards, room: room)
        if destination.cardId == nil { return "새 질문, \(to)" }
        return to.hasSuffix("답하기") ? to : "앞 질문에 이어서, \(to)"
    }

    // MARK: - 받은 때

    static func syncedText(_ iso: String?) -> String? {
        guard let iso, let date = Date(serverTimestamp: iso) else { return nil }
        let time = date.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: Locale(identifier: "ko_KR")))
        return "\(time)까지 받은 내용"
    }

    // MARK: - 방 만들기

    /// 고르기 화면에서 줄을 눌렀을 때의 새 선택. 방에 앉을 수 없는 프로필은 혼자만 고를 수 있다.
    static func toggled(_ selected: [String], _ name: String, seatable: [String], maxMembers: Int) -> [String] {
        if selected.contains(name) { return selected.filter { $0 != name } }
        guard seatable.contains(name), selected.allSatisfy(seatable.contains) else { return [name] }
        return selected.count < maxMembers ? selected + [name] : selected
    }

    /// 목록에서 빠진(꺼짐·지워짐) 프로필을 뺀 선택: 줄이 없어 사용자가 뺄 수 없는 이름이 방에 끼지 않게. 목록을 아직 못 받았으면 그대로.
    static func stillListed(_ selected: [String], profiles: [ProfileSummary]) -> [String] {
        guard !profiles.isEmpty else { return selected }
        let listed = Set(ProfileChat.selectable(profiles).map(ProfileChat.requestName))
        return selected.filter(listed.contains)
    }

    /// 여럿을 고를 수 있는지: 만들 권한이 있고 앉을 수 있는 프로필이 둘 이상.
    static func canPickSeveral(canCreate: Bool, seatable: [String]) -> Bool { canCreate && seatable.count >= minMembers }

    /// name은 프로필 이름을 화면 이름으로 바꾼다.
    static func createFailureText(_ error: Error, name: (String) -> String = { $0 }) -> String {
        switch error {
        case APIError.server(403): "단체방 만들기 불가"
        case APIError.server(503): serverOffline
        case APIError.badRequest(let reason): badRequestText(reason, name: name)
        default: "만들기 실패\n연결 확인 필요"
        }
    }

    static func saveFailureText(_ error: Error, name: (String) -> String = { $0 }) -> String {
        switch error {
        case APIError.roomConflict: "진행 중에는 바꿀 수 없음"
        case APIError.server(403): "다른 서버의 방, 수정 불가"
        case APIError.server(503): serverOffline
        case APIError.notFound: "이미 없어진 항목"
        case APIError.badRequest(let reason): badRequestText(reason, name: name)
        default: "저장 실패\n연결 확인 필요"
        }
    }

    private static func badRequestText(_ reason: String, name: (String) -> String) -> String {
        let prefix = "profile not available: "
        guard reason.hasPrefix(prefix) else { return "입력 확인 필요" }
        return "\(name(String(reason.dropFirst(prefix.count)))) 프로필 참여 불가"
    }
}

/// 방 입력창의 초안. 배치가 바뀌어 화면을 새로 만들어도 이어 쓰게 RoomStore가 들고 있다.
struct RoomDraft: Equatable {
    enum Recipient: Hashable {
        case everyone
        case member(String)
    }
    var text = ""
    /// nil이면 기본: 질문 카드면 질문한 멤버, 아니면 모두.
    var recipient: Recipient?
    /// 진행 중인 카드의 답이 아니라 새 질문으로 보낸다.
    var asNewQuestion = false
    /// 적기 시작할 때 정해진 받을 곳. 적는 사이 카드 상태가 바뀌어도 글이 다른 곳으로 가지 않는다. 비우거나 사용자가 바꾸면 다시 정한다.
    var fixed: RoomPresentation.Destination?

    /// current는 지금 화면에 보이는 받을 곳.
    mutating func write(_ value: String, to current: RoomPresentation.Destination) {
        text = value
        fixed = value.isEmpty ? nil : fixed ?? current
    }

    /// 받는 사람만 바꾼다. 적던 글이 붙을 카드는 그대로다.
    mutating func choose(_ value: Recipient) {
        recipient = value
        guard fixed != nil else { return }
        if case .member(let id) = value { fixed?.to = id } else { fixed?.to = nil }
    }

    mutating func sendAsNewQuestion(_ on: Bool, cards: [RoomCard]) {
        asNewQuestion = on
        fixed = nil
        if !text.isEmpty { fixed = RoomPresentation.destination(self, cards: cards, inCard: nil) }
    }
}

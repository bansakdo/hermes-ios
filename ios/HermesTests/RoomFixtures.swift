// 구현 목적: 단체방 서버 응답 본보기. 단위 테스트가 해석을 검사하고, 캡처 테스트(HermesUITests)의 가짜 서버가 그대로 돌려준다.
// 이름은 모두 지어낸 것이다(Alpha, Beta, Gamma).
import Foundation

enum RoomFixtures {
    typealias JSON = [String: Any]

    static let null = NSNull()

    /// 모든 시각의 기준. 한 응답 안의 차이가 언제 만들어도 같도록 고정한다.
    static let base = Date()

    static func iso(_ secondsAgo: TimeInterval) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSSSSxxx"
        return f.string(from: base.addingTimeInterval(-secondsAgo))
    }

    static func data(_ json: Any) -> Data { (try? JSONSerialization.data(withJSONObject: json)) ?? Data() }

    // MARK: - 조각

    static let members: [JSON] = [
        ["member_id": "m_a", "profile": "default", "handle": "alpha", "name": "Alpha", "is_lead": true, "remote": false],
        ["member_id": "m_b", "profile": "beta", "handle": "beta", "name": "Beta", "is_lead": false, "remote": false],
        ["member_id": "m_c", "profile": null, "handle": "gamma", "name": "Gamma", "is_lead": false, "remote": true],
    ]

    static func room(_ id: String, _ name: String, ago: TimeInterval = 60, status: JSON? = nil, canEdit: Bool = true) -> JSON {
        var room: JSON = ["room_id": id, "name": name, "members": members, "lead_member_id": "m_a", "can_edit": canEdit, "conclusion_by": "relay",
                          "created_at": iso(86_400), "updated_at": iso(ago)]
        if let status { room["status"] = status }
        return room
    }

    static func status(_ state: String, text: String? = nil, member: String? = nil, reason: String? = nil, card: String? = nil) -> JSON {
        ["state": state, "text": text ?? null, "member_id": member ?? null, "reason": reason ?? null, "card_id": card ?? null]
    }

    static func member(_ id: String, _ state: String, line: String? = nil, ago: TimeInterval? = nil, failure: String? = nil) -> JSON {
        ["member_id": id, "state": state, "line": line ?? null, "since": ago.map(iso) ?? null, "failure": failure ?? null]
    }

    static func opinion(_ seq: Int, _ id: String, to: [String] = [], _ text: String?) -> JSON {
        ["seq": seq, "member_id": id, "to": to, "text": text ?? null, "passed": text == nil, "at": iso(600 - Double(seq))]
    }

    static func statement(_ seq: Int, _ id: String, _ text: String) -> JSON {
        ["seq": seq, "member_id": id, "text": text, "at": iso(100)]
    }

    static func pending(_ clientId: String, _ text: String, _ state: String, cancellable: Bool, to: String? = nil) -> JSON {
        ["client_id": clientId, "text": text, "to": to ?? null, "state": state, "cancellable": cancellable]
    }

    static func card(_ id: String, _ state: String, question: String, members: [JSON], opinions: [JSON] = [],
                     actions: (conclude: Bool, continue: Bool, stop: Bool) = (false, false, false), extra: JSON = [:]) -> JSON {
        var card: JSON = [
            "card_id": id, "question": ["text": question, "at": iso(700), "client_id": "q-\(id)"] as JSON, "state": state,
            "reason": null, "note": null, "lead_member_id": "m_a", "members": members, "opinions": opinions,
            "opinion_count": opinions.filter { $0["passed"] as? Bool == false }.count,
            "failed_count": members.filter { $0["state"] as? String == "failed" }.count,
            "conclusion": null, "answer": null, "provisional": null, "ask": null, "approval": null, "uncertain": [JSON](), "replies": [JSON](), "pending": [JSON](),
            "actions": ["conclude": actions.conclude, "continue": actions.continue, "stop": actions.stop], "continues_left": 5,
        ]
        card.merge(extra) { $1 }
        return card
    }

    // MARK: - 상태마다 카드 하나

    static let question = "이번 주에 새 화면을 먼저 낼까요, 오류부터 고칠까요?"
    static let conclusionText = """
    오류를 먼저 고치고, 새 화면은 다음 주에 냅니다. 지금 남은 오류 두 개가 새 화면에서도 똑같이 보입니다.

    - 저장 뒤 목록이 한 번 비어 보임
    - 긴 이름이 **두 줄**로 밀림

    Beta는 화면을 나눠 내자는 의견을 남겼습니다.
    """

    static let opinions: [JSON] = [
        opinion(1, "m_b", "새 화면을 둘로 나눠 먼저 하나만 내면 어떨까요. 기다리는 사람이 많습니다."),
        opinion(2, "m_c", to: ["m_b"], "나눠도 저장 오류는 그대로 보입니다. 오류부터 고치는 편이 안전합니다."),
        opinion(3, "m_b", to: ["m_c"], "그렇다면 오류 두 개만 고치고 바로 이어서 내겠습니다."),
        opinion(4, "m_c", nil),
        opinion(5, "m_a", to: ["m_b", "m_c"], "오류 두 개는 하루면 됩니다."),
    ]

    static let done: [JSON] = [member("m_a", "done", line: "오류 두 개는 하루면 됩니다."),
                               member("m_b", "done", line: "오류 두 개만 고치고 바로 이어서 내겠습니다."), member("m_c", "passed")]

    static var collecting: JSON {
        card("t_collecting", "collecting", question: question,
             members: [member("m_a", "writing", ago: 12), member("m_b", "done", line: "새 화면을 둘로 나눠 먼저 하나만 내면 어떨까요."), member("m_c", "waiting")],
             opinions: [opinions[0]], actions: (false, false, true))
    }
    static var provisional: JSON {
        card("t_provisional", "collecting", question: question,
             members: [member("m_a", "done", line: "오류부터 고치는 쪽입니다."), member("m_b", "writing", ago: 12), member("m_c", "waiting")],
             opinions: [opinion(1, "m_a", "오류부터 고치는 쪽입니다. 다른 의견을 듣고 정하겠습니다.")], actions: (false, false, true),
             extra: ["provisional": statement(1, "m_a", "오류부터 고치는 쪽입니다. 다른 의견을 듣고 정하겠습니다.")])
    }
    static var notCalled: JSON {
        card("t_not_called", "no_conclusion", question: question, members: done, opinions: opinions, actions: (true, false, false),
             extra: ["reason": "not_called"])
    }
    /// 결론이 난 뒤에도 답하지 않은 질문이 남은 카드.
    static var askingAfterConclusion: JSON {
        card("t_ask_after", "question", question: question, members: done, opinions: opinions, actions: (true, false, false),
             extra: ["conclusion": statement(9, "m_a", conclusionText),
                     "ask": ["seq": 3, "member_id": "m_b", "text": "이번 배포에 꼭 들어가야 하는 화면이 있나요?"] as JSON])
    }
    /// 아직 Hermes에 닿지 않은 새 질문: 참여자 없는 카드이고 pending에 질문과 같은 번호가 있다.
    static func undelivered(refused: Bool) -> JSON {
        card("t_undelivered", refused ? "no_conclusion" : "collecting", question: "새 질문", members: [],
             extra: ["pending": [pending("q-t_undelivered", "새 질문", refused ? "refused" : "waiting_connection", cancellable: true)]])
    }
    /// 답을 서버가 거절했다.
    static var refusedReply: JSON {
        var json = noConclusion
        json["pending"] = [pending("refused-1", "금요일까지는 꼭 내고 싶어요.", "refused", cancellable: true)]
        return json
    }
    static var concluding: JSON {
        card("t_concluding", "concluding", question: question,
             members: [member("m_a", "concluding"), member("m_b", "done", line: "오류부터 고치는 데 동의합니다."), member("m_c", "failed", failure: "usage_limit")],
             opinions: [opinions[0]], actions: (false, false, true))
    }
    static var conclusion: JSON {
        card("t_conclusion", "conclusion", question: question, members: done, opinions: opinions,
             extra: ["conclusion": statement(9, "m_a", conclusionText)])
    }
    static var asking: JSON {
        card("t_question", "question", question: question, members: [member("m_a", "waiting"), member("m_b", "done", line: "확인이 필요합니다."), member("m_c", "writing", ago: 30)],
             opinions: Array(opinions.prefix(2)), actions: (false, false, true),
             extra: ["ask": ["seq": 3, "member_id": "m_b", "text": "이번 배포에 꼭 들어가야 하는 화면이 있나요? 없으면 오류만 고쳐 내겠습니다."] as JSON])
    }
    static var queued: JSON {
        card("t_queued", "collecting", question: question,
             members: [member("m_a", "waiting"), member("m_b", "done", line: "새 화면을 둘로 나누는 쪽입니다."), member("m_c", "writing", ago: 48)],
             opinions: [opinions[0]], actions: (false, false, true),
             extra: ["replies": [["text": "급한 요청은 없어요.", "at": iso(300), "to": null, "client_id": "sent-1"] as JSON],
                     "pending": [pending("wait-1", "금요일까지는 꼭 내고 싶어요.", "waiting_turn", cancellable: true)]])
    }
    static var approval: JSON {
        card("t_approval", "approval", question: "지난 배포 기록을 정리해 주세요.", members: [member("m_a", "waiting"), member("m_b", "writing", ago: 20), member("m_c", "waiting")],
             actions: (false, false, true),
             extra: ["approval": ["member_id": "m_b", "task_id": "task-1", "execution_generation": 2, "request_id": "req-1",
                                  "command": "git log --oneline -20", "description": "최근 배포 기록 읽기"] as JSON])
    }
    static var answer: JSON {
        card("t_answer", "answer", question: "회의록은 어디에 두나요?",
             members: [member("m_a", "done", line: "공용 폴더의 회의록 칸에 둡니다."), member("m_b", "passed"), member("m_c", "failed", failure: "usage_limit")],
             opinions: [opinion(1, "m_a", "공용 폴더의 회의록 칸에 둡니다. 날짜를 앞에 붙이면 순서대로 모입니다."), opinion(2, "m_b", nil)],
             extra: ["answer": statement(1, "m_a", "공용 폴더의 회의록 칸에 둡니다. 날짜를 앞에 붙이면 순서대로 모입니다.")])
    }
    /// 앞 토론은 결론이 났고, 이어진 토론은 보류된 답 때문에 결론 없이 끝났다.
    static var previousConclusion: JSON {
        var json = deferred
        json["conclusion"] = statement(9, "m_a", conclusionText)
        json["replies"] = [["text": "금요일까지 되나요?", "at": iso(90), "to": null, "client_id": "sent-2"] as JSON]
        return json
    }
    /// 앞 토론은 결론이 났고, 이어진 토론에서는 한 명만 답했다.
    static var answerAfterConclusion: JSON {
        var json = previousConclusion
        json["state"] = "answer"
        json["reason"] = null
        json["members"] = [member("m_a", "passed"), member("m_b", "done", line: "금요일까지 됩니다."), member("m_c", "deferred")]
        json["opinions"] = opinions + [["seq": 10, "member_id": "m_b", "to": [String](), "text": "금요일까지 됩니다. 오류 두 개만 남았습니다.", "passed": false, "at": iso(60)] as JSON]
        json["opinion_count"] = 5
        json["answer"] = ["seq": 10, "member_id": "m_b", "text": "금요일까지 됩니다. 오류 두 개만 남았습니다.", "at": iso(60)] as JSON
        return json
    }
    /// 한 명만 답했고 다른 한 명의 답은 보류됐다.
    static var answerWithDeferred: JSON {
        var json = answer
        json["card_id"] = "t_answer_deferred"
        json["members"] = [member("m_a", "done", line: "공용 폴더의 회의록 칸에 둡니다."), member("m_b", "passed"), member("m_c", "deferred")]
        json["uncertain"] = [task("m_c", "deferred", ["retry"])]
        return json
    }
    static var noConclusion: JSON {
        card("t_none", "no_conclusion", question: question, members: done, opinions: opinions, actions: (true, true, false),
             extra: ["reason": "max_rounds"])
    }
    static var continuedNothing: JSON {
        card("t_nothing", "no_conclusion", question: question, members: done, opinions: opinions, actions: (true, false, false),
             extra: ["reason": "max_rounds", "note": "no_more_opinions", "continues_left": 4])
    }
    static var stopping: JSON {
        card("t_stopping", "stopping", question: question, members: [member("m_a", "cancelled"), member("m_b", "writing", ago: 8), member("m_c", "cancelled")])
    }
    static var uncertain: JSON {
        card("t_uncertain", "uncertain", question: "점검 결과를 표로 적어 주세요.", members: [member("m_a", "done", line: "표 틀을 만들었습니다."), member("m_b", "writing", ago: 200), member("m_c", "waiting")],
             opinions: [opinion(1, "m_a", "표 틀을 만들었습니다.")],
             extra: ["uncertain": [task("m_b", "unknown", ["discard"])]])
    }
    static func task(_ member: String, _ kind: String, _ actions: [String]) -> JSON {
        ["member_id": member, "task_id": "task-9", "execution_generation": 1, "kind": kind, "actions": actions]
    }
    /// 보류된 답이 남아 자동 결론을 내지 않은 카드.
    static var deferred: JSON {
        card("t_deferred", "no_conclusion", question: question, members: [done[0], done[1], member("m_c", "deferred")], opinions: opinions,
             actions: (true, false, false), extra: ["reason": "deferred", "uncertain": [task("m_c", "deferred", ["retry"])]])
    }
    static var slow: JSON {
        card("t_slow", "collecting", question: question,
             members: [member("m_a", "done", line: "오류부터 고칩니다."), member("m_b", "slow", ago: 130), member("m_c", "waiting")], opinions: [opinion(1, "m_a", "오류부터 고칩니다.")],
             actions: (false, false, true),
             extra: ["pending": [pending("wait-2", "금요일까지는 꼭 내고 싶어요.", "waiting_connection", cancellable: true)]])
    }
    /// 상태마다 하나씩.
    static var allStates: [JSON] {
        [approval, uncertain, stopping, asking, concluding, collecting, conclusion, answer, noConclusion]
    }

    // MARK: - 응답 전체

    struct Entry {
        let room: JSON
        let cards: [JSON]
        var stale = false
    }

    static var entries: [Entry] {
        [
            Entry(room: room("r_collecting", "화면 개편", ago: 40, status: status("collecting", card: "t_collecting")), cards: [answer, collecting]),
            Entry(room: room("r_question", "배포 순서", ago: 300, status: status("question", member: "m_b", card: "t_question")), cards: [asking]),
            Entry(room: room("r_conclusion", "주간 계획", ago: 900,
                             status: status("conclusion", text: "오류를 먼저 고치고, 새 화면은 다음 주에 냅니다.", card: "t_conclusion")), cards: [conclusion]),
            Entry(room: room("r_queued", "일정 조율", ago: 1_200, status: status("collecting", card: "t_queued")), cards: [queued]),
            Entry(room: room("r_approval", "기록 정리", ago: 1_500, status: status("approval", member: "m_b", card: "t_approval")), cards: [approval]),
            Entry(room: room("r_answer", "자료 위치", ago: 2_000, status: status("answer", text: "공용 폴더의 회의록 칸에 둡니다.", card: "t_answer")), cards: [answer]),
            Entry(room: room("r_none", "화면 이름", ago: 2_400, status: status("no_conclusion", reason: "max_rounds", card: "t_none")), cards: [noConclusion]),
            Entry(room: room("r_nothing", "색 고르기", ago: 2_600, status: status("no_conclusion", reason: "max_rounds", card: "t_nothing")), cards: [continuedNothing]),
            Entry(room: room("r_uncertain", "점검 표", ago: 2_800, status: status("uncertain", card: "t_uncertain")), cards: [uncertain]),
            Entry(room: room("r_partial", "문구 검토", ago: 3_200, status: status("concluding", card: "t_concluding")), cards: [concluding]),
            Entry(room: room("r_stopping", "알림 정리", ago: 3_600, status: status("stopping", card: "t_stopping")), cards: [stopping]),
            Entry(room: room("r_provisional", "첫 화면", ago: 3_800, status: status("collecting", card: "t_provisional")), cards: [provisional]),
            Entry(room: room("r_not_called", "버튼 위치", ago: 3_850, status: status("no_conclusion", reason: "not_called", card: "t_not_called")), cards: [notCalled]),
            Entry(room: room("r_ask_after", "배포 날짜", ago: 3_900, status: status("question", member: "m_b", card: "t_ask_after")), cards: [askingAfterConclusion]),
            Entry(room: room("r_deferred", "글자 크기", ago: 3_950, status: status("no_conclusion", reason: "deferred", card: "t_deferred")), cards: [deferred]),
            Entry(room: room("r_answer_deferred", "파일 이름", ago: 3_960, status: status("answer", text: "공용 폴더의 회의록 칸에 둡니다.", card: "t_answer_deferred")), cards: [answerWithDeferred]),
            Entry(room: room("r_slow", "서버 점검", ago: 4_000, status: status("collecting", card: "t_slow")), cards: [slow], stale: true),
        ]
    }

    static func envelope(rooms: [JSON]? = nil, available: Bool = true, reason: String? = nil, canCreate: Bool = true,
                         seatable: [String] = ["default", "beta", "delta"]) -> JSON {
        ["available": available, "reason": reason ?? null, "synced_at": iso(5), "can_create": canCreate, "seatable": seatable,
         "max_members": 6, "rooms": rooms ?? entries.map(\.room)]
    }

    static func detail(_ entry: Entry) -> JSON {
        var room = entry.room
        room["status"] = nil
        return ["room": room, "cards": entry.cards, "stale": entry.stale, "synced_at": iso(entry.stale ? 180 : 2)]
    }
}

// 구현 목적: 대화별 메시지 창(최대 max개)의 정책·상태·자르기 경계를 순수 값으로 둔다. ChatStore가 이 규칙으로
// messages[chatId]를 서버의 [floor, ceiling] created_at 구간과 빈틈 없이 맞춘다(spec §4.1–4.2).
// 디자인 패턴: 순수 값 타입 + 정적 함수(부수 효과 없음)라 단위 테스트로 경계 규칙을 그대로 검증한다.
import Foundation

/// 창 크기 규칙(메시지 수 기준). max를 넘으면 keep 근처까지 자르고, 앵커 앞뒤 protect개는 자르지 않는다.
/// page는 떠날 때 남길 최신 개수(shrinkOnLeave).
struct ChatWindowPolicy: Equatable {
    let max: Int
    let keep: Int
    let page: Int
    let protect: Int

    static let standard = ChatWindowPolicy(max: 300, keep: 200, page: 50, protect: 60)
    static let environmentKey = "HERMES_UITEST_WINDOW"

    /// DEBUG에서 `HERMES_UITEST_WINDOW=max,keep,page`가 있으면 그 값(UI 테스트가 자르기를 재현한다).
    /// protect는 keep의 절반을 넘지 않게 줄인다(작은 창에서 60이면 앞뒤를 다 지켜 자를 곳이 없다).
    /// 값이 틀리면(숫자 아님, keep > max 등) standard.
    static func fromEnvironment(_ environment: [String: String] = ProcessInfo.processInfo.environment) -> ChatWindowPolicy {
        #if DEBUG
        guard let raw = environment[environmentKey] else { return .standard }
        let parts = raw.split(separator: ",").map { Int($0.trimmingCharacters(in: .whitespaces)) }
        guard parts.count == 3, let max = parts[0], let keep = parts[1], let page = parts[2],
              keep > 0, keep <= max, page > 0 else { return .standard }
        return ChatWindowPolicy(max: max, keep: keep, page: page, protect: Swift.min(standard.protect, keep / 2))
        #else
        return .standard
        #endif
    }
}

/// 한 대화의 창 상태. 창 = [floor, ceiling] created_at 구간의 빈틈 없는 현재 상태.
/// floor: 첫 행 created_at(nil = 아직 없음). ceiling: 마지막 행 created_at, nil = 최신까지 붙어 있음.
/// windowed: 서버가 has_older/has_newer를 준다(구 서버면 false: 자르기·after·around 없이 예전처럼).
struct ChatWindow: Equatable {
    var floor: String?
    var ceiling: String?
    var hasOlder: Bool
    var hasNewer: Bool
    var windowed: Bool
}

extension ChatWindow {
    /// 최신·around 페이지로 새 창. 구 서버(플래그 nil)는 꽉 찬 페이지면 더 오래된 기록이 있다고 본다.
    init(page: MessagesPage, pageSize: Int) {
        let first = page.messages.first?.createdAt
        let last = page.messages.last?.createdAt
        let newer = page.hasNewer ?? false
        self.init(floor: first, ceiling: newer ? last : nil,
                  hasOlder: page.hasOlder ?? (page.messages.count >= pageSize),
                  hasNewer: newer, windowed: page.hasOlder != nil)
    }

    /// before 페이지를 위에 붙였다. 아래 끝(ceiling·hasNewer)은 그대로.
    mutating func extendOlder(with page: MessagesPage, pageSize: Int) {
        if let first = page.messages.first?.createdAt { floor = first }
        hasOlder = page.hasOlder ?? (page.messages.count >= pageSize)
    }

    /// after 페이지를 아래에 붙였다. 서버가 더 새것이 없다고 하면(또는 빈 페이지) 최신까지 붙는다.
    mutating func extendNewer(with page: MessagesPage) {
        if page.hasNewer == true, let last = page.messages.last?.createdAt {
            ceiling = last
            hasNewer = true
        } else {
            ceiling = nil
            hasNewer = false
        }
    }

    /// 자른 뒤 남은 행으로 끝을 옮긴다: 위를 잘랐으면 floor 이동·hasOlder, 아래를 잘랐으면 ceiling 설정·hasNewer.
    mutating func trimmed(to kept: [ChatMessage], top: Bool, bottom: Bool) {
        let confirmed = kept.filter { !$0.isLocal && !$0.isQueued }
        if top, let first = confirmed.first?.createdAt {
            floor = first
            hasOlder = true
        }
        if bottom, let last = confirmed.last?.createdAt {
            ceiling = last
            hasNewer = true
        }
    }

    /// upsert(WS·since·POST)가 이 행을 창에 넣어도 되는가. 이미 창에 있는 행(known)의 갱신은 언제나 받는다.
    /// 처음 보는 행이 floor 앞(hasOlder)이거나 ceiling 뒤(hasNewer)면 버린다: 그 구간은 나중에 before/after가 준다.
    func admits(_ m: ChatMessage, known: Bool) -> Bool {
        guard windowed, !known else { return true }
        if hasOlder, let floor, m.createdAt < floor { return false }
        if hasNewer, let ceiling, m.createdAt > ceiling { return false }
        return true
    }
}

/// 창 자르기 경계(spec §4.1). messages는 ChatStore.ordered 순서(확인된 행 created_at 순 → 대기 → 로컬).
/// 창의 한쪽 끝: 더 옛 쪽(위)·더 새 쪽(아래).
enum ChatWindowEdge {
    case older, newer
}

enum ChatWindowTrim {
    /// max를 넘으면 앵커에서 먼 쪽 끝(following이면 언제나 위)을 keep 근처까지 자를 개수.
    /// 경계: (a) 확인된 질문(user) 바로 앞, 범위 안에 없으면 (b) created_at이 바뀌는 곳. 같은 created_at 형제 사이는
    /// 자르지 않는다(서버 before/after가 엄격 비교라 형제를 건너뛰지 않게). 앵커 앞뒤 protect개와
    /// 내 로컬·대기 메시지(isLocal, isQueued)는 자르지 않는다. 앵커가 없거나 목록에 없으면 마지막 행이 앵커.
    /// 아래 자르기의 dropBottom은 맨 끝 내 메시지들 바로 앞에서 버릴 확인된 행 수다: 끝에 실패·대기 메시지가 있어도 그 위를
    /// 자르고 내 메시지는 남긴다(남는 행은 kept(_:cut:)).
    ///
    /// fetched: 방금 그쪽 페이지를 받아 붙였다. 사용자가 그쪽으로 가는 중이니 받은 페이지는 자르지 않고 반대쪽만 자른다
    /// (앵커가 창의 반대쪽 절반에 있어도. 받은 페이지를 버리면 창 끝이 그대로라 목록이 그쪽을 다시 묻지 않는다).
    /// 반대쪽을 보호 범위에 들어가지 않고는 자를 수 없으면 자르지 않는다: max는 한 페이지까지 넘길 수 있다(멈춘 뒤 자른다).
    static func cut(_ messages: [ChatMessage], keepingAround anchorId: String?, policy: ChatWindowPolicy,
                    following: Bool, fetched: ChatWindowEdge? = nil) -> (dropTop: Int, dropBottom: Int) {
        let n = messages.count
        guard n > policy.max, n > 1 else { return (0, 0) }
        let anchor = anchorId.flatMap { id in messages.firstIndex { $0.id == id } } ?? n - 1
        if following { return (topCut(messages, anchor: anchor, policy: policy), 0) }
        if let fetched {
            return fetched == .newer ? (topCut(messages, anchor: anchor, policy: policy), 0)
                : (0, bottomCut(messages, anchor: anchor, policy: policy))
        }
        // 먼 쪽부터. 그쪽에 자를 곳이 없으면(보호·로컬·형제) 다른 쪽을 본다.
        if anchor >= n - 1 - anchor {
            let top = topCut(messages, anchor: anchor, policy: policy)
            return top > 0 ? (top, 0) : (0, bottomCut(messages, anchor: anchor, policy: policy))
        }
        let bottom = bottomCut(messages, anchor: anchor, policy: policy)
        return bottom > 0 ? (0, bottom) : (topCut(messages, anchor: anchor, policy: policy), 0)
    }

    /// 자른 뒤 남는 행: 위 dropTop개와, 맨 끝 내 로컬·대기 행들 바로 앞의 확인된 행 dropBottom개를 뺀다(내 행은 늘 남는다).
    static func kept(_ messages: [ChatMessage], cut: (dropTop: Int, dropBottom: Int)) -> [ChatMessage] {
        let tail = mineStart(messages)
        return Array(messages[cut.dropTop..<(tail - cut.dropBottom)]) + Array(messages[tail...])
    }

    /// 맨 끝에 이어진 내 로컬·대기 행의 첫 인덱스(없으면 count). ChatStore.ordered가 그 행들을 끝에 둔다.
    static func mineStart(_ m: [ChatMessage]) -> Int {
        var i = m.count
        while i > 0, preserved(m[i - 1]) { i -= 1 }
        return i
    }

    /// 자를 자리 p(p-1과 p 사이)가 형제를 가르지 않는가: 둘 다 확인된 행이고 created_at이 다르다.
    private static func isBoundary(_ m: [ChatMessage], _ p: Int) -> Bool {
        guard p > 0, p < m.count else { return false }
        let a = m[p - 1], b = m[p]
        return !preserved(a) && !preserved(b) && a.createdAt != b.createdAt
    }

    private static func isQuestion(_ m: ChatMessage) -> Bool { m.role == .user && !preserved(m) }
    private static func preserved(_ m: ChatMessage) -> Bool { m.isLocal || m.isQueued }

    /// 위에서 버릴 개수(= 남는 첫 행 인덱스 p).
    private static func topCut(_ m: [ChatMessage], anchor: Int, policy: ChatWindowPolicy) -> Int {
        let n = m.count
        let firstPreserved = m.firstIndex(where: preserved) ?? n
        let limit = Swift.min(anchor - policy.protect, firstPreserved - 1, n - 1)
        guard limit >= 1 else { return 0 }
        let desired = n - policy.keep
        let lo = Swift.max(1, n - policy.max)
        return pick(m, in: 1...limit, preferred: lo...Swift.max(lo, limit), desired: desired, fallbackLargest: true)
    }

    /// 아래에서 버릴 확인된 행 수. 맨 끝 내 메시지들(tail…)은 남기고 그 앞을 자른다: 남는 행 = [0, j) + 맨 끝 내 메시지,
    /// 버리는 행 = [j, tail). 내 메시지가 그 위에도 끼어 있으면(순서상 없다) 그 아래만 자른다.
    private static func bottomCut(_ m: [ChatMessage], anchor: Int, policy: ChatWindowPolicy) -> Int {
        let tail = mineStart(m)
        let mine = m.count - tail
        let lastPreserved = m[..<tail].lastIndex(where: preserved) ?? -1
        let lower = Swift.max(anchor + policy.protect + 1, lastPreserved + 1, 1)
        guard lower <= tail - 1 else { return 0 }
        let hi = Swift.min(policy.max - mine, tail - 1)
        let j = pick(m, in: lower...(tail - 1), preferred: lower...Swift.max(lower, hi), desired: policy.keep - mine,
                     fallbackLargest: false)
        return j > 0 ? tail - j : 0
    }

    /// 경계 고르기: preferred 범위(결과가 max 이하) 안의 질문 앞 → 그 안의 created_at 변경점(목표에 가장 가까운 것) →
    /// 그래도 없으면 allowed 안에서 가장 많이 줄이는 질문 앞·변경점. 하나도 없으면 0(자르지 않음).
    /// fallbackLargest: 위 자르기는 큰 p가, 아래 자르기는 작은 j가 더 많이 줄인다.
    private static func pick(_ m: [ChatMessage], in allowed: ClosedRange<Int>, preferred: ClosedRange<Int>,
                             desired: Int, fallbackLargest: Bool) -> Int {
        let question = { (p: Int) in isQuestion(m[p]) }
        let points = allowed.filter { isBoundary(m, $0) }
        guard !points.isEmpty else { return 0 }
        let inRange = points.filter { preferred.contains($0) }
        func nearest(_ c: [Int]) -> Int? {
            // 같은 거리면 더 많이 줄이는 쪽.
            c.min { a, b in
                let da = abs(a - desired), db = abs(b - desired)
                return da != db ? da < db : (fallbackLargest ? a > b : a < b)
            }
        }
        if let p = nearest(inRange.filter(question)) ?? nearest(inRange) { return p }
        let questions = points.filter(question)
        let pool = questions.isEmpty ? points : questions
        return (fallbackLargest ? pool.max() : pool.min()) ?? 0
    }
}

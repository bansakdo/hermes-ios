// 구현 목적: 편지함 칩(전체·안 읽음·확인 필요·오류 분석·작업 결과)·작업별·검색 거르기와 개수를 순수 함수로 정한다.
// 규칙: 세 조건은 함께 쓴다. 칩 개수는 작업 거르기를 따르고 검색은 따르지 않는다. 작업 메뉴 개수는 고른 칩을 따른다.
// `확인 필요`는 아직 답하지 않은 승인·질문 프롬프트가 달린 항목이다(열림 여부는 스토어의 최신 프롬프트로 판단).
import Foundation

enum InboxChip: String, CaseIterable, Identifiable {
    case all, unread, needsAction, incident, cron

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "전체"
        case .unread: "안 읽음"
        case .needsAction: "확인 필요"
        case .incident: "오류 분석"
        case .cron: "작업 결과"
        }
    }

    /// 이 칩에 항목이 없을 때 문구(명사형).
    var emptyText: String {
        switch self {
        case .all: "항목 없음"
        case .unread: "안 읽은 항목 없음"
        case .needsAction: "확인 필요 항목 없음"
        case .incident: "오류 분석 없음"
        case .cron: "작업 결과 없음"
        }
    }

    func contains(_ item: InboxItem, isOpen: Bool) -> Bool {
        switch self {
        case .all: true
        case .unread: item.readAt == nil
        case .needsAction: isOpen
        case .incident: item.kind == "incident"
        case .cron: item.kind == "cron"
        }
    }
}

/// 작업별 메뉴의 한 줄.
struct InboxJobOption: Equatable, Identifiable {
    let id: String
    let name: String
    let count: Int
}

enum InboxFilter {
    static let emptyInboxText = "편지함 비어 있음"
    static let noResultsText = "검색 결과 없음"
    static let emptyJobText = "이 작업의 항목 없음"

    /// 검색어 정리: 앞뒤 공백을 빼고 NFC로 맞춘다(자모가 나뉜 한글 입력도 같은 글자로 찾는다).
    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines).precomposedStringWithCanonicalMapping
    }

    /// 한글을 조합하는 중인지: 검색어가 낱자모(ㄱ-ㅎ·ㅏ-ㅣ, 조합용 자모)로 끝나면 아직 글자가 완성되지 않은 것으로 본다.
    /// 그동안은 지난 결과를 그대로 두어 `검색 결과 없음`이 잠깐 번쩍이지 않게 한다.
    static func isComposing(_ query: String) -> Bool {
        guard let last = normalized(query).unicodeScalars.last else { return false }
        return (0x3131...0x318E).contains(last.value) || (0x1100...0x11FF).contains(last.value)
    }

    /// 거르기에 반영하기 전에 기다릴 시간: 지우면 바로, 치는 중이면 150ms, 한글 조합 중이면 700ms(낱자모만으로 찾고 싶을 때를 위해 결국은 반영한다).
    static func applyDelay(for query: String) -> Duration {
        if normalized(query).isEmpty { return .zero }
        return isComposing(query) ? .milliseconds(700) : .milliseconds(150)
    }

    /// 제목·본문(마크다운 기호를 뺀 글과 원문)에서 대소문자 없이 찾는다. 빈 검색어는 모두 맞는다.
    static func matches(_ item: InboxItem, query: String) -> Bool {
        let q = normalized(query)
        guard !q.isEmpty else { return true }
        func has(_ text: String) -> Bool { text.range(of: q, options: [.caseInsensitive]) != nil }
        return has(item.title) || has(MarkdownPlain.text(item.body)) || has(item.body)
    }

    static func apply(_ items: [InboxItem], chip: InboxChip, job: String?, query: String,
                      isOpen: (InboxItem) -> Bool) -> [InboxItem] {
        items.filter { item in
            chip.contains(item, isOpen: isOpen(item))
                && (job == nil || item.sourceJob == job)
                && matches(item, query: query)
        }
    }

    /// 칩마다 개수. 작업 거르기는 따르고 검색은 따르지 않는다.
    static func counts(_ items: [InboxItem], job: String?, isOpen: (InboxItem) -> Bool) -> [InboxChip: Int] {
        var result = Dictionary(uniqueKeysWithValues: InboxChip.allCases.map { ($0, 0) })
        for item in items where job == nil || item.sourceJob == job {
            let open = isOpen(item)
            for chip in InboxChip.allCases where chip.contains(item, isOpen: open) { result[chip, default: 0] += 1 }
        }
        return result
    }

    /// 항목을 보낸 작업들. 개수는 고른 칩 안에서 세고, 고른 칩에 항목이 없는 작업은 뺀다(골라도 빈 목록이라서). 순서는 항목이 많은 작업부터(같으면 이름순).
    /// 이름은 작업 목록에서 찾고, 모르는 작업(지워졌거나 목록을 아직 못 받음)은 그 작업의 최근 항목 제목.
    static func jobOptions(_ items: [InboxItem], chip: InboxChip, isOpen: (InboxItem) -> Bool,
                           jobName: (String) -> String?) -> [InboxJobOption] {
        var order: [String] = []
        var total: [String: Int] = [:]
        var inChip: [String: Int] = [:]
        var names: [String: String?] = [:]
        // 최근 항목 제목은 이름을 모르는 작업에만 필요하다(시각 해석은 그 작업 항목에만 한다).
        var latest: [String: (at: Date, title: String)] = [:]
        for item in items {
            guard let job = item.sourceJob, !job.isEmpty else { continue }
            if total[job] == nil {
                order.append(job)
                names[job] = jobName(job)
            }
            total[job, default: 0] += 1
            if chip.contains(item, isOpen: isOpen(item)) { inChip[job, default: 0] += 1 }
            if names[job] ?? nil == nil {
                let at = Date(serverTimestamp: item.createdAt) ?? .distantPast
                if latest[job].map({ at > $0.at }) ?? true { latest[job] = (at, item.title) }
            }
        }
        return order
            .filter { (inChip[$0] ?? 0) > 0 }
            .map { InboxJobOption(id: $0, name: (names[$0] ?? nil) ?? latest[$0]?.title ?? $0, count: inChip[$0] ?? 0) }
            .sorted { (total[$0.id] ?? 0, $1.name) > (total[$1.id] ?? 0, $0.name) }
    }

    /// 거른 결과가 비었을 때 문구. 편지함 자체가 비었으면 그 문구, 검색 중이면 `검색 결과 없음`.
    static func emptyText(chip: InboxChip, job: String?, query: String, totalItems: Int) -> String {
        if totalItems == 0 { return emptyInboxText }
        if !normalized(query).isEmpty { return noResultsText }
        // 작업만 골랐으면(전체 칩) 그 작업 문구, 칩도 골랐으면 칩 문구(예: 작업 결과 없음).
        if job != nil && chip == .all { return emptyJobText }
        return chip.emptyText
    }

    /// 검색 중 목록 아래 줄: `<칩 이름> 중 N개`.
    static func resultCountText(chip: InboxChip, count: Int) -> String { "\(chip.title) 중 \(count)개" }
}

/// 검색 결과 기억: 검색어와 항목(id·제목·본문 길이)이 같으면 지난번 맞은 id를 돌려준다.
/// 검색칸 입력·읽음 표시 등으로 화면이 다시 그려져도 본문 전체 검색을 되풀이하지 않는다. 칩·작업 거르기는 싸서 매번 한다.
@MainActor
final class InboxSearchMemo {
    private var key: Int?
    private var ids: Set<String> = []
    private(set) var computeCount = 0

    func apply(_ items: [InboxItem], chip: InboxChip, job: String?, query: String,
               isOpen: (InboxItem) -> Bool) -> [InboxItem] {
        let q = InboxFilter.normalized(query)
        let matched = q.isEmpty ? nil : matchingIDs(items, query: q)
        return items.filter { item in
            chip.contains(item, isOpen: isOpen(item))
                && (job == nil || item.sourceJob == job)
                && (matched?.contains(item.id) ?? true)
        }
    }

    private func matchingIDs(_ items: [InboxItem], query: String) -> Set<String> {
        var hasher = Hasher()
        hasher.combine(query)
        for item in items {
            hasher.combine(item.id)
            hasher.combine(item.title)
            hasher.combine(item.body.utf8.count)
        }
        let k = hasher.finalize()
        if k != key {
            key = k
            ids = Set(items.lazy.filter { InboxFilter.matches($0, query: query) }.map(\.id))
            computeCount += 1
        }
        return ids
    }
}

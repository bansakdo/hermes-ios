// 구현 목적: 편지함에서 연달아 온 같은 알림(오류 분석·작업 결과·게이트웨이 알림)을 한 줄로 묶는다. 화면과 떨어진 순수 함수다.
// 규칙: 지금 보이는 목록(칩·작업·검색을 거친 최신순)에서 바로 붙어 있고 종류·제목·작업이 모두 같으면 같은 묶음이다.
// 응답이 필요한 항목(승인·질문·메모리 등, 프롬프트가 달린 항목)은 언제나 혼자다. 개수는 항목 수로 센다(칩·선택 개수와 같다).
import Foundation

/// 목록의 한 줄: 항목 하나 또는 연달아 온 같은 알림 묶음. items는 최신순, id는 가장 최근 항목 id.
struct InboxEntry: Identifiable, Equatable {
    let items: [InboxItem]

    init(items: [InboxItem]) {
        precondition(!items.isEmpty, "빈 묶음")
        self.items = items
    }

    init(_ item: InboxItem) { self.init(items: [item]) }

    var id: String { items[0].id }
    var isGroup: Bool { items.count > 1 }
    var count: Int { items.count }
    var ids: [String] { items.map(\.id) }
    var latest: InboxItem { items[0] }
    var earliest: InboxItem { items[items.count - 1] }
    /// 하나라도 안 읽었으면 안 읽음(안 읽음 점·굵은 제목·배지 색).
    var hasUnread: Bool { items.contains { $0.readAt == nil } }
}

/// 편지함 내비게이션 값. 항목 상세(id)와 묶음 상세를 구별한다.
enum InboxRoute: Hashable {
    case item(String)
    case group(InboxGroupRoute)

    /// 목록 한 줄을 누르면 갈 곳: 묶음이면 묶음 상세, 한 개면 지금처럼 그 항목 상세.
    static func `for`(_ entry: InboxEntry, chip: InboxChip, job: String?, query: String) -> InboxRoute {
        entry.isGroup ? .group(InboxGroupRoute(ids: entry.ids, chip: chip, job: job, query: query)) : .item(entry.id)
    }
}

/// 묶음 상세로 갈 때의 값: 연 순간의 항목 id와 그때의 거르기. 상세는 이 값으로 묶음을 다시 찾아 새 알림도 보인다.
struct InboxGroupRoute: Hashable {
    var ids: [String]
    var chip: InboxChip
    var job: String?
    var query: String
}

enum InboxGrouping {
    static let groupedKinds: Set<String> = ["incident", "cron", "notice"]
    /// 상세 발생 기록에서 처음 보이는 개수. 나머지는 `+ N회 더 보기`로 펼친다.
    static let historyPreviewCount = 5
    static let fullReportText = "보고서 전체 보기 ›"

    /// 묶을 수 있는 항목: 묶는 종류이고 프롬프트(응답 대기)가 달리지 않은 것.
    static func groupable(_ item: InboxItem) -> Bool { groupedKinds.contains(item.kind) && item.prompt == nil }

    static func sameAlert(_ a: InboxItem, _ b: InboxItem) -> Bool {
        groupable(a) && groupable(b) && a.kind == b.kind && a.title == b.title && a.sourceJob == b.sourceJob
    }

    /// 보이는 목록(최신순)을 묶는다. 순서는 그대로 두고 바로 붙은 같은 알림만 하나로 모은다.
    static func group(_ items: [InboxItem]) -> [InboxEntry] {
        var result: [InboxEntry] = []
        var run: [InboxItem] = []
        for item in items {
            if let last = run.last, !sameAlert(last, item) {
                result.append(InboxEntry(items: run))
                run = []
            }
            run.append(item)
        }
        if !run.isEmpty { result.append(InboxEntry(items: run)) }
        return result
    }

    /// 열린 묶음 상세가 보일 묶음: 연 순간의 항목(`ids`)은 거르기에서 빠져도(예: `안 읽음` 칩에서 읽음) 남기고,
    /// 그 밖에는 지금 보이는 항목(`visible`)만으로 다시 묶어 그 항목들이 든 묶음을 찾는다. 새 알림이 붙으면 함께 보인다.
    static func entry(containing ids: Set<String>, in items: [InboxItem], visible: Set<String>) -> InboxEntry? {
        let list = items.filter { ids.contains($0.id) || visible.contains($0.id) }
        return group(list).first { $0.items.contains { ids.contains($0.id) } }
    }

    /// 상세를 열 때 읽음으로 바꿀 항목: 안 읽은 것 중 이 화면에서 아직 시도하지 않은 것(실패해도 되풀이하지 않는다).
    static func idsToMarkRead(_ entry: InboxEntry, attempted: Set<String>) -> [String] {
        entry.items.filter { $0.readAt == nil && !attempted.contains($0.id) }.map(\.id)
    }

    /// 묶음에서 지울 수 있는 항목(답을 기다리는 항목은 남긴다).
    static func deletableIds(_ entry: InboxEntry, canDelete: (InboxItem) -> Bool) -> [String] {
        entry.items.filter(canDelete).map(\.id)
    }

    /// 2개 이상을 한 번에 지울 때만 확인 창을 띄운다(한 개는 지금처럼 바로).
    static func deleteNeedsConfirmation(_ count: Int) -> Bool { count >= 2 }

    // MARK: 발생 기록

    static func occurrences(_ entry: InboxEntry, expanded: Bool) -> [InboxItem] {
        expanded ? entry.items : Array(entry.items.prefix(historyPreviewCount))
    }

    static func hiddenCount(_ entry: InboxEntry, expanded: Bool) -> Int {
        entry.count - occurrences(entry, expanded: expanded).count
    }

    // MARK: 문구

    static func countBadge(_ count: Int) -> String { "\(count)회" }
    static func headerCount(_ count: Int) -> String { "\(count)회 발생" }
    static func historyTitle(_ count: Int) -> String { "발생 기록 · \(count)회" }
    static func moreText(_ hidden: Int) -> String { "+ \(hidden)회 더 보기" }

    /// 묶인 행 아래 줄: `<최근 시각> · <첫 날짜>부터`. 오늘이면 시각(`오후 2:03`), 아니면 날짜(`11월 20일`).
    static func rowDateLine(_ entry: InboxEntry, now: Date = Date(), timeZone: TimeZone = .current) -> String {
        func part(_ item: InboxItem) -> String {
            guard let date = Date(serverTimestamp: item.createdAt) else { return "" }
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            if calendar.isDate(date, inSameDayAs: now) { return format(date, "a h:mm", timeZone) }
            let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            return format(date, sameYear ? "M월 d일" : "yyyy년 M월 d일", timeZone)
        }
        return "\(part(entry.latest)) · \(part(entry.earliest))부터"
    }

    /// 상세 머리: `<처음> ~ <마지막>`(`11월 20일 오전 9:12 ~ 11월 28일 오후 2:03`).
    static func headerRange(_ entry: InboxEntry, timeZone: TimeZone = .current) -> String {
        "\(stamp(entry.earliest, "M월 d일 a h:mm", timeZone)) ~ \(stamp(entry.latest, "M월 d일 a h:mm", timeZone))"
    }

    /// 가장 최근 보고서 카드 머리: `가장 최근 · 11월 28일 오후 2:03`.
    static func latestLabel(_ entry: InboxEntry, timeZone: TimeZone = .current) -> String {
        "가장 최근 · \(stamp(entry.latest, "M월 d일 a h:mm", timeZone))"
    }

    /// 발생 기록 한 줄: `11월 28일 (토) 오후 2:03`.
    static func occurrenceText(_ item: InboxItem, timeZone: TimeZone = .current) -> String {
        stamp(item, "M월 d일 (E) a h:mm", timeZone)
    }

    private static func stamp(_ item: InboxItem, _ pattern: String, _ timeZone: TimeZone) -> String {
        Date(serverTimestamp: item.createdAt).map { format($0, pattern, timeZone) } ?? item.createdAt
    }

    private static func format(_ date: Date, _ pattern: String, _ timeZone: TimeZone) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ko_KR")
        formatter.timeZone = timeZone
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
}

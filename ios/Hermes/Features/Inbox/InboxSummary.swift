// 구현 목적: 편지함 행의 둘째 줄(요약 한 줄). 제목이 모두 같은 오류 분석 보고서도 무엇이 실패했는지로 구분되게 한다.
// 규칙: 오류 분석은 보고서 첫 제목(이모지·`오류 분석` 꼬리 뺌) · 첫 발견, 작업 결과는 작업 이름 · 본문 첫 문장,
// 그 밖(승인·질문·알림)은 지금까지처럼 본문 미리보기. 검색 중에는 찾은 글자가 보이도록 본문 조각으로 바꿀 수 있다.
// 행마다 그릴 때 불리므로 결과를 (항목 id·작업 이름·본문) 키로 기억한다(MarkdownPlain과 같은 방식).
import SwiftUI

enum InboxSummary {
    static let separator = " · "
    /// 보고서 제목 부분의 최대 글자 수. 길면 줄여서 뒤의 첫 발견이 한 줄 안에 보이게 한다.
    static let subjectLimit = 26
    /// 검색 조각 최대 글자 수(한 줄이면 충분하다).
    private static let snippetLimit = 120

    private final class Box { let value: String; init(_ value: String) { self.value = value } }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 500
        return cache
    }()

    /// 행 둘째 줄. `jobName`은 작업 목록에서 찾은 이름(모르면 nil → 항목 제목).
    static func line(for item: InboxItem, jobName: String? = nil) -> String {
        var hasher = Hasher()
        hasher.combine(item.kind)
        hasher.combine(item.title)
        hasher.combine(item.body)
        let key = "\(item.id)|\(jobName ?? "")|\(hasher.finalize())" as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        let result = computeLine(for: item, jobName: jobName)
        cache.setObject(Box(result), forKey: key)
        return result
    }

    private static func computeLine(for item: InboxItem, jobName: String?) -> String {
        switch item.kind {
        case "incident":
            return incidentLine(item)
        case "cron":
            let name = clean(jobName ?? "").isEmpty ? item.title : clean(jobName ?? "")
            let blocks = MarkdownBlocks.parse(String(item.body.prefix(2000)))
            return join([name, blocks.lazy.compactMap(leadText).first.map(firstSentence)])
        default:
            return MarkdownPlain.text(item.body)
        }
    }

    /// 검색 중 둘째 줄. 요약이나 제목에 검색어가 없고 본문에만 있으면, 찾은 곳 바로 앞부터 보이는 본문 조각을 돌려준다.
    static func searchLine(for item: InboxItem, jobName: String? = nil, query: String) -> String {
        let summary = line(for: item, jobName: jobName)
        let q = InboxFilter.normalized(query)
        guard !q.isEmpty, !contains(summary, q), !contains(item.title, q) else { return summary }
        // 기호를 뺀 글에서 먼저 찾고, 없으면(기호 사이에 걸친 말·링크 주소·앞 2000자 뒤) 원문에서 찾는다.
        // 검색은 원문까지 보므로 여기서도 원문 조각을 보여 줘야 찾은 글자가 늘 보이고 강조된다.
        let plain = MarkdownPlain.text(item.body)
        if let snippet = snippet(plain, q) { return snippet }
        let raw = item.body.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return snippet(raw, q) ?? summary
    }

    /// 찾은 곳 12자 앞부터 자른 조각. 앞을 잘랐으면 `…`.
    private static func snippet(_ text: String, _ q: String) -> String? {
        guard let found = text.range(of: q, options: [.caseInsensitive]) else { return nil }
        let start = text.index(found.lowerBound, offsetBy: -12, limitedBy: text.startIndex) ?? text.startIndex
        return (start == text.startIndex ? "" : "…") + text[start...].prefix(snippetLimit)
    }

    /// 찾은 글자를 강조색·굵게 칠한 글(대소문자 무시, 모두).
    static func highlighted(_ text: String, query: String) -> AttributedString {
        var result = AttributedString(text)
        let q = InboxFilter.normalized(query)
        guard !q.isEmpty else { return result }
        var from = text.startIndex
        while from < text.endIndex, let found = text.range(of: q, options: [.caseInsensitive], range: from..<text.endIndex) {
            if let lower = AttributedString.Index(found.lowerBound, within: result),
               let upper = AttributedString.Index(found.upperBound, within: result) {
                result[lower..<upper].foregroundColor = Theme.accent
                result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            }
            from = found.upperBound
        }
        return result
    }

    // MARK: 오류 분석

    /// 보고서 제목 꼬리에 붙는 말(긴 것부터). 떼고 남은 앞부분이 실패한 대상이다.
    private static let headingSuffixes = [
        "오류 원인 분석", "실패 원인 분석", "장애 원인 분석", "원인 분석",
        "오류 분석", "실패 분석", "장애 분석", "분석 보고서", "분석 리포트", "분석 결과", "분석",
    ]

    private static func incidentLine(_ item: InboxItem) -> String {
        let blocks = MarkdownBlocks.parse(String(item.body.prefix(2000)))
        let titleKey = subjectKey(item.title)
        var subject: String?
        var rest = blocks[...]
        // 항목 제목이 보고서 제목에서 온 것이면(서버가 제목을 풀어 준다) 제목을 되풀이하지 않고 첫 발견만 보인다.
        // 제목 줄이 제목(#)이 아니라 굵은 한 줄(**…**)이어도 같다.
        if let first = blocks.first, case .paragraph(let text) = first, !titleKey.isEmpty,
           subjectKey(String(text.characters)) == titleKey {
            rest = blocks[1...]
        } else if let i = blocks.firstIndex(where: { if case .heading = $0 { true } else { false } }),
                  case .heading(_, let text) = blocks[i] {
            let heading = clean(String(text.characters))
            if subjectKey(heading) != titleKey { subject = capped(trimSuffix(heading)) }
            rest = blocks[(i + 1)...]
        }
        let finding = rest.lazy.compactMap(leadText).first.map(firstSentence)
        let line = join([subject, finding])
        return line.isEmpty ? MarkdownPlain.text(item.body) : line
    }

    /// 제목 비교용 키: 이모지·`오류 분석` 꼬리·`외 N건`·기호·대소문자를 뺀 글자만.
    private static func subjectKey(_ text: String) -> String {
        var s = trimSuffix(clean(text.replacingOccurrences(of: "**", with: "")))
        if let range = s.range(of: #"\s외\s*\d+건$"#, options: .regularExpression) { s.removeSubrange(range) }
        return s.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    private static func capped(_ text: String) -> String {
        text.count > subjectLimit ? text.prefix(subjectLimit - 1).trimmingCharacters(in: .whitespaces) + "…" : text
    }

    private static func trimSuffix(_ heading: String) -> String {
        for suffix in headingSuffixes where heading.hasSuffix(suffix) {
            let head = String(heading.dropLast(suffix.count))
                .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: "-–—:·|,")))
            return head.isEmpty ? heading : head
        }
        return heading
    }

    // MARK: 공통

    /// 블록의 첫 글. 목록이면 첫 항목, `**무엇이 실패했나**: …`처럼 이름표가 붙었으면 이름표 뒤만.
    /// 제목(`## 요약` 같은 소제목)·코드·표·구분선은 건너뛴다.
    private static func leadText(_ block: MarkdownBlock) -> String? {
        let raw: String
        switch block {
        case .paragraph(let text): raw = String(text.characters)
        case .list(_, _, let items): return items.first?.lazy.compactMap(leadText).first
        case .quote(let inner): return inner.lazy.compactMap(leadText).first
        case .heading, .code, .table, .rule: return nil
        }
        var text = clean(raw)
        if let colon = text.firstIndex(of: ":"), text.distance(from: text.startIndex, to: colon) <= 20 {
            let after = text[text.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // `02:00`처럼 콜론 뒤가 바로 이어지는 경우는 이름표가 아니다.
            if text[text.index(after: colon)...].first?.isWhitespace == true, !after.isEmpty { text = after }
        }
        return text.isEmpty ? nil : text
    }

    /// 첫 문장(마침표·물음표·느낌표 뒤 공백이나 끝에서 자른다. `1.5`·`02:00`은 자르지 않는다). 끝 마침표는 뺀다.
    static func firstSentence(_ text: String) -> String {
        var end = text.endIndex
        var i = text.startIndex
        while i < text.endIndex {
            let next = text.index(after: i)
            if ".!?。".contains(text[i]), next == text.endIndex || text[next].isWhitespace {
                end = text[i] == "." || text[i] == "。" ? i : next
                break
            }
            i = next
        }
        return String(text[..<end]).trimmingCharacters(in: .whitespaces)
    }

    /// 앞쪽 이모지·공백을 걷고 공백을 하나로 모은다.
    private static func clean(_ text: String) -> String {
        var s = Substring(text)
        while let c = s.first, c.isWhitespace || isEmoji(c) { s.removeFirst() }
        return s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func isEmoji(_ c: Character) -> Bool {
        guard let first = c.unicodeScalars.first else { return false }
        // 숫자·#·*도 isEmoji라서 기본 표시가 이모지인 것과 U+00FF 넘는 이모지 기호만 본다.
        return c.unicodeScalars.contains { $0.properties.isEmojiPresentation }
            || (first.properties.isEmoji && first.value > 0xFF)
    }

    private static func join(_ parts: [String?]) -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: separator)
    }

    private static func contains(_ text: String, _ q: String) -> Bool {
        text.range(of: q, options: [.caseInsensitive]) != nil
    }
}

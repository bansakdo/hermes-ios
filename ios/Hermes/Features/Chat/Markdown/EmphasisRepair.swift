// 구현 목적: Foundation 마크다운 파서가 강조로 인정하지 않고 글자로 남긴 강조 표시(**, __, ~~, *)를 파싱 뒤에 서식으로 바꾼다.
// 설계: CommonMark flanking 규칙상 `**‘숨은’**를`처럼 닫는 표시 앞이 문장부호이고 뒤가 글자(한국어 조사)이면 닫힘으로 인정되지 않는다.
//       파싱이 끝난 블록 글(AttributedString)에서 같은 블록 안의 여닫는 짝만 찾아, 표시를 지우고 사이 글에 서식을 더한다.
//       복구는 파서가 CJK 때문에 거부한 모양(안쪽 문장부호 + 바깥 비ASCII 글자)으로만 좁힌다.
//       코드 스팬(.code) 글자는 표시로도, 짝 찾기 경계로도 쓰지 않는다. 링크 등 다른 속성은 그대로 둔다.
//       닫는 표시가 아직 오지 않은 스트리밍 중 글은 짝이 없으니 글자 그대로 남는다.
import Foundation

enum EmphasisRepair {
    private struct Marker {
        let symbol: Character
        let length: Int
        let intent: InlinePresentationIntent
    }

    /// 긴 표시부터 처리해야 `**`가 `*` 두 개로 잘못 짝지어지지 않는다.
    private static let markers: [Marker] = [
        Marker(symbol: "*", length: 2, intent: .stronglyEmphasized),
        Marker(symbol: "_", length: 2, intent: .stronglyEmphasized),
        Marker(symbol: "~", length: 2, intent: .strikethrough),
        Marker(symbol: "*", length: 1, intent: .emphasized),
    ]

    /// 원문에 백슬래시로 이스케이프한 표시 문자가 있으면 그 문자는 고치지 않는다(파싱 뒤에는 이스케이프된 글자와 구별할 수 없다).
    static func escapedSymbols(in source: String) -> Set<Character> {
        Set(["*", "_", "~"].filter { source.contains("\\\($0)") })
    }

    static func repair(_ blocks: [MarkdownBlock], skipping: Set<Character>) -> [MarkdownBlock] {
        blocks.map { block in
            switch block {
            case .paragraph(let t): return .paragraph(repair(t, skipping: skipping))
            case .heading(let level, let t): return .heading(level: level, repair(t, skipping: skipping))
            case .list(let ordered, let start, let items):
                return .list(ordered: ordered, start: start, items: items.map { repair($0, skipping: skipping) })
            case .quote(let inner): return .quote(repair(inner, skipping: skipping))
            case .table(let header, let rows):
                return .table(header: header.map { repair($0, skipping: skipping) },
                              rows: rows.map { $0.map { repair($0, skipping: skipping) } })
            case .code, .rule: return block
            }
        }
    }

    static func repair(_ text: AttributedString, skipping: Set<Character> = []) -> AttributedString {
        var result = text
        for marker in markers where !skipping.contains(marker.symbol) {
            guard result.characters.contains(marker.symbol) else { continue }
            result = apply(marker, to: result)
        }
        return result
    }

    // MARK: - 내부

    private static func apply(_ marker: Marker, to text: AttributedString) -> AttributedString {
        let chars = Array(text.characters)
        var isCode = [Bool](repeating: false, count: chars.count)
        var links = [URL?](repeating: nil, count: chars.count)
        var offset = 0
        for run in text.runs {
            let count = text[run.range].characters.count
            let code = run.inlinePresentationIntent?.contains(.code) == true
            for i in offset..<(offset + count) { isCode[i] = code; links[i] = run.link }
            offset += count
        }

        // 표시 후보: 코드가 아닌 곳에서 같은 문자가 정확히 marker.length개 이어진 자리.
        var candidates: [Int] = []
        var i = 0
        while i < chars.count {
            guard chars[i] == marker.symbol, !isCode[i] else { i += 1; continue }
            var end = i
            while end < chars.count, chars[end] == marker.symbol, !isCode[end] { end += 1 }
            if end - i == marker.length { candidates.append(i) }
            i = end
        }
        guard candidates.count >= 2 else { return text }

        func char(_ index: Int) -> Character? { chars.indices.contains(index) ? chars[index] : nil }
        // CommonMark: 줄 끝은 공백으로, 문장부호는 Unicode P·S 범주로 본다.
        func isBlank(_ index: Int) -> Bool { char(index)?.isWhitespace ?? true }
        func isPunct(_ index: Int) -> Bool { char(index).map { $0.isPunctuation || $0.isSymbol } ?? false }
        // 파싱 전 원문에서 코드 스팬(백틱)·링크(대괄호·괄호) 경계였던 자리는 문장부호로 본다.
        func wasPunct(_ index: Int, marker: Int) -> Bool {
            guard chars.indices.contains(index) else { return false }
            return isPunct(index) || isCode[index] || (links[index] != nil && links[index] != links[marker])
        }
        func isNonASCIILetter(_ index: Int) -> Bool { char(index).map { !$0.isASCII && $0.isLetter } ?? false }

        // CommonMark flanking 규칙(원문 기준을 파싱된 글에 적용).
        func leftFlanking(_ start: Int) -> Bool {
            let next = start + marker.length, prev = start - 1
            if isBlank(next) { return false }
            return !wasPunct(next, marker: start) || isBlank(prev) || wasPunct(prev, marker: start)
        }
        func rightFlanking(_ start: Int) -> Bool {
            let next = start + marker.length, prev = start - 1
            if isBlank(prev) { return false }
            return !wasPunct(prev, marker: start) || isBlank(next) || wasPunct(next, marker: start)
        }
        func parserOpens(_ start: Int) -> Bool {
            guard leftFlanking(start) else { return false }
            if marker.symbol == "_" { return !rightFlanking(start) || wasPunct(start - 1, marker: start) }
            return true
        }
        func parserCloses(_ start: Int) -> Bool {
            guard rightFlanking(start) else { return false }
            if marker.symbol == "_" { return !leftFlanking(start) || wasPunct(start + marker.length, marker: start) }
            return true
        }
        // 파서가 받아들이거나, 안쪽이 문장부호이고 바깥이 한글·한자·가나 같은 비ASCII 글자라서 거부한 경우만 복구한다.
        // `2*(3+4)*5`, `a**(1/2)`, `필드__name__을`처럼 바깥이 ASCII거나 안쪽이 글자인 모양은 원문 그대로 둔다.
        func canOpen(_ start: Int) -> Bool {
            parserOpens(start) || (wasPunct(start + marker.length, marker: start) && isNonASCIILetter(start - 1))
        }
        func canClose(_ start: Int) -> Bool {
            parserCloses(start) || (wasPunct(start - 1, marker: start) && isNonASCIILetter(start + marker.length))
        }

        // 왼쪽부터 여는 표시마다 가장 가까운 닫는 표시를 짝짓는다(짝은 겹치지 않는다).
        // 안쪽 양 끝 중 하나는 문장부호여야 한다(`__init__에서` 같은 단어 경계는 제외).
        var pairs: [(open: Int, close: Int)] = []
        var k = 0
        while k < candidates.count {
            let open = candidates[k]
            guard canOpen(open) else { k += 1; continue }
            var matched: Int?
            var m = k + 1
            while m < candidates.count {
                let close = candidates[m]
                if close > open + marker.length, canClose(close) { matched = m; break }
                m += 1
            }
            guard let m = matched,
                  wasPunct(open + marker.length, marker: open) || wasPunct(candidates[m] - 1, marker: candidates[m])
            else { k += 1; continue }
            pairs.append((open, candidates[m]))
            k = m + 1
        }
        guard !pairs.isEmpty else { return text }

        var result = text
        // 뒤쪽 짝부터 고쳐야 앞쪽 위치가 바뀌지 않는다.
        // AttributedString 인덱스는 글을 바꾸면 무효가 되므로 바꿀 때마다 새로 구한다.
        func range(_ from: Int, _ length: Int) -> Range<AttributedString.Index> {
            let start = result.characters.index(result.characters.startIndex, offsetBy: from)
            return start..<result.characters.index(start, offsetBy: length)
        }
        for pair in pairs.reversed() {
            let innerFrom = pair.open + marker.length
            let runs = result[range(innerFrom, pair.close - innerFrom)].runs
                .map { ($0.range, $0.inlinePresentationIntent ?? []) }
            for (r, intent) in runs { result[r].inlinePresentationIntent = intent.union(marker.intent) }
            result.removeSubrange(range(pair.close, marker.length))
            result.removeSubrange(range(pair.open, marker.length))
        }
        return result
    }
}

// 구현 목적: 음성 통화에서 답변 마크다운을 소리 내어 읽을 글로 바꾼다(순수 함수). 화면에는 원문이 그대로 남는다.
// 규칙(M14 Global Constraints · 읽기 변환): 마크다운 기호, 출처 번호, 링크 주소는 읽지 않는다. 코드 블록은 `코드는 화면에서 확인`으로,
//       표는 행마다 `머리글 값, 머리글 값`으로 읽는다.
// 설계: 답변은 조각(delta)으로 오므로 SpeakableSentenceSplitter가 받은 만큼 문장 단위로 잘라 낸다(D3).
//       블록 구조(코드 펜스·표)는 줄 단위로 직접 보고, 줄 안의 인라인 서식은 기존 파서(Citations.rewrite → MarkdownBlocks.parse)로 벗긴다.
//       문장 끝은 `.?!。` 뒤 공백 또는 줄바꿈이다. 끝 기호 뒤 공백이 아직 안 왔으면(스트리밍 중) 기다린다("3.14", 닫는 따옴표).
//       닫히지 않은 코드 펜스 안은 읽지 않는다: 펜스가 열리면 대체 문구를 한 번 읽고, 닫힐 때까지 건너뛴다.
//       speakable(fromMarkdown:)도 같은 자르개를 써서 스트리밍 결과와 한 번에 바꾼 결과가 같다.
import Foundation

enum SpeakableText {
    /// 코드 블록 대신 읽는 글.
    static let codePlaceholder = "코드는 화면에서 확인"
    /// 이보다 긴 문장은 쉼표에서 자른다(글자 수). 한국어 약 5초 분량.
    static let maxSentenceLength = 80

    /// 답변 전체를 읽을 글로 바꾼다. 줄(블록·문장)마다 한 줄.
    static func speakable(fromMarkdown markdown: String) -> String {
        var splitter = SpeakableSentenceSplitter(maxLength: .max)
        return (splitter.append(markdown) + splitter.finish()).joined(separator: "\n")
    }

    /// 한 줄(또는 줄 일부)의 인라인 마크다운에서 기호·출처·링크 주소를 걷어 낸 글.
    static func plain(inline markdown: String) -> String {
        let cited = Citations.rewrite(markdown).markdown
        var parts: [String] = []
        collect(MarkdownBlocks.parse(cited), into: &parts)
        return cleanup(parts.joined(separator: " "))
    }

    /// 표 한 행: `머리글 값, 머리글 값`. 빈 칸은 건너뛰고, 머리글이 없으면 값만 읽는다.
    static func tableRow(header: [String], cells: [String]) -> String {
        cells.enumerated().compactMap { index, value -> String? in
            guard !value.isEmpty else { return nil }
            let title = index < header.count ? header[index] : ""
            return title.isEmpty ? value : "\(title) \(value)"
        }.joined(separator: ", ")
    }

    /// `| a | b |` 줄을 칸으로 나눈다(인라인 코드 안과 `\|`의 `|`는 나누지 않는다). 칸 글은 아직 마크다운이다.
    static func tableCells(_ line: String) -> [String] {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        var cells: [String] = []
        var current = ""
        var inCode = false
        var escaped = false
        for c in trimmed {
            if escaped {
                current.append(c)
                escaped = false
            } else if c == "\\" {
                current.append(c)
                escaped = true
            } else if c == "`" {
                inCode.toggle()
                current.append(c)
            } else if c == "|" && !inCode {
                cells.append(current)
                current = ""
            } else {
                current.append(c)
            }
        }
        cells.append(current)
        cells = cells.map { $0.trimmingCharacters(in: .whitespaces) }
        if trimmed.hasPrefix("|"), cells.first?.isEmpty == true { cells.removeFirst() }
        if trimmed.hasSuffix("|"), trimmed.count > 1, cells.last?.isEmpty == true { cells.removeLast() }
        return cells
    }

    /// 표 머리글 아래 구분 줄(`|---|:---:|`).
    static func isSeparatorRow(_ cells: [String]) -> Bool {
        !cells.isEmpty && cells.allSatisfy { cell in
            var body = Substring(cell)
            if body.first == ":" { body = body.dropFirst() }
            if body.last == ":" { body = body.dropLast() }
            return !body.isEmpty && body.allSatisfy { $0 == "-" }
        }
    }

    /// 긴 문장을 쉼표(`,` 뒤 공백, `，` `、`)에서 자른다. maxLength 안의 마지막 쉼표, 없으면 첫 쉼표. 쉼표가 없으면 그대로 둔다.
    static func splitLong(_ sentence: String, maxLength: Int) -> [String] {
        guard sentence.count > maxLength else { return [sentence] }
        var pieces: [String] = []
        var rest = Substring(sentence)
        while rest.count > maxLength {
            let cuts = commaCuts(in: rest)
            guard let first = cuts.first else { break }
            let limit = rest.index(rest.startIndex, offsetBy: maxLength)
            let cut = cuts.last(where: { $0 <= limit }) ?? first
            let head = rest[..<cut].trimmingCharacters(in: .whitespaces)
            if !head.isEmpty { pieces.append(head) }
            rest = rest[cut...].drop(while: \.isWhitespace)
        }
        let tail = rest.trimmingCharacters(in: .whitespaces)
        if !tail.isEmpty { pieces.append(tail) }
        return pieces
    }

    /// 쉼표 바로 뒤 자리들. `,`는 뒤에 공백이 있어야 한다("1,000"은 자르지 않는다).
    static func commaCuts(in text: Substring) -> [Substring.Index] {
        var cuts: [Substring.Index] = []
        var i = text.startIndex
        while i < text.endIndex {
            let c = text[i]
            let next = text.index(after: i)
            if c == "，" || c == "、" {
                cuts.append(next)
            } else if c == ",", next < text.endIndex, text[next].isWhitespace {
                cuts.append(next)
            }
            i = next
        }
        return cuts
    }

    // MARK: - 인라인 정리

    private static func collect(_ blocks: [MarkdownBlock], into parts: inout [String]) {
        for block in blocks {
            switch block {
            case .paragraph(let t), .heading(_, let t): parts.append(text(t))
            case .list(_, _, let items): for item in items { collect(item, into: &parts) }
            case .quote(let inner): collect(inner, into: &parts)
            case .code: parts.append(codePlaceholder)
            case .table(let header, let rows):
                let titles = header.map { cleanup(text($0)) }
                for row in rows { parts.append(tableRow(header: titles, cells: row.map { cleanup(text($0)) })) }
            case .rule: break
            }
        }
    }

    /// 링크는 글만 남긴다. 출처 위첨자 번호와, 글이 곧 주소인 링크(호스트 글·URL 글)는 통째로 뺀다.
    private static func text(_ t: AttributedString) -> String {
        t.runs.compactMap { run -> String? in
            let piece = String(t[run.range].characters)
            if let link = run.link {
                if link.scheme == Citations.scheme { return nil }
                if isAddress(piece, link: link) { return nil }
            }
            return piece
        }.joined()
    }

    private static func isAddress(_ text: String, link: URL) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces).lowercased()
        return Citations.isHostLink(text: text, destination: link.absoluteString)
            || trimmed.contains("://") || trimmed.hasPrefix("www.")
    }

    nonisolated(unsafe) private static let urlPattern = try! NSRegularExpression(pattern: #"(https?://|www\.)[^\s<>()\[\]]+"#)
    nonisolated(unsafe) private static let tagPattern = try! NSRegularExpression(pattern: #"</?[A-Za-z][^>]*>"#)
    nonisolated(unsafe) private static let symbolPattern = try! NSRegularExpression(pattern: #"\*+|`+|~~+|__+|\|"#)
    nonisolated(unsafe) private static let emptyBracketPattern = try! NSRegularExpression(pattern: #"\(\s*\)|（\s*）|\[\s*\]"#)
    nonisolated(unsafe) private static let spaceBeforePunctuation = try! NSRegularExpression(pattern: #"\s+([.,!?;:。，、！？)])"#)

    /// 파서가 남긴 기호(문장 경계에서 잘린 `**` 등), 맨 주소, HTML 태그, 빈 괄호를 지우고 공백을 하나로 줄인다.
    static func cleanup(_ text: String) -> String {
        var result = text
        func replace(_ regex: NSRegularExpression, _ template: String) {
            result = regex.stringByReplacingMatches(in: result, range: NSRange(result.startIndex..., in: result),
                                                    withTemplate: template)
        }
        replace(urlPattern, "")
        replace(tagPattern, " ")
        replace(symbolPattern, " ")
        replace(emptyBracketPattern, "")
        result = result.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        replace(spaceBeforePunctuation, "$1")
        // 기호만 남은 줄(`===`, `>` 등)은 읽지 않는다.
        if result.allSatisfy({ "-=_#>:+".contains($0) || $0.isWhitespace }) { return "" }
        return result.trimmingCharacters(in: .whitespaces)
    }
}

/// 받는 대로 문장을 잘라 내는 자르개. append는 끝난 문장만 돌려주고 끝나지 않은 꼬리는 들고 있는다. finish가 꼬리를 내보낸다.
struct SpeakableSentenceSplitter {
    let maxLength: Int

    private enum Table {
        case none
        /// `|`로 시작하는 줄 하나: 다음 줄이 구분 줄이면 표의 머리글, 아니면 그냥 글이다.
        case candidate(cells: [String], line: String)
        case body(header: [String])
    }

    /// 아직 내보내지 않은 원문. 줄 처음이거나(midLine == false) 앞부분을 이미 읽은 줄의 나머지다.
    private var pending = ""
    private var midLine = false
    private var fence: (mark: Character, count: Int)?
    private var table = Table.none

    static let terminators: Set<Character> = [".", "?", "!", "。", "？", "！"]
    /// 끝 기호 바로 뒤에 붙어도 같은 문장으로 보는 글자(닫는 따옴표·괄호).
    static let closers: Set<Character> = ["\"", "'", "”", "’", ")", "」", "』", "》", "〉", "]"]
    /// 뒤에 공백이 없어도 문장 끝인 기호.
    static let wideTerminators: Set<Character> = ["。", "？", "！"]

    init(maxLength: Int = SpeakableText.maxSentenceLength) {
        self.maxLength = maxLength
    }

    /// 열린 코드 펜스 안에 있는가.
    var isInsideCode: Bool { fence != nil }

    mutating func append(_ delta: String) -> [String] {
        pending += delta
        var out: [String] = []
        while let newline = pending.firstIndex(of: "\n") {
            let line = String(pending[..<newline])
            pending = String(pending[pending.index(after: newline)...])
            out += completeLine(line)
        }
        out += partialLine()
        return out
    }

    /// 답변 끝: 남은 꼬리를 한 줄로 끝내고 상태를 비운다. 닫히지 않은 펜스 안 글은 버린다.
    mutating func finish() -> [String] {
        var out: [String] = []
        if !pending.isEmpty {
            let line = pending
            pending = ""
            out += completeLine(line)
        }
        out += endTable()
        pending = ""
        midLine = false
        fence = nil
        return out
    }

    // MARK: 줄

    private mutating func completeLine(_ raw: String) -> [String] {
        let line = raw.hasSuffix("\r") ? String(raw.dropLast()) : raw
        if midLine {
            midLine = false
            return sentences(line, atLineStart: false, complete: true).emitted
        }
        if let open = fence {
            if let marker = Citations.fenceMarker(ArraySlice(line)), marker.mark == open.mark,
               marker.count >= open.count, marker.bare { fence = nil }
            return []
        }
        if let marker = Citations.fenceMarker(ArraySlice(line)) {
            let flushed = endTable()
            fence = (marker.mark, marker.count)
            return flushed + [SpeakableText.codePlaceholder]
        }
        // 들여쓰기는 버린다(줄만 떼어 파싱하면 4칸 들여쓴 목록 줄이 코드 블록이 된다).
        let body = line.trimmingCharacters(in: .whitespaces)
        if body.hasPrefix("|") { return tableLine(body) }
        return endTable() + sentences(body, atLineStart: true, complete: true).emitted
    }

    /// 아직 줄바꿈이 안 온 꼬리: 끝난 문장만 내보낸다.
    private mutating func partialLine() -> [String] {
        guard !pending.isEmpty, fence == nil else { return [] }
        var out: [String] = []
        if !midLine {
            let trimmed = pending.trimmingCharacters(in: .whitespaces)
            // 코드 펜스·표 줄이 될 수 있는 꼬리는 줄이 끝날 때까지 기다린다.
            guard let first = trimmed.first, !"`~|".contains(first) else { return [] }
            out += endTable()
            pending = String(pending.drop(while: { $0 == " " || $0 == "\t" }))
        }
        let result = sentences(pending, atLineStart: !midLine, complete: false)
        out += result.emitted
        if result.consumed > 0 {
            pending = String(pending.dropFirst(result.consumed))
            midLine = true
        }
        return out
    }

    private mutating func tableLine(_ line: String) -> [String] {
        let cells = SpeakableText.tableCells(line)
        switch table {
        case .none:
            table = .candidate(cells: cells, line: line)
            return []
        case .candidate(let header, let headerLine):
            if SpeakableText.isSeparatorRow(cells) {
                table = .body(header: header.map(SpeakableText.plain(inline:)))
                return []
            }
            // 앞줄은 표가 아니었다: 글로 읽고 이 줄을 새 후보로 둔다.
            table = .candidate(cells: cells, line: line)
            return sentences(headerLine, atLineStart: true, complete: true).emitted
        case .body(let header):
            if SpeakableText.isSeparatorRow(cells) { return [] }
            let row = SpeakableText.tableRow(header: header, cells: cells.map(SpeakableText.plain(inline:)))
            return row.isEmpty ? [] : SpeakableText.splitLong(row, maxLength: maxLength)
        }
    }

    private mutating func endTable() -> [String] {
        defer { table = .none }
        guard case .candidate(_, let line) = table else { return [] }
        return sentences(line, atLineStart: true, complete: true).emitted
    }

    // MARK: 문장

    /// text를 문장으로 자른다. complete: 줄이 끝났다(남은 글도 한 문장). 아니면 끝난 문장만 내보내고, 남은 꼬리가 길면 쉼표에서 자른다.
    /// consumed: 내보낸 원문 글자 수.
    private func sentences(_ text: String, atLineStart: Bool, complete: Bool) -> (emitted: [String], consumed: Int) {
        let chars = Array(text)
        var ends = Self.sentenceEnds(chars, atLineStart: atLineStart)
        if complete {
            if ends.last != chars.count { ends.append(chars.count) }
        } else {
            // 끝나지 않은 꼬리가 너무 길다: 마지막 쉼표까지 먼저 읽는다.
            let last = ends.last ?? 0
            let tail = Substring(String(chars[last...]))
            if tail.count > maxLength, let cut = SpeakableText.commaCuts(in: tail).last,
               SpeakableText.plain(inline: String(tail)).count > maxLength {
                ends.append(last + tail.distance(from: tail.startIndex, to: cut))
            }
        }
        var emitted: [String] = []
        var start = 0
        for end in ends where end > start {
            let plain = SpeakableText.plain(inline: String(chars[start..<end]))
            if !plain.isEmpty { emitted += SpeakableText.splitLong(plain, maxLength: maxLength) }
            start = end
        }
        return (emitted, start)
    }

    /// 문장 끝 자리(끝 기호와 닫는 글자 바로 뒤). 인라인 코드·링크 글·괄호 안은 자르지 않는다.
    /// 줄 처음의 목록 번호(`1.` `2)`)는 문장 끝이 아니다. 글 끝에 닿은 끝 기호는 뒤에 무엇이 올지 몰라 넣지 않는다.
    static func sentenceEnds(_ chars: [Character], atLineStart: Bool) -> [Int] {
        var i = 0
        if atLineStart {
            var j = 0
            while j < chars.count, chars[j] == " " { j += 1 }
            let digits = j
            while j < chars.count, chars[j].isASCII, chars[j].isNumber { j += 1 }
            if j > digits, j < chars.count, chars[j] == "." || chars[j] == ")" { i = j + 1 }
        }
        var ends: [Int] = []
        var backticks = 0
        var brackets = 0
        var parens = 0
        while i < chars.count {
            let c = chars[i]
            switch c {
            case "`": backticks += 1
            case "[" where backticks % 2 == 0: brackets += 1
            case "]" where backticks % 2 == 0: brackets = max(0, brackets - 1)
            case "(" where backticks % 2 == 0: parens += 1
            case ")" where backticks % 2 == 0: parens = max(0, parens - 1)
            default: break
            }
            guard terminators.contains(c), backticks % 2 == 0, brackets == 0, parens == 0 else {
                i += 1
                continue
            }
            var j = i + 1
            var wide = wideTerminators.contains(c)
            while j < chars.count, terminators.contains(chars[j]) || closers.contains(chars[j]) {
                if wideTerminators.contains(chars[j]) { wide = true }
                j += 1
            }
            guard j < chars.count else { break }
            if chars[j].isWhitespace || wide { ends.append(j) }
            i = j
        }
        return ends
    }
}

// 구현 목적: 마크다운 문자열을 화면용 블록 모델로 나눈다(순수 함수, 외부 라이브러리 없음).
// 설계: Foundation의 AttributedString(markdown:, .full)이 돌려주는 PresentationIntent 런을 트리로 묶어 블록으로 바꾼다.
//       인라인 서식(굵게·기울임·코드·취소선·링크)은 각 블록의 AttributedString 속성으로 남는다.
import Foundation

enum MarkdownBlock: Equatable {
    case paragraph(AttributedString)
    case heading(level: Int, AttributedString)
    case list(ordered: Bool, start: Int, items: [[MarkdownBlock]])
    case quote([MarkdownBlock])
    case code(language: String?, text: String)
    case table(header: [AttributedString], rows: [[AttributedString]])
    case rule
}

enum MarkdownBlocks {
    /// 닫히지 않은 코드 펜스는 파서가 스스로 끝까지를 코드로 취급하므로(스트리밍 중 받는 코드도 그대로 코드로 보인다) 따로 닫지 않는다.
    static func parse(_ text: String) -> [MarkdownBlock] {
        let source = text
        guard !source.isEmpty,
              let parsed = try? AttributedString(markdown: source, options: .init(interpretedSyntax: .full))
        else { return text.isEmpty ? [] : [.paragraph(AttributedString(text))] }

        let root = Node(kind: nil, identity: 0)
        var syntheticParagraph: Node?
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            piece.presentationIntent = nil
            // 문단 안의 줄바꿈(소프트 브레이크)은 공백으로 오므로, 답변에서 보이던 줄바꿈을 살려 개행으로 바꾼다.
            if run.inlinePresentationIntent?.contains(.softBreak) == true { piece = AttributedString("\n") }
            let components = Array((run.presentationIntent?.components ?? []).reversed())
            if !components.isEmpty { syntheticParagraph = nil }
            if components.isEmpty {
                // 블록 구조가 없는 글자는 하나의 문단으로 모은다.
                let node = syntheticParagraph ?? root.appendChild(kind: .paragraph, identity: -1)
                syntheticParagraph = node
                node.text += piece
                continue
            }
            var node = root
            for component in components { node = node.child(kind: component.kind, identity: component.identity) }
            node.text += piece
        }
        // 문장부호와 한국어 조사 사이에서 파서가 남긴 강조 표시를 서식으로 바꾼다.
        return EmphasisRepair.repair(root.children.compactMap(block(from:)),
                                     skipping: EmphasisRepair.escapedSymbols(in: source))
    }

    /// 마지막 블록(가장 안쪽 문단·제목) 끝에 스트리밍 커서를 붙인다. 코드·표·구분선으로 끝나면 커서 문단을 덧붙인다.
    static func appendingCursor(_ blocks: [MarkdownBlock], cursor: AttributedString) -> [MarkdownBlock] {
        guard let last = blocks.last else { return [.paragraph(cursor)] }
        var head = blocks
        head.removeLast()
        switch last {
        case .paragraph(let text): return head + [.paragraph(text + cursor)]
        case .heading(let level, let text): return head + [.heading(level: level, text + cursor)]
        case .quote(let inner): return head + [.quote(appendingCursor(inner, cursor: cursor))]
        case .list(let ordered, let start, var items):
            guard let lastItem = items.popLast() else { return blocks + [.paragraph(cursor)] }
            items.append(appendingCursor(lastItem, cursor: cursor))
            return head + [.list(ordered: ordered, start: start, items: items)]
        case .code, .table, .rule: return blocks + [.paragraph(cursor)]
        }
    }

    // MARK: - 내부

    private final class Node {
        let kind: PresentationIntent.Kind?
        let identity: Int
        var children: [Node] = []
        var text = AttributedString()
        init(kind: PresentationIntent.Kind?, identity: Int) { self.kind = kind; self.identity = identity }

        func appendChild(kind: PresentationIntent.Kind, identity: Int) -> Node {
            let node = Node(kind: kind, identity: identity)
            children.append(node)
            return node
        }

        func child(kind: PresentationIntent.Kind, identity: Int) -> Node {
            if let last = children.last, last.identity == identity { return last }
            return appendChild(kind: kind, identity: identity)
        }
    }

    private static func block(from node: Node) -> MarkdownBlock? {
        guard let kind = node.kind else { return nil }
        switch kind {
        case .paragraph: return .paragraph(trimmed(node.text))
        case .header(let level): return .heading(level: level, trimmed(node.text))
        case .orderedList, .unorderedList:
            let items = node.children.map { $0.children.compactMap(block(from:)) }
            if case .orderedList = kind {
                var start = 1
                if let first = node.children.first, case .listItem(let ordinal)? = first.kind { start = ordinal }
                return .list(ordered: true, start: start, items: items)
            }
            return .list(ordered: false, start: 1, items: items)
        case .blockQuote: return .quote(node.children.compactMap(block(from:)))
        case .codeBlock(let hint):
            var code = String(node.text.characters)
            if code.hasSuffix("\n") { code.removeLast() }
            let language = hint?.trimmingCharacters(in: .whitespaces)
            return .code(language: (language?.isEmpty ?? true) ? nil : language, text: code)
        case .table(let columns):
            // 빈 칸은 글 조각이 없어 노드가 생기지 않는다. 칸 번호(columnIndex) 자리에 넣어 열이 밀리지 않게 한다.
            let rows = node.children.map { row -> [AttributedString] in
                var cells: [AttributedString] = []
                for cell in row.children {
                    guard case .tableCell(let index)? = cell.kind else { continue }
                    if cells.count <= index {
                        cells += Array(repeating: AttributedString(""), count: index - cells.count + 1)
                    }
                    cells[index] = trimmed(cell.text)
                }
                if cells.count < columns.count {
                    cells += Array(repeating: AttributedString(""), count: columns.count - cells.count)
                }
                return cells
            }
            guard let header = rows.first else { return nil }
            // 칸 수가 머리와 다른 행은 빈칸으로 채우거나 잘라 열을 맞춘다.
            let padded = rows.dropFirst().map { row in
                Array((row + Array(repeating: AttributedString(""), count: max(0, header.count - row.count))).prefix(header.count))
            }
            return .table(header: header, rows: padded)
        case .thematicBreak: return .rule
        case .listItem, .tableHeaderRow, .tableRow, .tableCell: return nil // 목록·표 노드가 직접 처리한다.
        @unknown default: return nil
        }
    }

    private static func trimmed(_ text: AttributedString) -> AttributedString {
        var result = text
        while let last = result.characters.last, last == "\n" {
            result.characters.removeLast()
        }
        return result
    }
}

/// 접근성용 파생 정보: 말로 읽는 글, 코드 블록 글, 열 수 있는 링크, 답변 맨 밑 출처.
struct AnswerContent {
    let blocks: [MarkdownBlock]
    let spoken: String
    let codes: [String]
    let links: [URL]
    let sources: [CitationSource]

    /// 답변 원문: 출처 링크를 위첨자 번호로 바꾼 뒤 파싱한다.
    init(markdown: String) {
        let cited = Citations.rewrite(markdown)
        self.init(blocks: MarkdownBlocks.parse(cited.markdown), sources: cited.sources)
    }

    init(blocks: [MarkdownBlock], sources: [CitationSource] = []) {
        self.blocks = blocks
        self.sources = sources
        var spoken: [String] = []
        var codes: [String] = []
        var links: [URL] = []
        Self.collect(blocks, spoken: &spoken, codes: &codes, links: &links)
        self.spoken = spoken.joined(separator: "\n")
        self.codes = codes
        var seen = Set<URL>()
        self.links = (links + sources.map(\.url)).filter { seen.insert($0).inserted }
    }

    static func isOpenable(_ url: URL) -> Bool {
        ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "")
    }

    private static func collect(_ blocks: [MarkdownBlock], spoken: inout [String], codes: inout [String], links: inout [URL]) {
        func text(_ t: AttributedString) -> String {
            links += t.runs.compactMap(\.link).filter(isOpenable)
            // 출처 위첨자 번호는 읽지 않는다(출처 칩이 따로 읽힌다).
            guard t.runs.contains(where: { $0.link?.scheme == Citations.scheme }) else { return String(t.characters) }
            return t.runs.filter { $0.link?.scheme != Citations.scheme }.map { String(t[$0.range].characters) }.joined()
        }
        for block in blocks {
            switch block {
            case .paragraph(let t), .heading(_, let t): spoken.append(text(t))
            case .list(_, _, let items): for item in items { collect(item, spoken: &spoken, codes: &codes, links: &links) }
            case .quote(let inner): collect(inner, spoken: &spoken, codes: &codes, links: &links)
            case .code(_, let code):
                codes.append(code)
                spoken.append("코드 블록 · \(code.split(separator: "\n", omittingEmptySubsequences: false).count)줄")
            case .table(let header, let rows):
                for row in [header] + rows { spoken.append(row.map(text).joined(separator: ", ")) }
            case .rule: break
            }
        }
    }
}

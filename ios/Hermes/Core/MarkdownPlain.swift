// 구현 목적: 마크다운 기호를 뺀 한 줄 미리보기 글(대화 목록·홈·검색·편지함). 서버 데이터는 그대로 두고 화면에서만 정리한다.
import Foundation

enum MarkdownPlain {
    private final class Box { let value: String; init(_ value: String) { self.value = value } }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 500
        return cache
    }()

    /// 행 본문에서 매번 불리므로 결과를 기억해 둔다.
    static func text(_ markdown: String) -> String {
        let key = markdown as NSString
        if let hit = cache.object(forKey: key) { return hit.value }
        // 미리보기는 앞부분만 쓰므로 긴 글은 잘라 파싱 비용을 줄인다(잘려 열린 코드 펜스는 파서가 코드로 취급한다).
        let blocks = MarkdownBlocks.parse(String(markdown.prefix(2000)))
        let joined = blocks.flatMap { pieces($0) }.joined(separator: " ")
        let result = joined.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        cache.setObject(Box(result), forKey: key)
        return result
    }

    /// 소리 내어 읽을 글: 미리보기와 같지만 코드 블록은 뺀다(기호를 그대로 읽으면 알아들을 수 없다). 문단은 줄바꿈으로 나눈다.
    static func spoken(_ markdown: String) -> String {
        MarkdownBlocks.parse(markdown).flatMap { pieces($0, includeCode: false) }
            .map { $0.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ") }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }

    private static func pieces(_ block: MarkdownBlock, includeCode: Bool = true) -> [String] {
        func recurse(_ b: MarkdownBlock) -> [String] { pieces(b, includeCode: includeCode) }
        switch block {
        case .paragraph(let text), .heading(_, let text): return [String(text.characters)]
        case .list(_, _, let items): return items.flatMap { $0.flatMap(recurse) }
        case .quote(let inner): return inner.flatMap(recurse)
        case .code(_, let text): return includeCode ? [text] : []
        case .table(let header, let rows): return (header + rows.flatMap { $0 }).map { String($0.characters) }
        case .rule: return []
        }
    }
}

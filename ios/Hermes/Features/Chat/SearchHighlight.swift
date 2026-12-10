// 구현 목적: 검색 결과 문구에서 검색어와 일치하는 모든 부분(대소문자 무시)에 강조를 입힌다.
import SwiftUI

enum SearchHighlight {
    static func attributed(_ text: String, query: String) -> AttributedString {
        var result = AttributedString(text)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return result }
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let found = text.range(of: q, options: [.caseInsensitive], range: searchStart..<text.endIndex) {
            if let lower = AttributedString.Index(found.lowerBound, within: result),
               let upper = AttributedString.Index(found.upperBound, within: result) {
                result[lower..<upper].backgroundColor = Theme.accent.opacity(0.2)
                result[lower..<upper].inlinePresentationIntent = .stronglyEmphasized
            }
            searchStart = found.upperBound
        }
        return result
    }
}

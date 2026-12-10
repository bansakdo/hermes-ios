// 구현 목적: 기억 화면의 글자 수·결과 요약·오류 문구를 서버 계산·문구 규칙과 맞춰 한곳에서 만든다.
// 디자인 패턴: 상태 없는 순수 함수 모음. 글자 수는 파이썬 len과 같게 유니코드 스칼라 수다.
import Foundation

enum MemoryPresentation {
    /// 항목 사이 구분자(서버 `"\n§\n".join`).
    private static let delimiter = "\n§\n"

    static func chars(_ s: String) -> Int { s.unicodeScalars.count }

    /// old를 빼고 new(앞뒤 공백 제거)를 넣은 항목 목록의 합친 길이. old가 nil이면 추가, new가 nil이면 삭제.
    static func projectedChars(state: MemoryTargetState, replacing old: String?, with new: String?) -> Int {
        var entries = state.entries
        var at: Int?
        if let old, let i = entries.firstIndex(of: old) { entries.remove(at: i); at = i }
        if let new {
            let text = new.trimmingCharacters(in: .whitespacesAndNewlines)
            entries.insert(text, at: min(at ?? entries.count, entries.count))
        }
        return chars(entries.joined(separator: delimiter))
    }

    static func countText(_ chars: Int, limit: Int) -> String {
        "\(grouped(chars))/\(grouped(limit))자"
    }

    private static func grouped(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: "en_US")
        return f.string(from: NSNumber(value: n)) ?? String(n)
    }

    /// `13곳 중 9곳 반영 · 4곳 해당 항목 없음`. 순서: 반영 → 이미 있음 → 해당 항목 없음 → 실패, 0은 생략.
    /// 실패가 있으면 프로필과 사유를 붙인다: `… · 2곳 실패: support(한도 초과), beta(보안 검사)`.
    static func summary(_ results: [MemoryScopeResult]) -> String {
        let parts: [(String, String)] = [("applied", "반영"), ("exists", "이미 있음"), ("missing", "해당 항목 없음"), ("failed", "실패")]
        let counts = parts.map { status, label in (results.filter { $0.status == status }.count, label) }
        let tail = counts.filter { $0.0 > 0 }.map { "\($0.0)곳 \($0.1)" }
        guard let first = tail.first else { return "\(results.count)곳 중 0곳 반영" }
        let text = (["\(results.count)곳 중 \(first)"] + tail.dropFirst()).joined(separator: " · ")
        let failed = results.filter { $0.status == "failed" }.map { "\($0.profile)(\(reason($0.error)))" }
        return failed.isEmpty ? text : text + ": " + failed.joined(separator: ", ")
    }

    /// 실패 사유 짧은 문구(모든 프로필 결과·승인 카드 공용). 모르는 코드는 `알 수 없는 오류`.
    static func reason(_ code: String?) -> String {
        switch code {
        case "over_limit": "한도 초과"
        case "blocked": "보안 검사"
        case "changed": "항목이 바뀜"
        case "drift": "파일 형식 오류"
        case "invalid": "잘못된 요청"
        case "disabled": "대화에 넣기 꺼짐"
        default: "알 수 없는 오류"
        }
    }

    static func errorText(_ code: String?) -> String {
        switch code {
        case "over_limit": "저장 불가: 한도 초과"
        case "blocked": "저장 불가: 보안 검사"
        case "changed": "항목이 바뀌어 저장 안 됨"
        case "drift": "저장 불가: 파일 형식 오류"
        case "invalid": "저장 불가: 빈 내용 또는 구분자"
        case "disabled": "저장 불가: 대화에 넣기 꺼짐"
        default: "저장 실패"
        }
    }
}

// 구현 목적: 여러 화면이 같이 쓰는 VoiceOver 문구 규칙(홈 줄·새 대화 이어서 하기 줄 등).
import Foundation

enum AccessibilityText {
    /// 줄 하나를 `제목, 아래 줄`로 읽는다. 아래 줄이 없거나 비면 제목만.
    static func row(title: String, subtitle: String?) -> String {
        guard let subtitle, !subtitle.isEmpty else { return title }
        return "\(title), \(subtitle)"
    }
}

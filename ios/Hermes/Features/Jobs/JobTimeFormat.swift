// 구현 목적: 작업 목록·상세에 보여 줄 짧은 시각 문자열. 오늘이면 HH:mm, 아니면 M/d HH:mm.
import Foundation

enum JobTimeFormat {
    /// 읽을 수 없는 문자열은 그대로 돌려준다. `calendar`의 시간대로 바꿔 비교·표시한다.
    static func short(_ iso: String, now: Date = Date(), calendar: Calendar = .current) -> String {
        guard let date = Date(serverTimestamp: iso) else { return iso }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        let time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        if calendar.isDate(date, inSameDayAs: now) { return time }
        return "\(c.month ?? 0)/\(c.day ?? 0) \(time)"
    }

    /// 실행 기록용: 항상 M/d HH:mm. 읽을 수 없으면 그대로.
    static func dated(_ iso: String, calendar: Calendar = .current) -> String {
        guard let date = Date(serverTimestamp: iso) else { return iso }
        let c = calendar.dateComponents([.month, .day, .hour, .minute], from: date)
        return "\(c.month ?? 0)/\(c.day ?? 0) " + String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
    }
}

// 구현 목적: 스트리밍 글을 일정 간격에 한 번만 처리하되, 마지막 글은 반드시 처리한다(앞 끝 즉시 + 뒤 끝 지연 방식).
// 설계: 시계와 지연 실행을 주입받아 단위 테스트할 수 있다. 지연된 처리는 실행 시점의 최신 글을 읽는다.
import Foundation

@MainActor
final class ThrottledLatest {
    typealias Cancel = () -> Void
    typealias Schedule = (_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> Cancel

    private let interval: TimeInterval
    private let now: () -> TimeInterval
    private let schedule: Schedule
    private let apply: (String) -> Void
    private var latest: String?
    private var lastFire: TimeInterval?
    private var cancelScheduled: Cancel?

    init(interval: TimeInterval, now: @escaping () -> TimeInterval, schedule: @escaping Schedule,
         apply: @escaping (String) -> Void) {
        self.interval = interval
        self.now = now
        self.schedule = schedule
        self.apply = apply
    }

    func submit(_ text: String) {
        latest = text
        if cancelScheduled != nil { return } // 이미 지연 처리가 예약돼 있고, 그때 최신 글을 읽는다.
        if let lastFire, now() - lastFire < interval {
            cancelScheduled = schedule(interval - (now() - lastFire)) { [weak self] in
                self?.cancelScheduled = nil
                self?.fire()
            }
            return
        }
        fire()
    }

    /// 예약을 취소하고 곧바로 처리한다(처음 한 번·스트리밍 시작).
    func flush(_ text: String) {
        cancel()
        latest = text
        fire()
    }

    func cancel() {
        cancelScheduled?()
        cancelScheduled = nil
    }

    private func fire() {
        guard let text = latest else { return }
        latest = nil
        lastFire = now()
        apply(text)
    }
}

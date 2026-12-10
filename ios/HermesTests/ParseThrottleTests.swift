import XCTest
@testable import Hermes

@MainActor
final class ParseThrottleTests: XCTestCase {
    private var clock: TimeInterval = 0
    private var scheduled: [(delay: TimeInterval, work: @MainActor () -> Void, cancelled: Bool)] = []
    private var applied: [String] = []

    private func makeThrottle() -> ThrottledLatest {
        ThrottledLatest(
            interval: 0.1, now: { [unowned self] in clock },
            schedule: { [unowned self] delay, work in
                scheduled.append((delay, work, false))
                let index = scheduled.count - 1
                return { [unowned self] in scheduled[index].cancelled = true }
            },
            apply: { [unowned self] in applied.append($0) })
    }

    private func runScheduled(at time: TimeInterval) {
        clock = time
        for item in scheduled where !item.cancelled { item.work() }
        scheduled.removeAll()
    }

    func testFirstSubmitAppliesImmediately() {
        let t = makeThrottle()
        t.submit("a")
        XCTAssertEqual(applied, ["a"])
    }

    func testBurstAppliesLeadingThenLatestOnTrailing() {
        let t = makeThrottle()
        t.submit("a")
        clock = 0.02; t.submit("ab")
        clock = 0.05; t.submit("abc")
        XCTAssertEqual(applied, ["a"])
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(scheduled[0].delay, 0.08, accuracy: 0.001)
        runScheduled(at: 0.1)
        XCTAssertEqual(applied, ["a", "abc"]) // 마지막 글이 사라지지 않는다.
    }

    func testSubmitAfterIntervalAppliesImmediately() {
        let t = makeThrottle()
        t.submit("a")
        clock = 0.5; t.submit("ab")
        XCTAssertEqual(applied, ["a", "ab"])
        XCTAssertTrue(scheduled.isEmpty)
    }

    func testCancelDropsPendingAndLaterSubmitSchedulesAgain() {
        let t = makeThrottle()
        t.submit("a")
        clock = 0.02; t.submit("ab")
        t.cancel()
        runScheduled(at: 0.1)
        XCTAssertEqual(applied, ["a"])
        clock = 0.05; t.submit("abc")
        XCTAssertEqual(scheduled.count, 1)
        runScheduled(at: 0.1)
        XCTAssertEqual(applied, ["a", "abc"])
    }

    func testFlushAppliesNowAndCancelsPending() {
        let t = makeThrottle()
        t.submit("a")
        clock = 0.02; t.submit("ab")
        t.flush("abc")
        XCTAssertEqual(applied, ["a", "abc"])
        runScheduled(at: 0.1)
        XCTAssertEqual(applied, ["a", "abc"])
    }
}

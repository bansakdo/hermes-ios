import XCTest
@testable import Hermes

final class JobTimeFormatTests: XCTestCase {
    private var kst: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "Asia/Seoul")!
        return c
    }
    private func now(_ iso: String) -> Date { Date(serverTimestamp: iso)! }

    func testTodayShowsTimeOnly() {
        let n = now("2026-11-16T10:00:00+09:00")
        XCTAssertEqual(JobTimeFormat.short("2026-11-16T21:30:00+09:00", now: n, calendar: kst), "21:30")
        XCTAssertEqual(JobTimeFormat.short("2026-11-16T04:05:00.123456+09:00", now: n, calendar: kst), "04:05")
    }

    func testOtherDayShowsDateAndTime() {
        let n = now("2026-11-16T10:00:00+09:00")
        XCTAssertEqual(JobTimeFormat.short("2026-11-17T04:00:00+09:00", now: n, calendar: kst), "11/17 04:00")
        XCTAssertEqual(JobTimeFormat.short("2026-12-01T09:07:00+09:00", now: n, calendar: kst), "12/1 09:07")
    }

    func testConvertsOffsetToCalendarTimeZone() {
        let n = now("2026-11-16T10:00:00+09:00")
        // UTC 2026-11-16T20:00 is already 11/17 05:00 in Seoul.
        XCTAssertEqual(JobTimeFormat.short("2026-11-16T20:00:00+00:00", now: n, calendar: kst), "11/17 05:00")
    }

    func testUnparseableReturnsInput() {
        XCTAssertEqual(JobTimeFormat.short("곧", now: Date(), calendar: kst), "곧")
    }
}

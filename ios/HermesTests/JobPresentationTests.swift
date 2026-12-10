import SwiftUI
import XCTest
@testable import Hermes

private func job(enabled: Bool, state: String?, running: Bool = false) -> CronJob {
    CronJob(id: "j", name: "작업", scheduleText: "30분마다", scheduleRaw: nil, enabled: enabled, state: state,
            nextRunAt: nil, lastRunAt: nil, lastResult: nil, lastStatus: nil, failureStreak: 0,
            running: running, lastError: nil)
}

final class JobPresentationTests: XCTestCase {
    func testDeliverTextFromServerLabels() throws {
        var j = job(enabled: true, state: "scheduled")
        XCTAssertNil(JobPresentation.deliverText(j), "older server: no row")
        j.deliverLabels = []
        XCTAssertNil(JobPresentation.deliverText(j))
        j.deliverLabels = ["편지함(앱)", "discord · 일반 (서버)"]
        XCTAssertEqual(JobPresentation.deliverText(j), "편지함(앱), discord · 일반 (서버)")
        let json = #"{"id":"j","name":"n","schedule_text":"30분마다","schedule_raw":"every 30m","enabled":true,"state":"scheduled","next_run_at":null,"last_run_at":null,"last_result":null,"last_status":null,"failure_streak":0,"running":false,"last_error":null,"deliver_labels":["편지함(앱)"]}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        XCTAssertEqual(try decoder.decode(CronJob.self, from: Data(json.utf8)).deliverLabels, ["편지함(앱)"])
    }

    func testActiveJob() {
        let p = JobPresentation(job(enabled: true, state: "scheduled"))
        XCTAssertEqual(p.status, .active)
        XCTAssertNil(p.statusText)
        XCTAssertEqual(p.swipe, .pause)
        XCTAssertTrue(p.canRun)
        XCTAssertNil(p.runHint)
    }

    func testPausedJob() {
        let p = JobPresentation(job(enabled: false, state: "paused"))
        XCTAssertEqual(p.status, .paused)
        XCTAssertEqual(p.statusText, "일시정지됨")
        XCTAssertEqual(p.swipe, .resume)
        XCTAssertFalse(p.canRun)
        XCTAssertEqual(p.runHint, "일시정지된 작업은 먼저 재개 필요")
    }

    func testCompletedJobIsTerminal() {
        let p = JobPresentation(job(enabled: false, state: "completed"))
        XCTAssertEqual(p.status, .completed)
        XCTAssertEqual(p.statusText, "완료됨")
        XCTAssertNil(p.swipe)
        XCTAssertFalse(p.canRun)
        XCTAssertEqual(p.runHint, "완료된 작업은 다시 실행 불가")
    }

    func testRunningJob() {
        let p = JobPresentation(job(enabled: true, state: "scheduled", running: true))
        XCTAssertEqual(p.status, .running)
        XCTAssertEqual(p.statusText, "실행 중")
        XCTAssertEqual(p.swipe, .pause)
        XCTAssertNil(p.runHint)
    }
}

final class JobsPollingTests: XCTestCase {
    func testPollsOnlyOnJobsTabWhileActive() {
        let tabs: [AppNavigation.Tab] = [.chat, .inbox, .jobs, .settings]
        let phases: [ScenePhase] = [.active, .inactive, .background]
        for tab in tabs {
            for phase in phases {
                XCTAssertEqual(JobsPolling.shouldPoll(tab: tab, scenePhase: phase),
                               tab == .jobs && phase == .active, "\(tab) \(phase)")
            }
        }
    }
}

final class JobRunPresentationTests: XCTestCase {
    private var utc: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(type, from: Data(json.utf8))
    }

    func testRunsDecodeAndStatusPill() throws {
        let runs = try decode([JobRun].self, """
        [{"id":"r1","started_at":"2026-11-18T04:00:00+00:00","status":"failed","duration_s":42.0,"has_output":true},
         {"id":7,"started_at":null,"status":"ok","duration_s":null,"has_output":false},
         {"id":"r3","started_at":"2026-11-16T04:00:00+00:00","status":"undelivered","duration_s":39.4,"has_output":true}]
        """)
        XCTAssertEqual(runs.map(\.id), ["r1", "7", "r3"])
        XCTAssertEqual(runs[0].durationS, 42)
        XCTAssertNil(runs[1].startedAt)
        XCTAssertEqual(runs.map { JobRunPresentation.statusText($0.status) }, ["실패", "성공", "전달 실패"])
        XCTAssertEqual(runs.map { JobRunPresentation.isFailure($0.status) }, [true, false, true])
    }

    func testRunHeaderText() {
        XCTAssertEqual(JobRunPresentation.headerText(status: "failed", startedAt: "2026-11-18T04:00:00+00:00",
                                                     durationS: 42, calendar: utc), "실패 · 11/18 04:00 · 42초")
        XCTAssertEqual(JobRunPresentation.headerText(status: "ok", startedAt: "2026-11-18T04:00:00+00:00",
                                                     durationS: 72.4, calendar: utc), "성공 · 11/18 04:00 · 1분 12초")
        XCTAssertEqual(JobRunPresentation.headerText(status: "undelivered", startedAt: nil, durationS: nil,
                                                     calendar: utc), "전달 실패")
        XCTAssertEqual(JobRunPresentation.durationText(120), "2분")
    }

    func testRunDetailDecodesInboxItemId() throws {
        let detail = try decode(JobRunDetail.self, """
        {"id":"r1","started_at":"2026-11-18T04:00:00+00:00","status":"ok","duration_s":1,
         "error":null,"output":"hi","output_truncated":true,"inbox_item_id":"i9"}
        """)
        XCTAssertEqual(detail.inboxItemId, "i9")
        XCTAssertEqual(detail.outputTruncated, true)
    }

    @MainActor
    func testOpenInboxItemSetsPathAndTab() {
        let nav = AppNavigation(tab: .jobs)
        nav.openInboxItem("i9")
        XCTAssertEqual(nav.inboxPath, [.item("i9")])
        XCTAssertEqual(nav.tab, .inbox)
    }

    func testInboxDetailPhase() {
        XCTAssertEqual(InboxDetailView.phase(itemExists: true, refreshed: false), .content)
        XCTAssertEqual(InboxDetailView.phase(itemExists: false, refreshed: false), .loading)
        XCTAssertEqual(InboxDetailView.phase(itemExists: false, refreshed: true), .missing)
    }

    func testRunDetailMissingOutputShowsNone() throws {
        let detail = try decode(JobRunDetail.self, """
        {"id":"r1","started_at":"2026-11-18T04:00:00+00:00","status":"failed","duration_s":42,
         "error":"boom","output":"","output_truncated":false}
        """)
        XCTAssertNil(detail.inboxItemId)
        XCTAssertNil(JobRunPresentation.outputText(detail.output, truncated: false))
        XCTAssertNil(JobRunPresentation.outputText(nil, truncated: false))
        XCTAssertEqual(JobRunPresentation.noOutputText, "출력 없음")
        XCTAssertEqual(JobRunPresentation.outputText("abc", truncated: true), "abc…")
        XCTAssertEqual(JobRunPresentation.outputText("abc", truncated: false), "abc")
    }
}

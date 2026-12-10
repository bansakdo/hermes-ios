import XCTest
@testable import Hermes

private func job(_ id: String, enabled: Bool = true, running: Bool = false, state: String? = nil,
                 lastRunAt: String? = nil) -> CronJob {
    CronJob(id: id, name: "작업 \(id)", scheduleText: "30분마다", scheduleRaw: "every 30m", enabled: enabled,
            state: state ?? (enabled ? "scheduled" : "paused"),
            nextRunAt: enabled ? "2026-11-16T10:00:00+09:00" : nil,
            lastRunAt: lastRunAt, lastResult: nil, lastStatus: nil, failureStreak: 0, running: running,
            lastError: nil)
}

@MainActor
final class JobsStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: JobsStore!

    override func setUp() async throws {
        api = FakeAPI()
        store = JobsStore(api: api, normalInterval: .milliseconds(20), fastInterval: .milliseconds(5),
                          fastWindow: .seconds(1))
    }

    override func tearDown() async throws { store.stopPolling() }

    private func waitUntil(_ cond: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(2)
        while !cond(), ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(2)) }
    }

    func testRefreshLoadsJobsAndTickerFlag() async {
        api.jobsScript = [[job("a"), job("b", enabled: false)]]
        api.jobsTickerStale = true
        await store.refresh()
        XCTAssertEqual(store.jobs.map(\.id), ["a", "b"])
        XCTAssertTrue(store.tickerStale)
    }

    func testPauseOptimisticAndRevertsOnFailure() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.jobActionResult = .failure(.server(500))
        await store.setPaused("a", true)
        XCTAssertEqual(api.jobActionCalls, ["pause:a"])
        XCTAssertTrue(store.jobs[0].enabled)
        XCTAssertEqual(store.errorMessage, "작업 변경 실패 · 다시 시도 필요")
    }

    func testPauseSuccessAppliesServerJob() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.jobActionResult = .success(job("a", enabled: false))
        await store.setPaused("a", true)
        XCTAssertFalse(store.jobs[0].enabled)
        XCTAssertNil(store.jobs[0].nextRunAt)
        XCTAssertNil(store.errorMessage)
        api.jobActionResult = .success(job("a"))
        await store.setPaused("a", false)
        XCTAssertEqual(api.jobActionCalls, ["pause:a", "resume:a"])
        XCTAssertTrue(store.jobs[0].enabled)
    }

    func testRunNowPausedConflictReturnsFalse() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.jobActionResult = .failure(.jobConflict("paused", job("a", enabled: false)))
        let ok = await store.runNow("a")
        XCTAssertFalse(ok)
        XCTAssertFalse(store.jobs[0].enabled)
        XCTAssertTrue(store.pendingRun.isEmpty)
        XCTAssertNil(store.errorMessage)
    }

    func testResumeNotResumableRevertsAndAppliesServerJob() async {
        let completed = job("a", enabled: false, state: "completed")
        api.jobsScript = [[completed]]
        await store.refresh()
        var server = completed
        server.name = "서버 이름"
        api.jobActionResult = .failure(.jobConflict("not resumable", server))
        await store.setPaused("a", false)
        XCTAssertEqual(api.jobActionCalls, ["resume:a"])
        XCTAssertFalse(store.jobs[0].enabled)
        XCTAssertEqual(store.jobs[0].name, "서버 이름")
        XCTAssertEqual(store.jobs[0].state, "completed")
        XCTAssertEqual(store.errorMessage, "다시 켤 수 없는 작업")
    }

    func testRunNowNotRunnableSetsMessage() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        let server = job("a", enabled: false, state: "completed")
        api.jobActionResult = .failure(.jobConflict("not runnable", server))
        let ok = await store.runNow("a")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.jobs[0].state, "completed")
        XCTAssertTrue(store.pendingRun.isEmpty)
        XCTAssertEqual(store.errorMessage, "지금 실행할 수 없는 작업")
    }

    func testRunNowOtherErrorSetsMessage() async {
        api.jobActionResult = .failure(.unreachable)
        let ok = await store.runNow("a")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.errorMessage, "작업 변경 실패 · 다시 시도 필요")
    }

    func testPollingStopsWhenTabHidden() async {
        api.jobsScript = [[job("a")]]
        store.startPolling()
        store.startPolling()  // 멱등
        await waitUntil { self.api.jobsCalls >= 3 }
        XCTAssertGreaterThanOrEqual(api.jobsCalls, 3)
        store.stopPolling()
        try? await Task.sleep(for: .milliseconds(30))  // 진행 중이던 호출이 끝나길 기다린다
        let after = api.jobsCalls
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.jobsCalls, after)
    }

    func testPollingFailureKeepsDataWithoutMessage() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.jobsError = .unreachable
        store.startPolling()
        await waitUntil { self.api.jobsCalls >= 3 }
        store.stopPolling()
        XCTAssertEqual(store.jobs.map(\.id), ["a"])
        XCTAssertNil(store.errorMessage)
    }

    func testFastPollingEndsWhenJobFinishes() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.jobActionResult = .success(job("a"))
        let ok = await store.runNow("a")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.pendingRun, ["a"])
        api.jobsScript = [[job("a")], [job("a", running: true)], [job("a", running: true)], [job("a")]]
        store.startPolling()
        await waitUntil { self.store.pendingRun.isEmpty }
        store.stopPolling()
        XCTAssertTrue(store.pendingRun.isEmpty)
        XCTAssertFalse(store.jobs[0].running)
    }

    func testFastRunFinishesWhenLastRunAtChanges() async {
        // 폴링 사이에 시작·종료가 다 끝나 running=true를 한 번도 못 본 경우.
        store = JobsStore(api: api, normalInterval: .milliseconds(20), fastInterval: .milliseconds(5),
                          fastWindow: .seconds(30))
        let before = job("a", lastRunAt: "2026-11-16T09:00:00+09:00")
        api.jobsScript = [[before]]
        await store.refresh()
        api.jobActionResult = .success(before)
        _ = await store.runNow("a")
        XCTAssertEqual(store.pendingRun, ["a"])
        await store.refresh()
        XCTAssertEqual(store.pendingRun, ["a"])  // 같은 lastRunAt이면 아직 기다린다
        api.jobsScript = [[job("a", lastRunAt: "2026-11-16T09:30:05+09:00")]]
        await store.refresh()
        XCTAssertTrue(store.pendingRun.isEmpty)
    }

    func testPendingRunExpiresAfterFastWindow() async {
        store = JobsStore(api: api, normalInterval: .milliseconds(20), fastInterval: .milliseconds(5),
                          fastWindow: .milliseconds(60))
        api.jobsScript = [[job("a")]]
        api.jobActionResult = .success(job("a"))
        _ = await store.runNow("a")
        store.startPolling()
        await waitUntil { self.store.pendingRun.isEmpty }
        store.stopPolling()
        XCTAssertTrue(store.pendingRun.isEmpty)
    }

    func testFirstLoadFailureThenSuccess() async {
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(store.loadFailed)
        api.jobsError = .unreachable
        await store.refresh()
        XCTAssertFalse(store.loaded)
        XCTAssertTrue(store.loadFailed)
        api.jobsError = nil
        api.jobsScript = [[job("a")]]
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
        // 한 번 불러온 뒤의 실패는 loadFailed를 켜지 않는다.
        api.jobsError = .unreachable
        await store.refresh()
        XCTAssertTrue(store.loaded)
        XCTAssertFalse(store.loadFailed)
        XCTAssertEqual(store.jobs.map(\.id), ["a"])
    }

    /// 폴링을 멈춰 진행 중인 요청이 취소돼도 첫 불러오기 실패로 보지 않는다.
    func testCancelledRefreshLeavesStateUntouched() async {
        api.cancelReads = true
        await store.refresh()
        XCTAssertFalse(store.loaded)
        XCTAssertFalse(store.loadFailed)
    }

    func testStalePollDoesNotRevertOptimisticPause() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        // 일시정지 전에 시작한 느린 폴링: 응답은 enabled=true 상태를 담고 있다.
        api.jobsGate = { try? await Task.sleep(for: .milliseconds(150)) }
        let poll = Task { await self.store.refresh() }
        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))
        api.jobActionResult = .success(job("a", enabled: false))
        await store.setPaused("a", true)
        XCTAssertFalse(store.jobs[0].enabled)
        await poll.value
        XCTAssertFalse(store.jobs[0].enabled)
    }

    private func detail(editable: Bool = true) -> JobDetail {
        JobDetail(job: job("a"), form: JobFormData(
            name: "백업", prompt: "p", schedule: ScheduleSpec(kind: "interval", minutes: 30, time: nil, days: nil, expr: nil),
            deliver: ["hermes-app"], model: nil, reasoning: nil, enabled: true, editable: editable))
    }

    func testCreateInsertsJobAndReportsSuccess() async {
        api.createJobResult = .success(job("new"))
        var form = JobFormModel(); form.name = "n"; form.prompt = "p"
        let ok = await store.create(form)
        XCTAssertTrue(ok)
        XCTAssertEqual(store.jobs.map(\.id), ["new"])
        XCTAssertEqual(store.lastSuccessNotice, "저장됨")
        XCTAssertNil(store.lastMutationError)
    }

    func testCreateFailureMessages() async {
        api.createJobResult = .failure(.unreachable)
        let form = JobFormModel()
        _ = await store.create(form)
        XCTAssertEqual(store.lastMutationError, "저장 실패 · 연결 확인 필요")
        XCTAssertNil(store.lastSuccessNotice)
    }

    func testUpdateReplacesAndConflictKeepsServerJob() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        api.updateJobResult = .success(job("a", enabled: false))
        let original = JobFormModel()
        var edited = original; edited.name = "새 이름"
        let ok = await store.update(id: "a", edited, original: original)
        XCTAssertEqual(ok, .saved)
        XCTAssertFalse(store.jobs[0].enabled)
        XCTAssertEqual(api.updateJobCalls.first?.id, "a")
        api.updateJobResult = .failure(.jobConflict("not resumable", job("a", enabled: false)))
        let second = await store.update(id: "a", edited, original: original)
        XCTAssertEqual(second, .partial)
        XCTAssertFalse(store.jobs[0].enabled, "list re-synced to the server job")
        XCTAssertEqual(store.lastMutationError, "저장됨 · 재개 불가")
        XCTAssertNil(store.lastSuccessNotice)
        api.updateJobResult = .failure(.unreachable)
        let third = await store.update(id: "a", edited, original: original)
        XCTAssertEqual(third, .failed)
    }

    func testUpdateSendsOnlyChangedFields() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        let original = JobFormModel(form: detail().form)
        var edited = original
        edited.name = "새 이름"
        api.updateJobResult = .success(job("a"))
        _ = await store.update(id: "a", edited, original: original)
        XCTAssertEqual(api.updateJobCalls.last.map { Set($0.body.keys) }, ["name"])
        XCTAssertEqual(api.updateJobCalls.last?.body["name"] as? String, "새 이름")
    }

    func testUnchangedFormSendsNothing() async {
        let original = JobFormModel(form: detail().form)
        let result = await store.update(id: "a", original, original: original)
        XCTAssertEqual(result, .saved)
        XCTAssertTrue(api.updateJobCalls.isEmpty)
        XCTAssertEqual(store.lastSuccessNotice, "저장됨")
    }

    func testPauseFromListNotUndoneBySavingUnrelatedField() async {
        api.jobsScript = [[job("a")]]
        await store.refresh()
        let original = JobFormModel(form: detail().form)  // the form was opened while the job was on
        api.jobActionResult = .success(job("a", enabled: false))
        await store.setPaused("a", true)  // paused from the list meanwhile
        var edited = original
        edited.prompt = "새 할 일"
        api.updateJobResult = .success(job("a", enabled: false))
        _ = await store.update(id: "a", edited, original: original)
        let body = api.updateJobCalls.last?.body ?? [:]
        XCTAssertNil(body["enabled"], "the form's stale enabled=true is not sent")
        XCTAssertNil(body["schedule"], "an untouched schedule is not re-sent")
        XCTAssertEqual(Set(body.keys), ["prompt"])
        XCTAssertFalse(store.jobs[0].enabled)
    }

    func testDuplicateKeepsProviderlessPin() async {
        var d = detail()
        d.form.model = JobModelPin(provider: nil, id: "gpt-x")
        api.jobDetailResult = .success(d)
        api.targetsValue = [JobTarget(value: "hermes-app", label: "편지함(앱)", creatable: true)]
        api.createJobResult = .success(job("copy"))
        _ = await store.duplicate(id: "a")
        let model = api.createJobBodies.last?["model"] as? [String: Any]
        XCTAssertEqual(model?["id"] as? String, "gpt-x")
        XCTAssertTrue(model?["provider"] is NSNull)
    }

    func testDuplicatePostsSameValuesWithCopyName() async {
        api.jobDetailResult = .success(detail())
        api.createJobResult = .success(job("copy"))
        let ok = await store.duplicate(id: "a")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.createJobBodies.first?["name"] as? String, "백업 복사본")
        XCTAssertEqual(api.createJobBodies.first?["prompt"] as? String, "p")
        XCTAssertEqual(store.lastSuccessNotice, "저장됨")
    }

    func testDuplicateDropsNonCreatableTargets() async {
        var d = detail()
        d.form.deliver = ["local", "discord:1", "hermes-app"]
        api.jobDetailResult = .success(d)
        api.targetsValue = [JobTarget(value: "hermes-app", label: "편지함(앱)", creatable: true),
                            JobTarget(value: "local", label: "local", creatable: false),
                            JobTarget(value: "discord:1", label: "Discord", creatable: true)]
        api.createJobResult = .success(job("copy"))
        _ = await store.duplicate(id: "a")
        XCTAssertEqual(api.createJobBodies.last?["deliver"] as? [String], ["discord:1", "hermes-app"])
        d.form.deliver = ["local"]
        api.jobDetailResult = .success(d)
        _ = await store.duplicate(id: "a")
        XCTAssertEqual(api.createJobBodies.last?["deliver"] as? [String], ["hermes-app"])
    }

    func testPreviewDistinguishesInvalidFromUnavailable() async {
        api.previewResult = .failure(.badRequest("x"))
        let invalid = await store.preview(["kind": "cron"])
        XCTAssertEqual(invalid, .invalid)
        api.previewResult = .failure(.unreachable)
        let down = await store.preview(["kind": "cron"])
        XCTAssertEqual(down, .unavailable)
        api.previewResult = .success(SchedulePreview(text: "t", nextRun: nil))
        let ok = await store.preview(["kind": "cron"])
        XCTAssertEqual(ok, .ok(SchedulePreview(text: "t", nextRun: nil)))
    }

    func testDuplicateRefusesNonEditable() async {
        api.jobDetailResult = .success(detail(editable: false))
        let ok = await store.duplicate(id: "a")
        XCTAssertFalse(ok)
        XCTAssertTrue(api.createJobBodies.isEmpty)
        XCTAssertEqual(store.lastMutationError, "복제 불가 · 앱에서 편집 불가 항목")
    }

    func testDeleteRemovesJob() async {
        api.jobsScript = [[job("a"), job("b")]]
        await store.refresh()
        let ok = await store.delete(id: "a")
        XCTAssertTrue(ok)
        XCTAssertEqual(store.jobs.map(\.id), ["b"])
        XCTAssertEqual(api.deletedJobs, ["a"])
    }

    func testDeleteConflictMessage() async {
        api.jobsScript = [[job("a", running: true)]]
        await store.refresh()
        api.deleteJobError = .jobConflict("running", nil)
        let ok = await store.delete(id: "a")
        XCTAssertFalse(ok)
        XCTAssertEqual(store.jobs.map(\.id), ["a"])
        XCTAssertEqual(store.lastMutationError, "삭제 실패 · 실행 중")
        api.deleteJobError = .unreachable
        _ = await store.delete(id: "a")
        XCTAssertEqual(store.lastMutationError, "삭제 실패 · 연결 확인 필요")
    }
    func testRunsAndDetailPassThroughAndNilOnFailure() async {
        let run = JobRun(id: "r1", startedAt: "2026-11-18T04:00:00+09:00", status: "ok", durationS: 3, hasOutput: true)
        api.runsResult = .success([run])
        let runs = await store.runs(jobId: "a")
        XCTAssertEqual(runs, [run])
        XCTAssertEqual(api.runsCalls.first?.id, "a")
        XCTAssertEqual(api.runsCalls.first?.limit, 20)
        api.runsResult = .failure(.server(500))
        let failed = await store.runs(jobId: "a")
        XCTAssertNil(failed)
        let none = await store.runDetail(jobId: "a", runId: "r1")
        XCTAssertNil(none)
        let detail = JobRunDetail(id: "r1", startedAt: nil, status: "ok", durationS: nil, error: nil, output: "x",
                                  outputTruncated: false, inboxItemId: "i1")
        api.runDetailResult = .success(detail)
        let got = await store.runDetail(jobId: "a", runId: "r1")
        XCTAssertEqual(got, detail)
    }
}

final class JobsAPIClientTests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var client: APIClient!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private let pausedJSON = """
    {"id":"j1","name":"백업","schedule_text":"매일 04:00","schedule_raw":"0 4 * * *","enabled":false,\
    "state":"paused","next_run_at":null,"last_run_at":"2026-11-15T04:00:00+09:00","last_result":null,\
    "last_status":null,"failure_streak":0,"running":false,"last_error":null}
    """

    func testDecodesJobsEnvelopeWithPausedJob() async throws {
        let json = "{\"jobs\":[\(pausedJSON)],\"ticker_stale\":true}"
        StubURLProtocol.handler = { _ in (200, Data(json.utf8)) }
        let env = try await client.jobs()
        XCTAssertTrue(env.tickerStale)
        XCTAssertEqual(env.jobs.count, 1)
        let j = env.jobs[0]
        XCTAssertEqual(j.scheduleText, "매일 04:00")
        XCTAssertEqual(j.scheduleRaw, "0 4 * * *")
        XCTAssertFalse(j.enabled)
        XCTAssertNil(j.nextRunAt)
        XCTAssertNil(j.lastResult)
        XCTAssertEqual(j.failureStreak, 0)
    }

    func testRunConflictCarriesErrorAndJob() async throws {
        let json = "{\"error\":\"paused\",\"job\":\(pausedJSON)}"
        StubURLProtocol.handler = { _ in (409, Data(json.utf8)) }
        do {
            _ = try await client.runJob(id: "j1")
            XCTFail("should throw")
        } catch let APIError.jobConflict(reason, job) {
            XCTAssertEqual(reason, "paused")
            XCTAssertEqual(job?.id, "j1")
        }
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/jobs/j1/run")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
    }

    func testPauseDecodesJobEnvelope() async throws {
        StubURLProtocol.handler = { _ in (200, Data("{\"job\":\(self.pausedJSON)}".utf8)) }
        let j = try await client.pauseJob(id: "j1")
        XCTAssertEqual(j.id, "j1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/jobs/j1/pause")
    }

    func testDeleteConflictAndPreviewErrorMapping() async throws {
        StubURLProtocol.handler = { _ in (409, Data("{\"error\":\"running\"}".utf8)) }
        do {
            try await client.deleteJob(id: "j1")
            XCTFail("should throw")
        } catch let APIError.jobConflict(reason, job) {
            XCTAssertEqual(reason, "running")
            XCTAssertNil(job)
        }
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        StubURLProtocol.handler = { _ in (400, Data("{\"error\":\"invalid schedule\"}".utf8)) }
        do {
            _ = try await client.schedulePreview(["kind": "cron", "expr": "x"])
            XCTFail("should throw")
        } catch APIError.badRequest { }
        StubURLProtocol.handler = { _ in (200, Data("{\"text\":\"매일 05:00\",\"next_run\":\"2026-11-19T05:00:00+09:00\"}".utf8)) }
        let p = try await client.schedulePreview(["kind": "daily", "time": "05:00"])
        XCTAssertEqual(p, SchedulePreview(text: "매일 05:00", nextRun: "2026-11-19T05:00:00+09:00"))
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/jobs/schedule-preview")
    }

    func testRunsRequestAndDecode() async throws {
        StubURLProtocol.handler = { _ in (200, Data("[{\"id\":\"r1\",\"started_at\":\"2026-11-18T04:00:00+09:00\",\"status\":\"ok\",\"duration_s\":3.0,\"has_output\":true}]".utf8)) }
        let runs = try await client.jobRuns(id: "j1", limit: 20)
        XCTAssertEqual(runs.first?.id, "r1")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/jobs/j1/runs")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.query, "limit=20")
    }
}

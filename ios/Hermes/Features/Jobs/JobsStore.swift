// 구현 목적: 예약 작업 목록·실행기 정지 여부를 들고, 작업 탭이 보이는 동안 폴링으로 최신 상태를 유지한다.
// 디자인 패턴: Hermes에 cron 시작·종료 훅이 없어 폴링한다. 지금 실행 직후에는 빠른 주기(2초)로 실행 시작→종료를 따라간다.
import Foundation
import Observation

@Observable @MainActor
final class JobsStore {
    private(set) var jobs: [CronJob] = []
    /// 예약 실행기(ticker)가 멈춘 것으로 보이면 true.
    private(set) var tickerStale = false
    /// 사용자 동작(일시정지·재개·지금 실행) 실패 문구. 백그라운드 폴링 실패는 남기지 않는다.
    var errorMessage: String?
    /// 지금 실행을 눌렀고 아직 "실행 중이 됐다가 끝남"을 못 본 작업.
    private(set) var pendingRun: Set<String> = []
    /// 목록을 한 번이라도 성공적으로 받았으면 true.
    private(set) var loaded = false
    /// 마지막 refresh가 실패했고 아직 한 번도 받은 적이 없으면 true. 받은 뒤의 실패는 기존 목록을 그대로 보여 준다.
    private(set) var loadFailed = false

    /// 만들기·수정·복제·삭제 결과. 성공(`저장됨`)은 경고색이 아니라서 실패와 따로 둔다.
    private(set) var lastSuccessNotice: String?
    private(set) var lastMutationError: String?

    static let savedText = "저장됨"
    static let deletedText = "삭제됨"
    static let saveFailedText = "저장 실패 · 연결 확인 필요"
    static let saveRejectedText = "저장 실패 · 입력 확인 필요"
    static let deleteFailedText = "삭제 실패 · 연결 확인 필요"
    static let deleteRunningText = "삭제 실패 · 실행 중"
    static let notDuplicableText = "복제 불가 · 앱에서 편집 불가 항목"
    static let actionFailedText = "작업 변경 실패 · 다시 시도 필요"
    static let partialSaveText = "저장됨 · 재개 불가"
    static let notResumableText = "다시 켤 수 없는 작업"
    static let notRunnableText = "지금 실행할 수 없는 작업"

    @ObservationIgnored private let api: HermesAPI
    @ObservationIgnored private let normalInterval: Duration
    @ObservationIgnored private let fastInterval: Duration
    @ObservationIgnored private let fastWindow: Duration
    @ObservationIgnored private var runStartedAt: [String: ContinuousClock.Instant] = [:]
    @ObservationIgnored private var seenRunning: Set<String> = []
    /// 지금 실행을 누를 때의 lastRunAt. 달라지면 폴링 사이에 실행이 끝난 것이다.
    @ObservationIgnored private var lastRunAtAtRun: [String: String?] = [:]
    /// setPaused·runNow가 시작될 때마다 올린다. 그 전에 요청한 폴링 응답은 낡은 것이라 버린다.
    @ObservationIgnored private var mutationEpoch = 0
    @ObservationIgnored private var pollTask: Task<Void, Never>?

    init(api: HermesAPI, normalInterval: Duration = .seconds(5), fastInterval: Duration = .seconds(2),
         fastWindow: Duration = .seconds(90)) {
        self.api = api
        self.normalInterval = normalInterval
        self.fastInterval = fastInterval
        self.fastWindow = fastWindow
    }

    /// 서버 상태로 바꾼다. 실패하면 그대로 둔다. 취소(폴링 멈춤)는 실패가 아니라 아무것도 바꾸지 않는다.
    func refresh() async {
        let epoch = mutationEpoch
        let env: JobsEnvelope
        do { env = try await api.jobs() } catch is CancellationError {
            return
        } catch {
            if epoch == mutationEpoch, !loaded { loadFailed = true }
            return
        }
        guard epoch == mutationEpoch else { return }
        loaded = true
        loadFailed = false
        jobs = env.jobs
        tickerStale = env.tickerStale
        reconcilePendingRun()
    }

    /// 낙관적으로 enabled를 바꾸고, 실패하면 되돌린다. 409(완료된 작업 등)면 서버의 작업으로 바꾼다.
    func setPaused(_ id: String, _ paused: Bool) async {
        mutationEpoch += 1
        errorMessage = nil
        guard let i = jobs.firstIndex(where: { $0.id == id }) else { return }
        let original = jobs[i].enabled
        jobs[i].enabled = !paused
        do {
            let updated = paused ? try await api.pauseJob(id: id) : try await api.resumeJob(id: id)
            replace(updated)
        } catch {
            if let j = jobs.firstIndex(where: { $0.id == id }) { jobs[j].enabled = original }
            if case let APIError.jobConflict("not resumable", job) = error {
                if let job { replace(job) }
                errorMessage = Self.notResumableText
            } else {
                errorMessage = Self.actionFailedText
            }
        }
    }

    /// 성공하면 true. 409(일시정지·실행 불가)면 서버의 작업으로 바꾸고 false.
    /// 일시정지는 화면이 이미 버튼을 막고 안내하므로 문구를 남기지 않는다.
    func runNow(_ id: String) async -> Bool {
        mutationEpoch += 1
        errorMessage = nil
        do {
            let updated = try await api.runJob(id: id)
            replace(updated)
            pendingRun.insert(id)
            runStartedAt[id] = ContinuousClock.now
            lastRunAtAtRun[id] = updated.lastRunAt
            seenRunning.remove(id)
            if updated.running { seenRunning.insert(id) }
            return true
        } catch APIError.jobConflict(let reason, let job) {
            if let job { replace(job) }
            if reason == "not runnable" { errorMessage = Self.notRunnableText }
            return false
        } catch {
            errorMessage = Self.actionFailedText
            return false
        }
    }

    func clearNotices() { lastSuccessNotice = nil; lastMutationError = nil }

    /// 수정 폼을 채울 값. 못 받으면 nil.
    func detail(id: String) async -> JobDetail? { try? await api.jobDetail(id: id) }

    func targets() async -> [JobTarget]? { try? await api.jobTargets() }

    /// 실행 기록(최신 20건). 못 받으면 nil.
    func runs(jobId: String) async -> [JobRun]? { try? await api.jobRuns(id: jobId, limit: 20) }

    func runDetail(jobId: String, runId: String) async -> JobRunDetail? {
        try? await api.jobRunDetail(id: jobId, runId: runId)
    }

    /// 모델 목록. 채팅 연결 상태를 건드리지 않는다. 못 받으면 nil.
    func models() async -> ModelCatalog? { try? await api.models() }

    enum PreviewResult: Equatable {
        case ok(SchedulePreview)
        /// 서버가 형식을 거절(400).
        case invalid
        /// 연결 실패·취소: 형식 문제가 아니다.
        case unavailable
    }

    func preview(_ schedule: [String: Any]) async -> PreviewResult {
        do { return .ok(try await api.schedulePreview(schedule)) } catch APIError.badRequest {
            return .invalid
        } catch { return .unavailable }
    }

    enum SaveResult: Equatable {
        case saved
        /// 서버가 일부만 저장했다(다시 켤 수 없음). 목록은 서버 값으로 맞췄다.
        case partial
        case failed
    }

    /// 새 작업을 만든다. 성공하면 true.
    func create(_ form: JobFormModel) async -> Bool {
        mutationEpoch += 1
        do {
            let job = try await api.createJob(form.payload())
            jobs.insert(job, at: 0)
            succeed(Self.savedText)
            return true
        } catch {
            fail(saveFailure(error))
            return false
        }
    }

    /// 작업을 고친다. 불러온 값(original)에서 바뀐 칸만 보내고, 바뀐 게 없으면 요청하지 않는다.
    /// 서버가 일부만 저장하고 409(다시 켤 수 없음)를 내면 서버의 작업으로 바꾸고 .partial.
    func update(id: String, _ form: JobFormModel, original: JobFormModel) async -> SaveResult {
        let body = form.changes(from: original)
        guard !body.isEmpty else {
            succeed(Self.savedText)
            return .saved
        }
        mutationEpoch += 1
        do {
            let job = try await api.updateJob(id: id, body)
            replace(job)
            succeed(Self.savedText)
            return .saved
        } catch APIError.jobConflict(_, let job) {
            // 다른 필드는 이미 저장됐다. 서버의 작업으로 맞추고 폼은 닫는다.
            if let job { replace(job) }
            fail(Self.partialSaveText)
            return .partial
        } catch {
            fail(saveFailure(error))
            return .failed
        }
    }

    /// 지금 값에 이름 뒤 ` 복사본`을 붙여 새 작업으로 만든다. 앱에서 편집할 수 없는 작업은 복제하지 않는다.
    func duplicate(id: String) async -> Bool {
        guard let detail = try? await api.jobDetail(id: id) else {
            fail(Self.saveFailedText)
            return false
        }
        guard detail.form.editable else {
            fail(Self.notDuplicableText)
            return false
        }
        var copy = JobFormModel(form: detail.form).duplicated()
        // 만들 수 없는 받을 곳(옛 값)은 빼고, 남는 게 없으면 편지함(앱)으로 보낸다.
        guard let targets = try? await api.jobTargets() else {
            fail(Self.saveFailedText)
            return false
        }
        let creatable = Set(targets.filter(\.creatable).map(\.value))
        copy.targets = copy.targets.intersection(creatable)
        if copy.targets.isEmpty { copy.targets = [JobFormModel.inboxTarget] }
        return await create(copy)
    }

    /// 지운다. 실행 중이면(409) 목록을 그대로 두고 false.
    func delete(id: String) async -> Bool {
        mutationEpoch += 1
        do {
            try await api.deleteJob(id: id)
            jobs.removeAll { $0.id == id }
            succeed(Self.deletedText)
            return true
        } catch APIError.jobConflict(let reason, _) {
            fail(reason == "running" ? Self.deleteRunningText : Self.deleteFailedText)
            return false
        } catch APIError.notFound {
            // 이미 없는 작업이면 목록에서만 뺀다.
            jobs.removeAll { $0.id == id }
            succeed(Self.deletedText)
            return true
        } catch {
            fail(Self.deleteFailedText)
            return false
        }
    }

    /// 작업 탭이 보일 때 호출. 이미 돌고 있으면 아무것도 하지 않는다.
    func startPolling() {
        guard pollTask == nil else { return }
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh()
                let interval = self.pendingRun.isEmpty ? self.normalInterval : self.fastInterval
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stopPolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    // MARK: - 내부

    private func succeed(_ text: String) { lastMutationError = nil; lastSuccessNotice = text }
    private func fail(_ text: String) { lastSuccessNotice = nil; lastMutationError = text }

    private func saveFailure(_ error: Error) -> String {
        if case APIError.badRequest = error { return Self.saveRejectedText }
        return Self.saveFailedText
    }

    private func replace(_ job: CronJob) {
        if let i = jobs.firstIndex(where: { $0.id == job.id }) { jobs[i] = job }
    }

    /// 실행 중이었다가 끝난 작업, lastRunAt이 바뀐 작업(폴링 사이에 끝난 빠른 실행),
    /// 90초가 지난 작업, 목록에서 사라진 작업을 pendingRun에서 뺀다.
    private func reconcilePendingRun() {
        let now = ContinuousClock.now
        for id in pendingRun {
            let job = jobs.first { $0.id == id }
            if job?.running == true { seenRunning.insert(id) }
            let lastRunChanged = job.map { j in
                !j.running && (lastRunAtAtRun[id].map { $0 != j.lastRunAt } ?? false)
            } ?? false
            let finished = job == nil || (seenRunning.contains(id) && job?.running == false) || lastRunChanged
            let expired = runStartedAt[id].map { now - $0 >= fastWindow } ?? true
            if finished || expired {
                pendingRun.remove(id)
                runStartedAt[id] = nil
                lastRunAtAtRun[id] = nil
                seenRunning.remove(id)
            }
        }
    }
}

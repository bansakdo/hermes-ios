// 구현 목적: 작업 탭. 예약 작업 목록(스와이프로 일시정지·재개)과 상세(지금 실행)를 보여 준다.
// 폴링은 "작업 탭이 선택돼 있고 앱이 앞에 있을 때"만 돈다. onChange(of: isVisible)만으로 켜고 끈다:
// 한쪽 방향 onDisappear는 isVisible이 그대로 true일 때 다시 켜 주지 못해 탭이 보이는데 폴링이 멈출 수 있다.
import SwiftUI

struct JobsView: View {
    @Environment(JobsStore.self) private var jobs
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.scenePhase) private var scenePhase
    @State private var showCreate = false

    private var isVisible: Bool { JobsPolling.shouldPoll(tab: navigation.tab, scenePhase: scenePhase) }

    var body: some View {
        @Bindable var navigation = navigation
        NavigationStack(path: $navigation.jobsPath) {
            List {
                if jobs.tickerStale {
                    Text("예약 실행기 중단 · 맥에서 Hermes 상태 확인 필요")
                        .font(.footnote)
                        .foregroundStyle(Theme.onPrimary)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.warn, in: RoundedRectangle(cornerRadius: 10))
                        .listRowInsets(.init(top: 6, leading: 12, bottom: 6, trailing: 12))
                        .listRowBackground(Color.clear)
                        .accessibilityIdentifier("jobs.tickerBanner")
                }
                ForEach(jobs.jobs) { job in
                    NavigationLink(value: job.id) { JobRow(job: job) }
                        .listRowBackground(Theme.surface)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            switch JobPresentation(job).swipe {
                            case .pause:
                                Button("일시정지") { Task { await jobs.setPaused(job.id, true) } }
                                    .tint(Theme.muted)
                            case .resume:
                                Button("재개") { Task { await jobs.setPaused(job.id, false) } }
                                    .tint(Theme.accent)
                            case nil:
                                EmptyView()
                            }
                        }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .overlay {
                if !jobs.loaded {
                    if jobs.loadFailed {
                        ContentUnavailableView("불러오기 실패", systemImage: "wifi.exclamationmark",
                                               description: Text("당겨서 다시 시도 필요"))
                    } else {
                        ProgressView()
                    }
                } else if jobs.jobs.isEmpty {
                    ContentUnavailableView("예약된 작업 없음", systemImage: "clock")
                }
            }
            .navigationTitle("작업")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showCreate = true } label: {
                        Image(systemName: "plus").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("새 작업")
                    .accessibilityIdentifier("jobs.add")
                }
            }
            .safeAreaInset(edge: .bottom) { JobsNoticeBanner() }
            .navigationDestination(for: String.self) { id in
                JobDetailView(jobId: id)
            }
            .navigationDestination(for: JobRunRoute.self) { JobRunDetailView(route: $0) }
            .refreshable { await jobs.refresh() }
        }
        .sheet(isPresented: $showCreate) { JobFormView(mode: .create) }
        .alert("알림", isPresented: errorBinding) {
            Button("확인", role: .cancel) {}
        } message: {
            Text(jobs.errorMessage ?? "")
        }
        .onChange(of: isVisible, initial: true) { _, visible in
            if visible { jobs.startPolling() } else { jobs.stopPolling() }
        }
    }

    /// 한 번 보여 주면 지운다.
    private var errorBinding: Binding<Bool> {
        Binding(
            get: { jobs.errorMessage != nil },
            set: { if !$0 { jobs.errorMessage = nil } }
        )
    }
}

private func resultIcon(_ result: String?) -> (name: String, color: Color)? {
    switch result {
    case "ok": ("checkmark.circle.fill", Theme.accent)
    case "failed": ("xmark.circle.fill", Theme.warn)
    case "undelivered": ("exclamationmark.triangle.fill", Theme.warn)
    default: nil
    }
}

private struct JobRow: View {
    let job: CronJob

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(job.name).font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
                Text(job.scheduleText).font(.subheadline).foregroundStyle(Theme.muted)
                if job.enabled, let next = job.nextRunAt {
                    Text("다음 실행 \(JobTimeFormat.short(next))")
                        .font(.caption).foregroundStyle(Theme.muted)
                }
                if job.failureStreak >= 1 {
                    Text("연속 실패 \(job.failureStreak)회")
                        .font(.caption).foregroundStyle(Theme.warn)
                }
            }
            Spacer(minLength: 8)
            VStack(alignment: .trailing, spacing: 4) {
                if let icon = resultIcon(job.lastResult) {
                    Image(systemName: icon.name).foregroundStyle(icon.color)
                }
                let presentation = JobPresentation(job)
                switch presentation.status {
                case .running:
                    HStack(spacing: 4) {
                        ProgressView().controlSize(.mini)
                        Text(presentation.statusText ?? "").font(.caption)
                    }
                case .paused:
                    Text(presentation.statusText ?? "").font(.caption).foregroundStyle(Theme.warn)
                case .completed:
                    Text(presentation.statusText ?? "").font(.caption).foregroundStyle(Theme.muted)
                case .active:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 2)
    }
}

/// 만들기·수정·복제·삭제 결과 알림. 성공(`저장됨`)은 경고색이 아니다. 3초 보이고 사라진다.
struct JobsNoticeBanner: View {
    @Environment(JobsStore.self) private var jobs

    var body: some View {
        if let message = jobs.lastMutationError {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .foregroundStyle(Theme.warn)
                .background(Theme.warn.opacity(0.15))
                .accessibilityIdentifier("jobs.errorBanner")
                .task(id: message) { await autoClear() }
        } else if let message = jobs.lastSuccessNotice {
            Label(message, systemImage: "checkmark.circle")
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity).padding(.vertical, 8)
                .foregroundStyle(Theme.accent)
                .background(Theme.surface)
                .accessibilityIdentifier("jobs.successBanner")
                .task(id: message) { await autoClear() }
        }
    }

    private func autoClear() async {
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        jobs.clearNotices()
    }
}

struct JobDetailView: View {
    let jobId: String
    @Environment(JobsStore.self) private var jobs
    @Environment(\.dismiss) private var dismiss
    @State private var showEdit = false
    @State private var showDelete = false
    @State private var reloadToken = 0

    private var job: CronJob? { jobs.jobs.first { $0.id == jobId } }

    var body: some View {
        ScrollView {
            if let job {
                VStack(alignment: .leading, spacing: 14) {
                    Text(job.name).font(.title2.bold()).foregroundStyle(Theme.strong)
                    field("일정", job.scheduleText)
                    if let deliver = JobPresentation.deliverText(job) {
                        field("받을 곳", deliver)
                    }
                    if job.enabled, let next = job.nextRunAt {
                        field("다음 실행", JobTimeFormat.short(next))
                    }
                    if let last = job.lastRunAt {
                        field("마지막 실행", JobTimeFormat.short(last))
                    }
                    if let icon = resultIcon(job.lastResult) {
                        HStack {
                            Text("마지막 결과").font(.footnote).foregroundStyle(Theme.muted)
                            Image(systemName: icon.name).foregroundStyle(icon.color)
                        }
                    }
                    if job.failureStreak >= 1 {
                        Text("연속 실패 \(job.failureStreak)회").font(.subheadline).foregroundStyle(Theme.warn)
                    }
                    if let error = job.lastError, !error.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("마지막 오류").font(.footnote).foregroundStyle(Theme.muted)
                            Text(error)
                                .font(.system(.footnote, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    runSection(job)
                    JobRunsSection(jobId: job.id, lastRunAt: job.lastRunAt, reloadToken: reloadToken)
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ContentUnavailableView("작업 찾을 수 없음", systemImage: "questionmark.circle")
            }
        }
        .background(Theme.bg)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await jobs.refresh(); reloadToken += 1 }
        .safeAreaInset(edge: .bottom) { JobsNoticeBanner() }
        .toolbar {
            if let job {
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button("수정") { showEdit = true }
                        Button("복제") { Task { _ = await jobs.duplicate(id: job.id) } }
                        Button("삭제", role: .destructive) { showDelete = true }  // 메뉴는 사용자 지정 색을 못 써서 시스템 destructive 역할(시스템 빨강)
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(minWidth: 44, minHeight: 44)
                    }
                    .accessibilityLabel("더 보기")
                    .accessibilityIdentifier("jobDetail.menu")
                }
            }
        }
        .sheet(isPresented: $showEdit) { JobFormView(mode: .edit(jobId)) }
        .sheet(isPresented: $showDelete) {
            DeleteConfirmationSheet(title: "이 작업을 삭제할까요?", name: job?.name,
                                    message: "예약과 실행 기록이 지워지고 되돌릴 수 없어요.") {
                Task { if await jobs.delete(id: jobId) { dismiss() } }
            }
        }
    }

    private func field(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.footnote).foregroundStyle(Theme.muted)
            Text(value).font(.body).foregroundStyle(Theme.text)
        }
    }

    @ViewBuilder
    private func runSection(_ job: CronJob) -> some View {
        let presentation = JobPresentation(job)
        let queued = jobs.pendingRun.contains(job.id)
        VStack(spacing: 8) {
            Button {
                Task { _ = await jobs.runNow(job.id) }
            } label: {
                Label("지금 실행", systemImage: "play.fill").frame(maxWidth: .infinity)
            }
            .buttonStyle(PrimaryCapsuleButtonStyle())
            .disabled(!presentation.canRun || job.running || queued)
            .accessibilityIdentifier("jobDetail.run")
            HStack(spacing: 8) {
                Button { showEdit = true } label: {
                    Text("수정").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .accessibilityIdentifier("jobDetail.edit")
                if let swipe = presentation.swipe {
                    let pause = swipe == .pause
                    Button { Task { await jobs.setPaused(job.id, pause) } } label: {
                        Text(pause ? "일시정지" : "재개").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .accessibilityIdentifier("jobDetail.pauseResume")
                }
            }
            if let hint = presentation.runHint {
                Text(hint).font(.footnote).foregroundStyle(Theme.muted)
            } else if queued {
                Text("1분 안에 실행").font(.footnote).foregroundStyle(Theme.muted)
            }
        }
        .padding(.top, 8)
    }
}

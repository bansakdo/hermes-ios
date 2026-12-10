// 구현 목적: 작업 상세의 실행 기록 섹션과 실행 상세 화면. 표시 문구는 순수 함수(JobRunPresentation)로 정한다.
import SwiftUI

/// 실행 한 건을 어떻게 보여 줄지. 뷰는 이 값만 읽는다.
enum JobRunPresentation {
    static let emptyListText = "실행 기록 없음"
    static let loadFailedText = "불러오기 실패"
    static let noOutputText = "출력 없음"
    static let truncatedNote = "출력 일부만 표시"

    static func statusText(_ status: String) -> String {
        switch status {
        case "ok": "성공"
        case "undelivered": "전달 실패"
        default: "실패"
        }
    }

    static func isFailure(_ status: String) -> Bool { status != "ok" }

    /// `42초`, 60초 이상이면 `1분 12초`. 모르면 nil.
    static func durationText(_ seconds: Double?) -> String? {
        guard let seconds, seconds >= 0 else { return nil }
        let total = Int(seconds.rounded())
        if total < 60 { return "\(total)초" }
        let rest = total % 60
        return rest == 0 ? "\(total / 60)분" : "\(total / 60)분 \(rest)초"
    }

    /// `실패 · 11/18 04:00 · 42초`. 시각·소요 시간을 모르면 그 부분은 뺀다.
    static func headerText(status: String, startedAt: String?, durationS: Double?,
                           calendar: Calendar = .current) -> String {
        var parts = [statusText(status)]
        if let startedAt { parts.append(JobTimeFormat.dated(startedAt, calendar: calendar)) }
        if let duration = durationText(durationS) { parts.append(duration) }
        return parts.joined(separator: " · ")
    }

    /// 출력 본문. 비었으면 nil(화면은 `출력 없음`), 잘렸으면 끝에 `…`.
    static func outputText(_ output: String?, truncated: Bool) -> String? {
        guard let output, !output.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return truncated ? output + "…" : output
    }
}

/// 실행 기록 화면으로 가는 경로 값.
struct JobRunRoute: Hashable {
    let jobId: String
    let run: JobRun
}

struct StatusPill: View {
    let status: String
    var body: some View {
        let failed = JobRunPresentation.isFailure(status)
        Text(JobRunPresentation.statusText(status))
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(failed ? Theme.warn : Theme.accent)
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background((failed ? Theme.warn : Theme.accent).opacity(0.15), in: Capsule())
    }
}

struct JobRunsSection: View {
    let jobId: String
    /// 지금 실행이 끝나 마지막 실행 시각이 바뀌면 다시 불러온다.
    let lastRunAt: String?
    /// 당겨서 새로고침할 때마다 올라간다.
    let reloadToken: Int
    @Environment(JobsStore.self) private var jobs
    private struct Trigger: Hashable { let lastRunAt: String?; let token: Int }
    @State private var runs: [JobRun]?
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("실행 기록").font(.footnote).foregroundStyle(Theme.muted)
            if let runs {
                if runs.isEmpty {
                    Text(JobRunPresentation.emptyListText)
                        .font(.subheadline).foregroundStyle(Theme.muted)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .accessibilityIdentifier("jobRuns.empty")
                } else {
                    VStack(spacing: 0) {
                        ForEach(runs) { run in
                            NavigationLink(value: JobRunRoute(jobId: jobId, run: run)) { row(run) }
                                .buttonStyle(.plain)
                            if run.id != runs.last?.id { Divider().overlay(Theme.hairline) }
                        }
                    }
                    .themeCard()
                }
            } else if failed {
                Text(JobRunPresentation.loadFailedText)
                    .font(.subheadline).foregroundStyle(Theme.warn)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .accessibilityIdentifier("jobRuns.failed")
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 44)
            }
        }
        .padding(.top, 10)
        .task(id: Trigger(lastRunAt: lastRunAt, token: reloadToken)) { await load() }
    }

    func load() async {
        if let result = await jobs.runs(jobId: jobId) {
            runs = result
            failed = false
        } else if runs == nil {
            failed = true
        }
    }

    private func row(_ run: JobRun) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(run.startedAt.map { JobTimeFormat.dated($0) } ?? "-")
                    .font(.body).foregroundStyle(Theme.strong)
                if let duration = JobRunPresentation.durationText(run.durationS) {
                    Text(duration).font(.footnote).foregroundStyle(Theme.muted)
                }
            }
            Spacer(minLength: 8)
            StatusPill(status: run.status)
            Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Theme.muted)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
    }
}

struct JobRunDetailView: View {
    let route: JobRunRoute
    @Environment(JobsStore.self) private var jobs
    @Environment(AppNavigation.self) private var navigation
    @State private var detail: JobRunDetail?
    @State private var failed = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                Text(header.text)
                    .font(.title3.bold())
                    .foregroundStyle(header.failure ? Theme.warn : Theme.strong)
                    .accessibilityIdentifier("jobRun.header")
                if let detail {
                    if let error = detail.error, !error.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("오류").font(.footnote).foregroundStyle(Theme.muted)
                            Text(error)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(Theme.text)
                                .textSelection(.enabled)
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Theme.warn, lineWidth: 1))
                        }
                        .accessibilityIdentifier("jobRun.error")
                    }
                    outputSection(detail)
                } else if failed {
                    Text(JobRunPresentation.loadFailedText).font(.subheadline).foregroundStyle(Theme.warn)
                        .accessibilityIdentifier("jobRun.failed")
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 44)
                }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Theme.bg)
        .navigationTitle("실행 기록")
        .navigationBarTitleDisplayMode(.inline)
        .safeAreaInset(edge: .bottom) {
            if let itemId = detail?.inboxItemId {
                Button { navigation.openInboxItem(itemId) } label: {
                    Label("편지함에서 보기", systemImage: "tray").frame(maxWidth: .infinity)
                }
                .buttonStyle(PrimaryCapsuleButtonStyle())
                .padding(.horizontal, 20).padding(.vertical, 8)
                .accessibilityIdentifier("jobRun.openInbox")
            }
        }
        .task { await load() }
    }

    /// 상세를 받았으면 그 값, 아니면 목록 행의 값.
    private var header: (text: String, failure: Bool) {
        let status = detail?.status ?? route.run.status
        let text = JobRunPresentation.headerText(status: status, startedAt: detail?.startedAt ?? route.run.startedAt,
                                                 durationS: detail?.durationS ?? route.run.durationS)
        return (text, JobRunPresentation.isFailure(status))
    }

    private func load() async {
        if let result = await jobs.runDetail(jobId: route.jobId, runId: route.run.id) {
            detail = result
            failed = false
        } else {
            failed = true
        }
    }

    @ViewBuilder
    private func outputSection(_ detail: JobRunDetail) -> some View {
        let truncated = detail.outputTruncated ?? false
        VStack(alignment: .leading, spacing: 6) {
            Text("출력").font(.footnote).foregroundStyle(Theme.muted)
            if let text = JobRunPresentation.outputText(detail.output, truncated: truncated) {
                ScrollView([.vertical]) {
                    Text(text)
                        .font(.system(.footnote, design: .monospaced))
                        .foregroundStyle(Theme.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxHeight: 420)
                .themeCard()
                .accessibilityIdentifier("jobRun.output")
                if truncated {
                    Text(JobRunPresentation.truncatedNote).font(.footnote).foregroundStyle(Theme.muted)
                }
            } else {
                Text(JobRunPresentation.noOutputText).font(.subheadline).foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("jobRun.noOutput")
            }
        }
    }
}

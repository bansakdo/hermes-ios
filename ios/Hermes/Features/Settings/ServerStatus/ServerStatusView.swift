// 구현 목적: 설정 → 서버 상태. CPU·메모리·저장장치·프로세스·시스템·Hermes 카드를 5초마다 갱신해 보여 준다.
// 설계: 시안(다크·라이트·응답 없음 NAS·갱신 실패) 그대로. 색은 Theme 토큰만, 85% 이상만 warn. 화면이 보이고 앱이 활성일 때만 돈다.
import SwiftUI

struct ServerStatusView: View {
    @State private var model: ServerStatusModel
    @Environment(\.scenePhase) private var scenePhase

    init(api: HermesAPI) {
        _model = State(initialValue: ServerStatusModel(fetch: { try await api.system() }))
    }

    var body: some View {
        ScrollView {
            content
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .background(Theme.bg)
        .refreshable { await model.refresh() }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) { titleBlock }
        }
        // 화면을 떠나거나 앱이 비활성이 되면 task가 취소돼 루프가 멈춘다.
        .task(id: scenePhase == .active) {
            guard scenePhase == .active else { return }
            await model.run()
        }
    }

    private var titleBlock: some View {
        VStack(spacing: 1) {
            Text("서버 상태").font(.system(size: 17, weight: .semibold)).foregroundStyle(Theme.strong)
            TimelineView(.periodic(from: .now, by: 1)) { ctx in
                Text(model.status == nil ? "" : model.headerText(now: ctx.date))
                    .font(.system(size: 12))
                    .foregroundStyle(model.refreshFailed ? Theme.warn : Theme.label)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("serverStatus.title")
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            ProgressView().frame(maxWidth: .infinity).padding(.top, 80)
        case .unsupported:
            Text(model.unsupportedText)
                .font(.system(size: 15)).foregroundStyle(Theme.muted)
                .frame(maxWidth: .infinity).padding(.top, 80)
                .accessibilityIdentifier("serverStatus.unsupported")
        case .failed:
            VStack(spacing: 12) {
                Text("갱신 실패").font(.system(size: 15)).foregroundStyle(Theme.warn)
                Button("다시 시도") { Task { await model.refresh() } }
                    .foregroundStyle(Theme.accent)
            }
            .frame(maxWidth: .infinity).padding(.top, 80)
        case .loaded:
            if let status = model.status {
                VStack(spacing: 14) {
                    CPUCard(cpu: status.cpu)
                    MemoryCard(memory: status.memory)
                    DisksCard(disks: status.disks)
                    ProcessesCard(model: model)
                    InfoCard(title: "시스템", rows: [
                        ("호스트", ServerStatusFormat.hostName(status.system.hostname)),
                        ("macOS", status.system.osVersion.replacingOccurrences(of: "macOS ", with: "")),
                        ("켜진 시간", ServerStatusFormat.duration(status.system.uptimeS)),
                    ])
                    InfoCard(title: "Hermes", rows: [
                        ("버전", status.hermes.version ?? "-"),
                        ("게이트웨이 켜진 시간", ServerStatusFormat.duration(status.hermes.gatewayUptimeS)),
                        ("답변 중 대화", "\(status.hermes.answering)"),
                    ])
                }
            }
        }
    }
}

// MARK: 부품

private struct Card<Content: View>: View {
    var spacing: CGFloat = 10
    var vPad: CGFloat = 18
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: spacing) { content }
            .padding(.horizontal, 18).padding(.vertical, vPad)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

private struct CardTitle: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).font(.system(size: 13, weight: .semibold)).tracking(0.5).foregroundStyle(Theme.label)
    }
}

/// 가로 막대. 85% 이상이면 warn, 값이 없으면 빈 막대.
private struct UsageBar: View {
    let percent: Double?
    var height: CGFloat = 8

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.track)
                if let percent {
                    Capsule()
                        .fill(ServerStatusFormat.isWarn(percent) ? Theme.warn : Theme.accent)
                        .frame(width: max(height, geo.size.width * min(max(percent, 0), 100) / 100))
                }
            }
        }
        .frame(height: height)
        .accessibilityHidden(true)
    }
}

private func valueColor(_ percent: Double) -> Color { ServerStatusFormat.isWarn(percent) ? Theme.warn : Theme.strong }

private struct CPUCard: View {
    let cpu: SystemStatus.CPU
    var body: some View {
        Card {
            HStack(alignment: .firstTextBaseline) {
                CardTitle("CPU")
                Spacer()
                Text("코어 \(cpu.coresLogical)").font(.system(size: 12)).foregroundStyle(Theme.label)
            }
            Text(ServerStatusFormat.percent(cpu.percent))
                .font(.system(size: 40, weight: .bold)).foregroundStyle(valueColor(cpu.percent))
            UsageBar(percent: cpu.percent)
            (Text("평균 부하 \(cpu.load.map { String(format: "%.2f", $0) }.joined(separator: " · ")) ")
                .foregroundStyle(Theme.text)
                + Text("(1·5·15분)").foregroundStyle(Theme.label))
                .font(.system(size: 13))
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("serverStatus.cpu")
    }
}

private struct MemoryCard: View {
    let memory: SystemStatus.Memory
    var body: some View {
        Card {
            CardTitle("메모리")
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(ServerStatusFormat.percent(memory.percent))
                    .font(.system(size: 40, weight: .bold)).foregroundStyle(valueColor(memory.percent))
                Text("\(ServerStatusFormat.pair(used: memory.used, total: memory.total))")
                    .font(.system(size: 14)).foregroundStyle(Theme.text)
            }
            UsageBar(percent: memory.percent)
            HStack {
                Text("스왑 \(ServerStatusFormat.pair(used: memory.swapUsed, total: memory.swapTotal))")
                    .font(.system(size: 13)).foregroundStyle(Theme.text)
                Spacer()
                Text(ServerStatusFormat.percent(memory.swapPercent))
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(ServerStatusFormat.isWarn(memory.swapPercent) ? Theme.warn : Theme.text)
            }
            UsageBar(percent: memory.swapPercent, height: 6)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("serverStatus.memory")
    }
}

private struct DisksCard: View {
    let disks: [SystemStatus.Disk]
    var body: some View {
        Card(spacing: 16) {
            CardTitle("저장장치")
            ForEach(Array(disks.enumerated()), id: \.offset) { index, disk in
                if index > 0 { Rectangle().fill(Theme.hairline).frame(height: 1) }
                DiskRow(disk: disk)
            }
        }
        .accessibilityIdentifier("serverStatus.disks")
    }
}

private struct DiskRow: View {
    let disk: SystemStatus.Disk

    private var sharesLine: String? {
        var parts: [String] = []
        if !disk.shares.isEmpty { parts.append("공유 " + disk.shares.joined(separator: " · ")) }
        if disk.unreachable, let p = disk.percent { parts.append("마지막 값 \(ServerStatusFormat.percent(p))") }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(disk.name).font(.system(size: 16, weight: .semibold)).foregroundStyle(Theme.strong)
                Spacer()
                if disk.unreachable {
                    Text("응답 없음").font(.system(size: 14)).foregroundStyle(Theme.label)
                } else if let p = disk.percent {
                    Text(ServerStatusFormat.percent(p)).font(.system(size: 15, weight: .bold)).foregroundStyle(valueColor(p))
                }
            }
            UsageBar(percent: disk.unreachable ? nil : disk.percent)
            if !disk.unreachable, let total = disk.total, let used = disk.used, let free = disk.free {
                Text("\(ServerStatusFormat.pair(used: used, total: total)) · 남은 공간 \(ServerStatusFormat.bytes(free))")
                    .font(.system(size: 13)).foregroundStyle(Theme.text)
            }
            if let sharesLine {
                Text(sharesLine).font(.system(size: 12)).foregroundStyle(Theme.label)
            }
        }
        .accessibilityElement(children: .combine)
    }
}

private struct ProcessesCard: View {
    @Bindable var model: ServerStatusModel
    private let cpuWidth: CGFloat = 56
    private let memWidth: CGFloat = 72

    var body: some View {
        Card(spacing: 12) {
            HStack {
                CardTitle("프로세스")
                Spacer()
                Picker("정렬", selection: $model.sort) {
                    Text("CPU").tag(ServerStatusModel.Sort.cpu)
                    Text("메모리").tag(ServerStatusModel.Sort.memory)
                }
                .pickerStyle(.segmented)
                .frame(width: 150)
                .accessibilityIdentifier("serverStatus.sort")
            }
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("이름").frame(maxWidth: .infinity, alignment: .leading)
                    Text("CPU").frame(width: cpuWidth, alignment: .trailing)
                    Text("메모리").frame(width: memWidth, alignment: .trailing)
                }
                .font(.system(size: 12)).foregroundStyle(Theme.label)
                .padding(.bottom, 4)
                .accessibilityHidden(true)
                Rectangle().fill(Theme.hairline).frame(height: 1).padding(.bottom, 11)
                VStack(spacing: 11) {
                    ForEach(Array(model.visibleProcesses.enumerated()), id: \.offset) { _, p in
                        HStack(spacing: 8) {
                            Text(p.name).lineLimit(1).truncationMode(.tail)
                                .foregroundStyle(Theme.strong).frame(maxWidth: .infinity, alignment: .leading)
                            Text(ServerStatusFormat.processCpu(p.cpu))
                                .foregroundStyle(Theme.text).frame(width: cpuWidth, alignment: .trailing)
                            Text(ServerStatusFormat.bytes(Int64(p.rss)))
                                .fontWeight(.semibold).foregroundStyle(Theme.strong)
                                .frame(width: memWidth, alignment: .trailing)
                        }
                        .font(.system(size: 14))
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(ServerStatusFormat.processLabel(p))
                    }
                }
            }
            .monospacedDigit()
            if model.canExpand {
                Button(model.expandTitle) { model.toggleExpanded() }
                    .font(.system(size: 14)).foregroundStyle(Theme.accent)
                    .frame(minHeight: 44, alignment: .leading)
                    .accessibilityIdentifier("serverStatus.expand")
            }
        }
        .accessibilityIdentifier("serverStatus.processes")
    }
}

private struct InfoCard: View {
    let title: String
    let rows: [(String, String)]
    var body: some View {
        Card(spacing: 0, vPad: 6) {
            CardTitle(title).padding(.top, 12).padding(.bottom, 4)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                HStack {
                    Text(row.0).foregroundStyle(Theme.text)
                    Spacer()
                    Text(row.1).foregroundStyle(Theme.strong)
                }
                .font(.system(size: 16))
                .padding(.top, 11).padding(.bottom, index == rows.count - 1 ? 14 : 11)
                .accessibilityElement(children: .combine)
                if index < rows.count - 1 { Rectangle().fill(Theme.hairline).frame(height: 1) }
            }
        }
    }
}

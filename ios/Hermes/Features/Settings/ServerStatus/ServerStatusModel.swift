// 구현 목적: 서버 상태 화면의 형식(바이트·시간·%)·경고 판정과 5초 갱신 루프·표시 상태.
// 설계: 갱신 실패는 마지막 값을 지우지 않고 머리줄만 바꾼다. 404/501은 지원 안 함으로 굳혀 다시 묻지 않는다.
import Foundation
import Observation

enum ServerStatusFormat {
    /// 경고 임계. 화면에 보이는(반올림한) 값이 85% 이상이면 경고색.
    static let warnThreshold = 85

    static func percent(_ value: Double) -> String { "\(Int(value.rounded()))%" }

    static func isWarn(_ value: Double) -> Bool { Int(value.rounded()) >= warnThreshold }

    static func processCpu(_ value: Double) -> String { String(format: "%.1f%%", value) }

    /// "서버.localdomain" → "서버"(소문자). 마운트·경로 없이 호스트 이름만 쓴다.
    static func hostName(_ raw: String) -> String {
        String(raw.split(separator: ".").first ?? Substring(raw)).lowercased()
    }

    private static let units: [(name: String, size: Double)] = [
        ("TB", 1e12), ("GB", 1e9), ("MB", 1e6), ("KB", 1e3),
    ]

    /// 10진(Finder식). GB 이상은 유효숫자 3자리 안팎, MB 이하는 정수.
    static func bytes(_ value: Int64) -> String { format(Double(value), unit: units.first { Double(value) >= $0.size }) }

    /// "사용 / 전체 단위": 두 값이 전체 쪽 단위를 같이 쓴다.
    static func pair(used: Int64, total: Int64) -> String {
        let unit = units.first { Double(total) >= $0.size }
        guard let unit else { return "\(used) / \(total) B" }
        return "\(number(Double(used) / unit.size, unit: unit.name)) / \(number(Double(total) / unit.size, unit: unit.name)) \(unit.name)"
    }

    private static func format(_ value: Double, unit: (name: String, size: Double)?) -> String {
        guard let unit else { return "\(Int(value)) B" }
        var n = number(value / unit.size, unit: unit.name)
        if n.hasSuffix(".0") { n.removeLast(2) }
        return "\(n) \(unit.name)"
    }

    private static func number(_ v: Double, unit: String) -> String {
        if unit == "MB" || unit == "KB" { return String(Int(v.rounded())) }
        if v >= 100 { return String(Int(v.rounded())) }
        if v >= 10 { return String(format: "%.1f", v) }
        var s = String(format: "%.2f", v)
        while s.hasSuffix("0") { s.removeLast() }
        if s.hasSuffix(".") { s.removeLast() }
        return s
    }

    /// `14일 13시간` · `3시간 12분` · `5분` · `42초`.
    static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        let d = s / 86400, h = (s % 86400) / 3600, m = (s % 3600) / 60
        if d >= 1 { return "\(d)일 \(h)시간" }
        if h >= 1 { return "\(h)시간 \(m)분" }
        if m >= 1 { return "\(m)분" }
        return "\(s)초"
    }

    /// 설정 진입 줄 요약의 한 항목. warn이면 그 값만 경고색.
    struct SummaryPart: Equatable {
        var label: String
        var text: String
        var warn: Bool
    }

    static func summary(_ s: SystemStatus) -> [SummaryPart] {
        func part(_ label: String, _ v: Double) -> SummaryPart { .init(label: label, text: percent(v), warn: isWarn(v)) }
        var parts = [part("CPU", s.cpu.percent), part("메모리", s.memory.percent)]
        // 응답하는 디스크 중 가장 찬 것. 기본 디스크가 아니면 이름을 붙인다(`디스크 NAS 96%`).
        let reachable = s.disks.filter { !$0.unreachable && $0.percent != nil }
        if let disk = reachable.max(by: { ($0.percent ?? 0) < ($1.percent ?? 0) }), let p = disk.percent {
            parts.append(part(disk.name == "Macintosh HD" ? "디스크" : "디스크 \(disk.name)", p))
        }
        return parts
    }

    /// 프로세스 한 줄의 VoiceOver 읽기: "python3.14, CPU 2.5%, 메모리 415 MB".
    static func processLabel(_ p: SystemStatus.Proc) -> String {
        "\(p.name), CPU \(processCpu(p.cpu)), 메모리 \(bytes(Int64(p.rss)))"
    }

    /// 설정을 열 때 한 번. 실패하면 nil(줄은 요약 없이 이름만). 취소됐으면 이전 값을 그대로 둔다.
    static func loadSummary(previous: [SummaryPart]? = nil,
                            _ fetch: () async throws -> SystemStatus) async -> [SummaryPart]? {
        do {
            let s = try await fetch()
            return Task.isCancelled ? previous : summary(s)
        } catch is CancellationError {
            return previous
        } catch {
            return Task.isCancelled ? previous : nil
        }
    }
}

@MainActor @Observable
final class ServerStatusModel {
    enum State: Equatable { case loading, loaded, failed, unsupported }
    enum Sort: Hashable { case cpu, memory }

    static let collapsedRows = 10
    static let expandedRows = 20

    private(set) var status: SystemStatus?
    private(set) var state: State = .loading
    private(set) var refreshFailed = false
    private(set) var fetchedAt: Date?
    var sort: Sort = .memory
    private(set) var expanded = false

    private let fetch: () async throws -> SystemStatus
    private let now: () -> Date
    private var running: Task<Void, Never>?

    init(fetch: @escaping () async throws -> SystemStatus, now: @escaping () -> Date = Date.init) {
        self.fetch = fetch
        self.now = now
    }

    let unsupportedText = "서버가 지원하지 않음"

    /// 한 번 갱신. 취소는 상태를 건드리지 않고, 지원 안 함이 된 뒤에는 요청하지 않는다.
    /// 이미 도는 갱신이 있으면 그 끝을 기다린다(당겨서 새로고침이 바로 끝나지 않게, 화면 복귀 때 첫 갱신이 빠지지 않게).
    func refresh() async {
        if let running { await running.value; return }
        guard state != .unsupported else { return }
        let task = Task { await self.perform() }  // 호출자가 취소돼도 요청은 끝까지 간다
        running = task
        await task.value
    }

    private func perform() async {
        defer { running = nil }
        do {
            let s = try await fetch()
            status = s
            fetchedAt = now()
            refreshFailed = false
            state = .loaded
        } catch is CancellationError {
            return
        } catch APIError.notFound, APIError.server(501) {
            state = .unsupported
        } catch {
            if status == nil { state = .failed }
            refreshFailed = true
        }
    }

    /// 화면이 보이는 동안 돈다. 작업이 취소되면(화면을 떠남) 멈춘다.
    func run(interval: Duration = .seconds(5)) async {
        while !Task.isCancelled, state != .unsupported {
            await refresh()
            if state == .unsupported { break }
            do { try await Task.sleep(for: interval) } catch { break }
        }
    }

    func headerText(now: Date) -> String {
        guard let status, let fetchedAt else { return "갱신 실패" }
        let host = ServerStatusFormat.hostName(status.system.hostname)
        let age = Self.age(from: fetchedAt, to: now)
        return refreshFailed ? "\(host) · 갱신 실패 · \(age) 값" : "\(host) · \(age) 갱신"
    }

    private static func age(from: Date, to: Date) -> String {
        let s = max(0, Int(to.timeIntervalSince(from)))
        return s < 60 ? "\(s)초 전" : "\(s / 60)분 전"
    }

    private var sortedProcesses: [SystemStatus.Proc] {
        guard let p = status?.processes else { return [] }
        switch sort {
        case .cpu: return p.topCpu.sorted { $0.cpu > $1.cpu }
        case .memory: return p.topMemory.sorted { $0.rss > $1.rss }
        }
    }

    var visibleProcesses: [SystemStatus.Proc] {
        Array(sortedProcesses.prefix(expanded ? Self.expandedRows : Self.collapsedRows))
    }

    var canExpand: Bool { sortedProcesses.count > Self.collapsedRows }
    var expandTitle: String { expanded ? "10개만 보기" : "20개 보기" }
    func toggleExpanded() { expanded.toggle() }
}

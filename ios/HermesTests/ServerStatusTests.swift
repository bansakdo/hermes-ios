import XCTest
@testable import Hermes

private let sampleJSON = #"""
{"cpu":{"percent":20.0,"cores_logical":10,"cores_physical":10,"load":[3.5,3.5,3.25]},
 "memory":{"total":34359738368,"used":24000000000,"available":10000000000,"percent":70.0,"swap_total":17179869184,"swap_used":15000000000,"swap_percent":90.0},
 "disks":[{"name":"Macintosh HD","mount":"/System/Volumes/Data","fstype":"apfs","total":500000000000,"used":475000000000,"free":25000000000,"percent":95.0,"shares":[],"unreachable":false},
          {"name":"NAS","mount":"/Volumes/media","fstype":"nfs","total":null,"used":null,"free":null,"percent":80.0,"shares":["media","files","docs","archive"],"unreachable":true}],
 "processes":{"top_cpu":[{"name":"python3.14","cpu":98.5,"rss":123456},{"name":"claude","cpu":5.0,"rss":391000000}],
              "top_memory":[{"name":"claude","cpu":0.0,"rss":391000000},{"name":"python3.14","cpu":98.5,"rss":123456}]},
 "system":{"hostname":"My-Mac.localdomain","os_version":"macOS 26.0","uptime_s":1209600},
 "hermes":{"version":"0.0.0","gateway_uptime_s":11520,"answering":0},
 "at":1795000000}
"""#

private func decode(_ json: String = sampleJSON) throws -> SystemStatus {
    let d = JSONDecoder()
    d.keyDecodingStrategy = .convertFromSnakeCase
    return try d.decode(SystemStatus.self, from: Data(json.utf8))
}

private func proc(_ i: Int) -> SystemStatus.Proc { .init(name: "p\(i)", cpu: Double(i), rss: i * 1_000_000) }

private func status(cpu: Double = 10, mem: Double = 50, disk: Double = 50, procs: Int = 20) -> SystemStatus {
    var s = try! decode()
    s.cpu.percent = cpu
    s.memory.percent = mem
    s.disks[0].percent = disk
    s.processes.topCpu = (0..<procs).map { proc(procs - $0) }
    s.processes.topMemory = (0..<procs).map { proc($0 + 1) }.reversed()
    return s
}

final class FakeSystemAPI: @unchecked Sendable {
    private let lock = NSLock()
    private var _calls = 0
    var script: [Result<SystemStatus, Error>] = []
    var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
    func next() throws -> SystemStatus {
        lock.lock(); defer { lock.unlock() }
        _calls += 1
        let r = script.isEmpty ? .failure(APIError.unreachable) : (script.count > 1 ? script.removeFirst() : script[0])
        return try r.get()
    }
}

final class ServerStatusFormatTests: XCTestCase {
    func testDecodesTask1Json() throws {
        let s = try decode()
        XCTAssertEqual(s.cpu.coresLogical, 10)
        XCTAssertEqual(s.cpu.load, [3.5, 3.5, 3.25])
        XCTAssertEqual(s.memory.swapPercent, 90.0)
        XCTAssertEqual(s.disks[0].name, "Macintosh HD")
        XCTAssertFalse(s.disks[0].unreachable)
        XCTAssertEqual(s.disks[1].shares, ["media", "files", "docs", "archive"])
        XCTAssertTrue(s.disks[1].unreachable)
        XCTAssertNil(s.disks[1].total)
        XCTAssertEqual(s.processes.topMemory.first?.name, "claude")
        XCTAssertEqual(s.processes.topCpu.first?.rss, 123456)
        XCTAssertEqual(s.system.hostname, "My-Mac.localdomain")
        XCTAssertEqual(s.system.uptimeS, 1209600)
        XCTAssertEqual(s.hermes.version, "0.0.0")
        XCTAssertEqual(s.hermes.answering, 0)
    }

    func testDecodesNullVersion() throws {
        let json = sampleJSON.replacingOccurrences(of: "\"version\":\"0.0.0\"", with: "\"version\":null")
        XCTAssertNil(try decode(json).hermes.version)
    }

    func testHostNameShortLowercase() {
        XCTAssertEqual(ServerStatusFormat.hostName("My-Mac.localdomain"), "my-mac")
        XCTAssertEqual(ServerStatusFormat.hostName("box"), "box")
    }

    func testBytesDecimalFinderStyle() {
        XCTAssertEqual(ServerStatusFormat.bytes(3_810_000_000), "3.81 GB")
        XCTAssertEqual(ServerStatusFormat.bytes(420_000_000), "420 MB")
        XCTAssertEqual(ServerStatusFormat.bytes(96_000_000), "96 MB")
        XCTAssertEqual(ServerStatusFormat.bytes(60_000_000_000), "60 GB")
        XCTAssertEqual(ServerStatusFormat.bytes(4_700_000_000_000), "4.7 TB")
        XCTAssertEqual(ServerStatusFormat.bytes(460_000_000_000), "460 GB")
        XCTAssertEqual(ServerStatusFormat.bytes(0), "0 B")
        XCTAssertEqual(ServerStatusFormat.bytes(123_456), "123 KB")
    }

    func testBytesPairShareTotalUnit() {
        XCTAssertEqual(ServerStatusFormat.pair(used: 25_628_835_840, total: 34_359_738_368), "25.6 / 34.4 GB")
        XCTAssertEqual(ServerStatusFormat.pair(used: 400_000_000_000, total: 460_000_000_000), "400 / 460 GB")
        XCTAssertEqual(ServerStatusFormat.pair(used: 20_300_000_000_000, total: 25_000_000_000_000), "20.3 / 25.0 TB")
    }

    func testDuration() {
        XCTAssertEqual(ServerStatusFormat.duration(1_258_337), "14일 13시간")
        XCTAssertEqual(ServerStatusFormat.duration(11_520), "3시간 12분")
        XCTAssertEqual(ServerStatusFormat.duration(5 * 60 + 9), "5분")
        XCTAssertEqual(ServerStatusFormat.duration(42), "42초")
        XCTAssertEqual(ServerStatusFormat.duration(2 * 86400), "2일 0시간")
    }

    func testPercentAndWarnThreshold() {
        XCTAssertEqual(ServerStatusFormat.percent(34.4), "34%")
        XCTAssertEqual(ServerStatusFormat.percent(95.4), "95%")
        XCTAssertFalse(ServerStatusFormat.isWarn(84.4))
        XCTAssertTrue(ServerStatusFormat.isWarn(85))
        XCTAssertTrue(ServerStatusFormat.isWarn(84.5))  // 85%로 보이면 경고도 켠다
        XCTAssertTrue(ServerStatusFormat.isWarn(99))
    }

    func testProcessCpu() {
        XCTAssertEqual(ServerStatusFormat.processCpu(10.84), "10.8%")
        XCTAssertEqual(ServerStatusFormat.processCpu(0), "0.0%")
    }

    func testSummaryDiskIsFullestReachableAndNamedWhenNotDefault() throws {
        var s = status(cpu: 10, mem: 20, disk: 50)
        var nas = s.disks[0]
        nas.name = "NAS"; nas.percent = 96
        var down = s.disks[0]
        down.name = "Gone"; down.percent = 99; down.unreachable = true
        s.disks = [s.disks[0], nas, down]
        let parts = ServerStatusFormat.summary(s)
        XCTAssertEqual(parts.map(\.label), ["CPU", "메모리", "디스크 NAS"])
        XCTAssertEqual(parts.last?.text, "96%")
        XCTAssertEqual(ServerStatusFormat.summary(status(disk: 60)).last?.label, "디스크")
    }

    func testProcessLabelForVoiceOver() {
        XCTAssertEqual(ServerStatusFormat.processLabel(.init(name: "python3.14", cpu: 2.5, rss: 415_000_000)),
                       "python3.14, CPU 2.5%, 메모리 415 MB")
    }

    func testDecodesWithoutNonEssentialFields() throws {
        let json = #"""
        {"cpu":{"percent":1,"cores_logical":4},"memory":{"total":10,"used":5,"available":5,"percent":50},
         "disks":[{"name":"A","mount":"/","fstype":"apfs","percent":3.5}],
         "processes":{"top_cpu":[],"top_memory":[]},"system":{"hostname":"h","os_version":"macOS 1","uptime_s":1},
         "hermes":{},"at":1}
        """#
        let dec = JSONDecoder(); dec.keyDecodingStrategy = .convertFromSnakeCase
        let s = try dec.decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertEqual(s.disks[0].shares, [])
        XCTAssertFalse(s.disks[0].unreachable)
        XCTAssertEqual(s.cpu.load, [])
        XCTAssertEqual(s.hermes.answering, 0)
        XCTAssertEqual(s.memory.swapTotal, 0)
    }

    func testSummaryPartsOnlyHighValuesWarn() throws {
        let parts = ServerStatusFormat.summary(status(cpu: 34, mem: 73, disk: 96))
        XCTAssertEqual(parts.map(\.label), ["CPU", "메모리", "디스크"])
        XCTAssertEqual(parts.map(\.text), ["34%", "73%", "96%"])
        XCTAssertEqual(parts.map(\.warn), [false, false, true])
    }
}

@MainActor
final class ServerStatusModelTests: XCTestCase {
    private func model(_ api: FakeSystemAPI, clock: @escaping () -> Date = { Date(timeIntervalSince1970: 1000) }) -> ServerStatusModel {
        ServerStatusModel(fetch: { try api.next() }, now: clock)
    }

    func testProcessSortAndLimit() async {
        let api = FakeSystemAPI(); api.script = [.success(status())]
        let m = model(api)
        await m.refresh()
        XCTAssertEqual(m.sort, .memory)
        XCTAssertEqual(m.visibleProcesses.count, 10)
        XCTAssertEqual(m.visibleProcesses.first?.name, "p20")  // top_memory 순서 (rss 큰 것부터)
        XCTAssertTrue(m.canExpand)
        XCTAssertEqual(m.expandTitle, "20개 보기")
        m.sort = .cpu
        XCTAssertEqual(m.visibleProcesses.first?.cpu, 20)
        m.toggleExpanded()
        XCTAssertEqual(m.visibleProcesses.count, 20)
        XCTAssertEqual(m.expandTitle, "10개만 보기")
        m.toggleExpanded()
        XCTAssertEqual(m.visibleProcesses.count, 10)
    }

    func testFewProcessesNoToggle() async {
        let api = FakeSystemAPI(); api.script = [.success(status(procs: 6))]
        let m = model(api)
        await m.refresh()
        XCTAssertEqual(m.visibleProcesses.count, 6)
        XCTAssertFalse(m.canExpand)
    }

    func testFailureKeepsLastValueAndShowsAge() async {
        let api = FakeSystemAPI()
        api.script = [.success(status(cpu: 42)), .failure(APIError.unreachable)]
        var t = Date(timeIntervalSince1970: 1000)
        let m = model(api, clock: { t })
        await m.refresh()
        XCTAssertEqual(m.status?.cpu.percent, 42)
        XCTAssertEqual(m.headerText(now: t), "my-mac · 0초 전 갱신")
        t = Date(timeIntervalSince1970: 1025)
        await m.refresh()
        XCTAssertEqual(m.status?.cpu.percent, 42)
        XCTAssertTrue(m.refreshFailed)
        XCTAssertEqual(m.headerText(now: t), "my-mac · 갱신 실패 · 25초 전 값")
        XCTAssertEqual(m.state, .loaded)
    }

    func testFirstFailureWithoutValue() async {
        let api = FakeSystemAPI(); api.script = [.failure(APIError.unreachable)]
        let m = model(api)
        await m.refresh()
        XCTAssertNil(m.status)
        XCTAssertEqual(m.state, .failed)
        XCTAssertEqual(m.headerText(now: Date()), "갱신 실패")
    }

    func testNotFoundIsUnsupportedAndStopsRequesting() async {
        let api = FakeSystemAPI(); api.script = [.failure(APIError.notFound)]
        let m = model(api)
        await m.refresh()
        XCTAssertEqual(m.state, .unsupported)
        await m.refresh()
        await m.run(interval: .milliseconds(5))
        XCTAssertEqual(api.calls, 1)
        XCTAssertEqual(m.unsupportedText, "서버가 지원하지 않음")
    }

    func testPsutilMissing501IsUnsupportedToo() async {
        let api = FakeSystemAPI(); api.script = [.failure(APIError.server(501))]
        let m = model(api)
        await m.refresh()
        XCTAssertEqual(m.state, .unsupported)
    }

    func testLoopStopsWhenCancelled() async throws {
        let api = FakeSystemAPI(); api.script = [.success(status())]
        let m = model(api)
        let task = Task { await m.run(interval: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(120))
        task.cancel()
        await task.value
        let after = api.calls
        XCTAssertGreaterThan(after, 1)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.calls, after)
    }

    func testCancelledFetchKeepsStateUntouched() async {
        let api = FakeSystemAPI(); api.script = [.success(status(cpu: 7))]
        let m = model(api)
        await m.refresh()
        let cancelling = ServerStatusModel(fetch: { throw CancellationError() }, now: { Date() })
        await cancelling.refresh()
        XCTAssertEqual(cancelling.state, .loading)
        XCTAssertFalse(cancelling.refreshFailed)
    }

    func testRefreshWhileInFlightAwaitsTheRunningFetch() async throws {
        let gate = AsyncStream<Void>.makeStream()
        var calls = 0
        let m = ServerStatusModel(fetch: {
            calls += 1
            for await _ in gate.stream { break }
            return status(cpu: 42)
        }, now: { Date(timeIntervalSince1970: 1000) })
        let first = Task { await m.refresh() }
        try await Task.sleep(for: .milliseconds(50))
        var secondDone = false
        let second = Task { await m.refresh(); secondDone = true }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(secondDone)  // waits instead of returning at once
        gate.continuation.yield()
        await first.value; await second.value
        XCTAssertTrue(secondDone)
        XCTAssertEqual(calls, 1)
        XCTAssertEqual(m.status?.cpu.percent, 42)
    }

    func testCancelledSummaryKeepsPrevious() async {
        let prev = [ServerStatusFormat.SummaryPart(label: "CPU", text: "1%", warn: false)]
        let r = await ServerStatusFormat.loadSummary(previous: prev) { throw CancellationError() }
        XCTAssertEqual(r, prev)
        let bad = await ServerStatusFormat.loadSummary(previous: prev) { throw APIError.notFound }
        XCTAssertNil(bad)
    }

    func testSummaryLoadReturnsNilOnFailure() async {
        let ok = await ServerStatusFormat.loadSummary { status(cpu: 34, mem: 73, disk: 96) }
        XCTAssertEqual(ok?.map(\.text), ["34%", "73%", "96%"])
        let bad = await ServerStatusFormat.loadSummary { throw APIError.notFound }
        XCTAssertNil(bad)
    }
}

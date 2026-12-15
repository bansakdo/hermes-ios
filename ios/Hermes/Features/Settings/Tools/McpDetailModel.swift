// 구현 목적: MCP 서버 상세(시안 McpDetail)의 상태 — 켜기, 도구 고르기, 연결 시험, 삭제.
// 설계: 서버 응답으로만 상태를 바꾼다. 실패하면 이전 값을 그대로 두어 스위치·체크가 저절로 되돌아간다.
// stdio 켜기의 시험 요구는 서버가 강제(409 test_required) — 앱은 안내만 한다.
import Foundation
import Observation

@Observable @MainActor
final class McpDetailModel {
    private(set) var detail: McpDetail?
    /// Hermes가 쓰는 도구(켠 것).
    private(set) var included: Set<String> = []
    private(set) var testResult: McpTestResult?
    var notice: String?
    private(set) var busy = false
    private(set) var loadFailed = false
    /// 켜기 요청 중 스위치가 보일 값(응답 전 되튀지 않게).
    private(set) var pendingEnabled: Bool?

    @ObservationIgnored private let api: ToolConnectionsAPI
    @ObservationIgnored let profile: String
    @ObservationIgnored let name: String

    init(api: ToolConnectionsAPI, profile: String, name: String, initialTest: McpTestResult? = nil) {
        self.api = api
        self.profile = profile
        self.name = name
        if let initialTest { applyTest(initialTest) }
    }

    var canDelete: Bool { detail?.source == "config" }

    /// 상세에서 보일 도구 목록: 연결돼 있으면 서버의 라이브 목록, 아니면 마지막 시험 결과.
    var tools: [McpTool] {
        if let live = detail?.tools, !live.isEmpty { return live }
        return testResult?.tools ?? detail?.tools ?? []
    }

    /// 목록 화면에 돌려줄 요약.
    var summary: McpSummary? {
        guard let d = detail else { return nil }
        return McpSummary(name: d.name, transport: d.transport, source: d.source, plugin: d.plugin,
                          enabled: d.enabled, status: d.status, errorKind: d.errorKind, toolCount: d.toolCount,
                          auth: d.auth)
    }

    func load() async {
        do {
            let d = try await api.mcpDetail(profile: profile, server: name)
            apply(d)
            loadFailed = false
        } catch is CancellationError {
            return
        } catch {
            if detail == nil { loadFailed = true } else { notice = "불러오기 실패" }
        }
    }

    @discardableResult
    func setEnabled(_ on: Bool) async -> Bool {
        guard detail != nil, !busy else { return false }
        busy = true
        pendingEnabled = on
        defer {
            busy = false
            pendingEnabled = nil
        }
        do {
            let result = try await api.setMcpEnabled(profile: profile, server: name, enabled: on)
            notice = nil
            await applyResponse(result.server)
            return true
        } catch APIError.toolConflict("test_required") {
            notice = "연결 시험 필요"
        } catch {
            notice = "저장 실패"
        }
        return false
    }

    func toggleTool(_ tool: String) async {
        var next = included
        if next.contains(tool) { next.remove(tool) } else { next.insert(tool) }
        await sendFilter(next)
    }

    func selectAll() async {
        await sendFilter(Set(tools.map(\.name)))
    }

    func runTest() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let result = try await api.testMcpServer(profile: profile, server: name)
            applyTest(result)
            // last_test·상태가 바뀌었으니 상세를 다시 받는다(실패해도 시험 결과는 그대로).
            if let d = try? await api.mcpDetail(profile: profile, server: name) { apply(d) }
        } catch {
            notice = "연결 실패"
        }
    }

    func delete() async -> Bool {
        guard canDelete, !busy else { return false }
        busy = true
        defer { busy = false }
        do {
            try await api.deleteMcpServer(profile: profile, server: name)
            return true
        } catch {
            notice = "삭제 실패"
            return false
        }
    }

    // MARK: 내부

    /// 모두 켬 → 필터 없앰(nil, nil), 하나도 없음 → include [], 일부 → 켠 것 정렬해 include.
    private func sendFilter(_ next: Set<String>) async {
        guard !busy else { return }
        let all = Set(tools.map(\.name))
        let include: [String]? = all.isSubset(of: next) ? nil : next.sorted()
        busy = true
        defer { busy = false }
        do {
            let result = try await api.setMcpTools(profile: profile, server: name, include: include, exclude: nil)
            await applyResponse(result.server, keepIncluded: next)
        } catch {
            notice = "저장 실패"
        }
    }

    /// 저장은 됐는데 응답에 상세가 없으면(서버가 못 읽음) 상세를 다시 받는다.
    private func applyResponse(_ d: McpDetail?, keepIncluded: Set<String>? = nil) async {
        if let d {
            apply(d, keepIncluded: keepIncluded)
        } else if let fresh = try? await api.mcpDetail(profile: profile, server: name) {
            apply(fresh, keepIncluded: keepIncluded)
        } else {
            notice = "불러오기 실패"
        }
    }

    private func apply(_ d: McpDetail, keepIncluded: Set<String>? = nil) {
        detail = d
        if let keepIncluded {
            included = keepIncluded
        } else {
            recomputeIncluded()
        }
    }

    private func applyTest(_ result: McpTestResult) {
        testResult = result
        notice = result.ok ? "연결 시험 통과" : "연결 실패"
        if detail != nil, included.isEmpty, detail?.toolsFilter == nil { recomputeIncluded() }
    }

    private func recomputeIncluded() {
        let names = tools.map(\.name)
        switch (detail?.toolsFilter?.include, detail?.toolsFilter?.exclude) {
        case let (include?, _): included = Set(include)
        case let (nil, exclude?): included = Set(names).subtracting(exclude)
        case (nil, nil): included = Set(names)
        }
    }
}

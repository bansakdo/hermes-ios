// 구현 목적: 플러그인 카탈로그 모델 — 검색 쿼리·limit, 입력 디바운스(주입한 sleep), 설치 가능 조건, 설치 본문·결과 반영.
import XCTest
@testable import Hermes

/// 주입용 sleep: 부른 쪽을 풀어 줄 때까지 붙잡아 두고, 요청한 시간을 기록한다.
actor SleepGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private(set) var durations: [Duration] = []

    var waiting: Int { waiters.count }

    func sleep(_ d: Duration) async {
        durations.append(d)
        await withCheckedContinuation { waiters.append($0) }
    }

    func releaseAll() {
        let all = waiters
        waiters = []
        all.forEach { $0.resume() }
    }
}

private func entry(_ name: String, requires: [String] = [], missing: [String] = [],
                   installed: Bool = false) -> CatalogEntry {
    CatalogEntry(name: name, title: name, description: "", version: "1.0.0", tier: "", installed: installed,
                 requiresEnv: requires, missingEnv: missing, expectedActivation: .nextChat)
}

@MainActor
final class PluginCatalogModelTests: XCTestCase {
    private func immediate() -> PluginCatalogModel.Sleep { { _ in } }

    func testSearchSendsQueryAndLimit50() async {
        let api = FakePluginAPI()
        await api.setCatalog(CatalogPage(total: 2970, entries: [entry("notion")]))
        let model = PluginCatalogModel(api: api, profile: "default", sleep: immediate())
        model.query = "notion"
        await model.search()
        let calls = await api.catalogCalls
        XCTAssertEqual(calls, [.init(query: "notion", limit: 50)])
        XCTAssertEqual(model.page?.total, 2970)
        XCTAssertEqual(model.page?.entries.map(\.name), ["notion"])
    }

    func testRapidTypingSearchesOnlyLast() async throws {
        let api = FakePluginAPI()
        let gate = SleepGate()
        let model = PluginCatalogModel(api: api, profile: "default", sleep: { await gate.sleep($0) })
        var tasks: [Task<Void, Never>] = []
        for q in ["n", "no", "notion"] {
            model.query = q
            tasks.append(Task { await model.search() })
            // 다음 입력 전에 이번 검색이 디바운스 대기에 들어갈 때까지 기다린다.
            for _ in 0..<1000 where await gate.waiting < tasks.count { await Task.yield() }
        }
        let waiting = await gate.waiting
        XCTAssertEqual(waiting, 3)
        await gate.releaseAll()
        for t in tasks { await t.value }
        let calls = await api.catalogCalls
        XCTAssertEqual(calls, [.init(query: "notion", limit: 50)])
        let durations = await gate.durations
        XCTAssertEqual(durations, Array(repeating: .milliseconds(300), count: 3))
    }

    func testCanInstallNeedsMissingKeys() {
        let model = PluginCatalogModel(api: FakePluginAPI(), profile: "default", sleep: immediate())
        let e = entry("notion", requires: ["NOTION_API_KEY", "SET_KEY"], missing: ["NOTION_API_KEY"])
        XCTAssertFalse(model.canInstall(e))
        model.keyDrafts["notion"] = ["NOTION_API_KEY": "  "]
        XCTAssertFalse(model.canInstall(e))
        model.keyDrafts["notion"] = ["NOTION_API_KEY": "secret"]
        XCTAssertTrue(model.canInstall(e))
        XCTAssertTrue(model.canInstall(entry("plain")))
        XCTAssertFalse(model.canInstall(entry("done", installed: true)))
    }

    func testInstallSendsOnlyTypedKeysAndMarksInstalled() async {
        let api = FakePluginAPI()
        let e = entry("notion", requires: ["NOTION_API_KEY", "OPTIONAL_KEY"], missing: ["NOTION_API_KEY"])
        await api.setCatalog(CatalogPage(total: 10, entries: [e, entry("other")]))
        let installed = makePlugin(key: "notion", status: "enabled")
        await api.setInstall(PluginInstallResult(plugin: installed, activation: .nextChat, missingEnv: []))
        let model = PluginCatalogModel(api: api, profile: "default", sleep: immediate())
        await model.search()
        model.expanded = "notion"
        model.keyDrafts["notion"] = ["NOTION_API_KEY": "secret", "OPTIONAL_KEY": ""]
        let result = await model.install(e)
        XCTAssertEqual(result?.plugin, installed)
        let calls = await api.installCalls
        XCTAssertEqual(calls, [.init(name: "notion", env: ["NOTION_API_KEY": "secret"])])
        XCTAssertEqual(model.page?.entries.first { $0.name == "notion" }?.installed, true)
        XCTAssertEqual(model.page?.entries.first { $0.name == "other" }?.installed, false)
        XCTAssertNil(model.keyDrafts["notion"])
        XCTAssertNil(model.installing)
        XCTAssertEqual(model.notice, "설치됨")
    }

    /// 파일은 놓였지만 켜기가 거절됨: 실패가 아니라 설치됨(꺼짐)으로 보이고 다시 설치할 수 없다.
    func testInstallWithEnableRefusedCountsAsInstalled() async {
        let api = FakePluginAPI()
        let e = entry("notion")
        await api.setCatalog(CatalogPage(total: 1, entries: [e]))
        await api.setInstall(PluginInstallResult(plugin: makePlugin(key: "notion", status: "not_enabled"),
                                                 activation: nil, missingEnv: [], enableRefused: "enable refused: x"))
        let model = PluginCatalogModel(api: api, profile: "default", sleep: immediate())
        await model.search()
        let result = await model.install(e)
        XCTAssertNotNil(result)
        XCTAssertEqual(model.notice, "설치됨 · 켜기 거절")
        XCTAssertEqual(model.page?.entries.first?.installed, true)
        XCTAssertFalse(model.canInstall(model.page!.entries[0]))
    }

    func testInstallBusyShowsFailure() async {
        let api = FakePluginAPI()
        let e = entry("notion")
        await api.setCatalog(CatalogPage(total: 1, entries: [e]))
        await api.setInstall(nil, error: APIError.toolConflict("busy"))
        let model = PluginCatalogModel(api: api, profile: "default", sleep: immediate())
        await model.search()
        let result = await model.install(e)
        XCTAssertNil(result)
        XCTAssertEqual(model.notice, "설치 실패")
        XCTAssertNil(model.installing)
        XCTAssertEqual(model.page?.entries.first?.installed, false)
    }

    func testInstallBlockedWhenKeysMissing() async {
        let api = FakePluginAPI()
        let model = PluginCatalogModel(api: api, profile: "default", sleep: immediate())
        let result = await model.install(entry("notion", requires: ["K"], missing: ["K"]))
        XCTAssertNil(result)
        let calls = await api.installCalls
        XCTAssertEqual(calls, [])
    }

    func testRowSubtitle() {
        var e = entry("notion")
        e.description = "페이지 읽기"
        XCTAssertEqual(PluginCatalogView.subtitle(e), "페이지 읽기 · v1.0.0")
        e.version = ""
        e.expectedActivation = .restart
        XCTAssertEqual(PluginCatalogView.subtitle(e), "페이지 읽기 · 재시작 필요")
    }
}

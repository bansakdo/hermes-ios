// 구현 목적: 도구 연결 › 플러그인 목록의 거르기(전체·설치됨·번들·미설치), 검색, 접는 구역, 미설치 카탈로그 검색을 검증한다.
import XCTest
@testable import Hermes

private func plug(_ key: String, source: String, name: String? = nil, description: String = "") -> PluginItem {
    PluginItem(key: key, name: name ?? key, version: "1.0.0", description: description, source: source,
               status: "enabled", protected: false, removable: source != "bundled", env: [])
}

private func entry(_ name: String, installed: Bool = false) -> CatalogEntry {
    CatalogEntry(name: name, title: name, description: "", version: "1.0.0", tier: "official", installed: installed,
                 requiresEnv: [], missingEnv: [], expectedActivation: .nextChat)
}

private let samplePlugins = [
    plug("google", source: "catalog", description: "Gmail·캘린더 도구"),
    plug("hermes-app", source: "user"),
    plug("my-pkg", source: "entrypoint", name: "My Package"),
    plug("telegram", source: "bundled", description: "Telegram platform adapter"),
    plug("openai", source: "bundled", name: "OpenAI"),
    plug("discord", source: "bundled"),
]

@MainActor
final class PluginListFilterTests: XCTestCase {
    private func loadedStore() async -> ToolsStore {
        let api = FakeToolsAPI()
        await api.set(servers: [], plugins: samplePlugins, for: "default")
        let store = ToolsStore(api: api)
        await store.refresh()
        return store
    }

    // MARK: 출처·검색 (순수 함수)

    func testSectionBySource() {
        XCTAssertEqual(PluginSection.of(plug("a", source: "catalog")), .installed)
        XCTAssertEqual(PluginSection.of(plug("a", source: "user")), .installed)
        XCTAssertEqual(PluginSection.of(plug("a", source: "entrypoint")), .installed)
        XCTAssertEqual(PluginSection.of(plug("a", source: "bundled")), .bundled)
    }

    func testSearchMatchesKeyNameDescriptionIgnoringCase() {
        let p = plug("my-pkg", source: "user", name: "My Package", description: "Telegram Adapter")
        XCTAssertTrue(ToolPresentation.matches(p, query: ""))
        XCTAssertTrue(ToolPresentation.matches(p, query: "  "))
        XCTAssertTrue(ToolPresentation.matches(p, query: "MY-PKG"))
        XCTAssertTrue(ToolPresentation.matches(p, query: "package"))
        XCTAssertTrue(ToolPresentation.matches(p, query: " telegram "))
        XCTAssertFalse(ToolPresentation.matches(p, query: "discord"))
    }

    func testEmptyTexts() {
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .all, query: "zzz"), "검색 결과 없음")
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .notInstalled, query: "zzz"), "검색 결과 없음")
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .all, query: ""), "플러그인 없음")
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .installed, query: ""), "설치한 플러그인 없음")
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .bundled, query: ""), "기본 포함 플러그인 없음")
        XCTAssertEqual(ToolPresentation.pluginEmptyText(filter: .notInstalled, query: ""), "미설치 플러그인 없음")
    }

    // MARK: 스토어 거르기

    func testFilterBySource() async {
        let store = await loadedStore()
        XCTAssertEqual(store.pluginFilter, .all)
        XCTAssertEqual(store.visiblePlugins.map(\.key), samplePlugins.map(\.key))
        store.pluginFilter = .installed
        XCTAssertEqual(store.visiblePlugins.map(\.key), ["google", "hermes-app", "my-pkg"])
        store.pluginFilter = .bundled
        XCTAssertEqual(store.visiblePlugins.map(\.key), ["telegram", "openai", "discord"])
    }

    func testSearchWithinCurrentFilter() async {
        let store = await loadedStore()
        store.pluginQuery = "TELEGRAM"
        XCTAssertEqual(store.visiblePlugins.map(\.key), ["telegram"])
        store.pluginFilter = .installed
        XCTAssertEqual(store.visiblePlugins.map(\.key), [])
        store.pluginQuery = "gmail"
        XCTAssertEqual(store.visiblePlugins.map(\.key), ["google"])
    }

    func testSectionCountsAndChipCounts() async {
        let store = await loadedStore()
        XCTAssertEqual(store.plugins(in: .installed).count, 3)
        XCTAssertEqual(store.plugins(in: .bundled).count, 3)
        XCTAssertEqual(store.chipCount(.all), 6)
        XCTAssertEqual(store.chipCount(.installed), 3)
        XCTAssertEqual(store.chipCount(.bundled), 3)
        XCTAssertNil(store.chipCount(.notInstalled))
        store.pluginQuery = "g"
        // 구역 수는 검색에 맞는 것만 센다.
        XCTAssertEqual(store.plugins(in: .installed).map(\.key), ["google", "my-pkg"])
        XCTAssertEqual(store.plugins(in: .bundled).map(\.key), ["telegram"])
        // 칩 수는 검색과 상관없이 전체 수.
        XCTAssertEqual(store.chipCount(.bundled), 3)
    }

    func testDefaultCollapseAndToggle() async {
        let store = await loadedStore()
        XCTAssertTrue(store.isExpanded(.installed))
        XCTAssertFalse(store.isExpanded(.bundled))
        store.toggle(.bundled)
        XCTAssertTrue(store.isExpanded(.bundled))
        store.toggle(.installed)
        XCTAssertFalse(store.isExpanded(.installed))
        // 다른 거르기로 갔다 와도 기억한다.
        store.pluginFilter = .bundled
        store.pluginFilter = .all
        XCTAssertFalse(store.isExpanded(.installed))
        XCTAssertTrue(store.isExpanded(.bundled))
    }

    func testSearchAutoExpandsSectionsWithMatches() async {
        let store = await loadedStore()
        XCTAssertFalse(store.isExpanded(.bundled))
        store.pluginQuery = "discord"
        XCTAssertTrue(store.isExpanded(.bundled))
        // 검색 중에 접을 수 있고, 검색을 지우면 원래 상태로 돌아간다.
        store.toggle(.bundled)
        XCTAssertFalse(store.isExpanded(.bundled))
        store.pluginQuery = ""
        XCTAssertFalse(store.isExpanded(.bundled))
        store.pluginQuery = "telegram"
        XCTAssertTrue(store.isExpanded(.bundled))
    }

    // MARK: 미설치(카탈로그)

    func testNotInstalledQueriesCatalogWithSearchTextDebounced() async {
        let api = FakePluginAPI()
        await api.setCatalog(CatalogPage(total: 2970, entries: [entry("notion"), entry("google", installed: true)]))
        let gate = SleepGate()
        let store = ToolsStore(api: api, catalogSleep: { await gate.sleep($0) })
        store.pluginFilter = .notInstalled
        var tasks: [Task<Void, Never>] = []
        for q in ["n", "no", "notion "] {
            store.pluginQuery = q
            tasks.append(Task { await store.searchCatalog() })
            for _ in 0..<1000 where await gate.waiting < tasks.count { await Task.yield() }
        }
        await gate.releaseAll()
        for t in tasks { await t.value }
        let calls = await api.catalogCalls
        XCTAssertEqual(calls, [.init(query: "notion", limit: 50)])
        let durations = await gate.durations
        XCTAssertEqual(durations, Array(repeating: .milliseconds(300), count: 3))
        // 이미 설치된 카탈로그 항목은 미설치 목록에 없다.
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["notion"])
        XCTAssertEqual(store.catalogTotal, 2970)
    }

    func testNotInstalledFirstLoadIsImmediate() async {
        let api = FakePluginAPI()
        await api.setCatalog(CatalogPage(total: 1, entries: [entry("slack")]))
        let store = ToolsStore(api: api, catalogSleep: { _ in XCTFail("처음 불러오기는 기다리지 않는다") })
        await store.searchCatalog(immediately: true)
        let calls = await api.catalogCalls
        XCTAssertEqual(calls, [.init(query: "", limit: 50)])
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["slack"])
    }

    /// 프로필을 바꾸면 카탈로그를 새로 만들고, 옛 프로필의 늦은 응답은 새 목록에 섞이지 않는다.
    func testProfileSwitchResetsCatalogAndDropsLateOldResponse() async {
        let api = FakeToolsAPI()
        await api.set(servers: [], plugins: samplePlugins, for: "default")
        await api.setCatalog(CatalogPage(total: 1, entries: [entry("old-one")]), for: "default")
        await api.setCatalog(CatalogPage(total: 1, entries: [entry("work-one")]), for: "work")
        let gate = SleepGate()
        await api.holdCatalog(for: "default", gate: gate)
        let store = ToolsStore(api: api, catalogSleep: { _ in })
        store.pluginFilter = .notInstalled
        let before = store.catalog
        let late = Task { await store.searchCatalogForCurrentQuery() }
        for _ in 0..<1000 where await gate.waiting < 1 { await Task.yield() }
        await store.select(profile: "work")
        XCTAssertFalse(before === store.catalog)
        XCTAssertEqual(store.catalog.profile, "work")
        await store.searchCatalogForCurrentQuery()
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["work-one"])
        await gate.releaseAll()
        await late.value
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["work-one"], "옛 프로필 응답은 버린다")
        let profiles = await api.catalogProfiles
        XCTAssertEqual(profiles, ["default", "work"])
    }

    /// 미설치에 들어오거나 다시 들어올 때는 바로 찾고, 머무는 동안 검색어가 바뀔 때만 300ms 기다린다.
    func testNotInstalledEntryIsImmediateTypingIsDebounced() async {
        let api = FakePluginAPI()
        await api.setCatalog(CatalogPage(total: 9, entries: [entry("notion")]))
        let gate = SleepGate()
        let store = ToolsStore(api: api, catalogSleep: { await gate.sleep($0) })
        store.pluginFilter = .notInstalled
        await store.searchCatalogForCurrentQuery()
        // 나갔다가 다른 검색어로 다시 들어오면 기다리지 않는다.
        store.pluginFilter = .all
        store.pluginQuery = "notion"
        store.pluginFilter = .notInstalled
        await store.searchCatalogForCurrentQuery()
        var durations = await gate.durations
        XCTAssertEqual(durations, [], "들어올 때는 디바운스 없음")
        var calls = await api.catalogCalls
        XCTAssertEqual(calls.map(\.query), ["", "notion"])
        // 머무는 동안 입력하면 디바운스.
        store.pluginQuery = "slack"
        let typing = Task { await store.searchCatalogForCurrentQuery() }
        for _ in 0..<1000 where await gate.waiting < 1 { await Task.yield() }
        durations = await gate.durations
        XCTAssertEqual(durations, [.milliseconds(300)])
        await gate.releaseAll()
        await typing.value
        calls = await api.catalogCalls
        XCTAssertEqual(calls.map(\.query), ["", "notion", "slack"])
        // 다른 칸(세그먼트)으로 갔다 와도 들어올 때로 친다.
        store.leaveNotInstalled()
        store.pluginQuery = "todo"
        await store.searchCatalogForCurrentQuery()
        durations = await gate.durations
        XCTAssertEqual(durations.count, 1)
    }

    /// 한 번 받은 뒤 새 검색어가 실패하면 실패를 보이고, 앞 검색어의 결과는 보이지 않는다.
    func testCatalogFailureAfterFirstLoadHidesStaleResults() async {
        let api = FakeToolsAPI()
        await api.setCatalog(CatalogPage(total: 9, entries: [entry("notion")]), for: "default")
        let store = ToolsStore(api: api, catalogSleep: { _ in })
        store.pluginFilter = .notInstalled
        await store.searchCatalogForCurrentQuery()
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["notion"])
        XCTAssertFalse(store.catalogFailed)
        await api.setCatalog(nil, for: "default")
        store.pluginQuery = "slack"
        await store.searchCatalogForCurrentQuery()
        XCTAssertTrue(store.catalogFailed)
        XCTAssertEqual(store.notInstalledEntries, [], "앞 검색어 결과를 새 검색어 결과처럼 보이지 않는다")
        // 다시 성공하면 실패가 걷힌다.
        await api.setCatalog(CatalogPage(total: 9, entries: [entry("slack")]), for: "default")
        await store.searchCatalog(immediately: true)
        XCTAssertFalse(store.catalogFailed)
        XCTAssertEqual(store.notInstalledEntries.map(\.name), ["slack"])
    }

    /// 검색어를 기다리는 동안(아직 응답 전)에도 앞 검색어 결과는 보이지 않는다.
    func testPendingQueryHidesPreviousResults() async {
        let api = FakeToolsAPI()
        await api.setCatalog(CatalogPage(total: 9, entries: [entry("notion")]), for: "default")
        let store = ToolsStore(api: api, catalogSleep: { _ in })
        store.pluginFilter = .notInstalled
        await store.searchCatalogForCurrentQuery()
        store.pluginQuery = "sl"
        XCTAssertEqual(store.notInstalledEntries, [])
        XCTAssertFalse(store.catalogFailed)
    }

    /// 검색어가 바뀌면 검색 중에 접은 구역도 다시 펼친다(맞는 것이 있으면 자동 펼침).
    func testSearchCollapseResetsWhenQueryChanges() async {
        let store = await loadedStore()
        store.pluginQuery = "google"
        store.toggle(.installed)
        XCTAssertFalse(store.isExpanded(.installed))
        store.pluginQuery = "gmail"
        XCTAssertTrue(store.isExpanded(.installed))
    }

    func testNotInstalledCountText() {
        XCTAssertEqual(ToolPresentation.notInstalledCountText(shown: 7, fetched: 9, total: 2970),
                       "카탈로그 앞 9개 중 미설치 7개 · 나머지는 검색으로")
        XCTAssertEqual(ToolPresentation.notInstalledCountText(shown: 2, fetched: 3, total: 3), "미설치 2개")
    }

    func testBundledLabelMatchesRowSubtitle() {
        XCTAssertEqual(PluginFilter.bundled.title, "기본 포함")
        XCTAssertEqual(PluginSection.bundled.title, "기본 포함")
    }
}

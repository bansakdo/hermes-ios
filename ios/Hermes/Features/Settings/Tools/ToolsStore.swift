// 구현 목적: 도구 연결 목록의 상태. 고른 프로필의 MCP 서버·플러그인 목록을 함께 받고, 상세 화면이 바꾼 값을 바로 반영한다.
// 설계: 두 목록은 한 번에 받아 함께 바꾼다. 한 번 받은 뒤의 실패는 기존 목록을 그대로 둔다(ProfilesStore와 같은 규칙).
// 플러그인 목록은 거르기(전체·설치됨·번들·미설치)·검색·접는 구역을 가진다. 미설치는 공식 카탈로그 검색(PluginCatalogModel)을 그대로 쓴다.
import Foundation
import Observation

enum ToolSegment: Hashable, CaseIterable {
    case mcp, plugins

    var title: String { self == .mcp ? "MCP 서버" : "플러그인" }
}

/// 플러그인 목록 거르기 칩.
enum PluginFilter: String, Hashable, CaseIterable {
    case all, installed, bundled, notInstalled

    var title: String {
        switch self {
        case .all: "전체"
        case .installed: "설치됨"
        case .bundled: "기본 포함"
        case .notInstalled: "미설치"
        }
    }
}

/// 전체 거르기의 접는 구역. 출처가 bundled면 기본 포함(행 부제와 같은 말), 나머지(catalog·user·entrypoint)는 설치됨.
enum PluginSection: String, Hashable, CaseIterable {
    case installed, bundled

    var title: String { self == .installed ? "설치됨" : "기본 포함" }

    static func of(_ p: PluginItem) -> PluginSection { p.source == "bundled" ? .bundled : .installed }
}

@Observable @MainActor
final class ToolsStore {
    var profile: String = "default"
    var segment: ToolSegment = .mcp
    private(set) var servers: [McpSummary] = []
    private(set) var appChatsUseMcp: String = "all"
    private(set) var plugins: [PluginItem] = []
    private(set) var loaded = false
    /// 아직 한 번도 못 받은 채로 마지막 불러오기가 실패했으면 true.
    private(set) var loadFailed = false
    /// 목록 위 적용 배너 한 줄(잠시 뒤 스스로 거둔다).
    private(set) var banner: String?
    /// 프로필 메뉴에 보일 목록. 비어 있으면 메뉴 대신 현재 프로필 이름만 보인다.
    private(set) var profiles: [ProfileSummary] = []

    // MARK: 플러그인 거르기·검색

    var pluginFilter: PluginFilter = .all {
        // 미설치를 떠나면 다음에 들어올 때 바로 찾는다.
        didSet { if pluginFilter != .notInstalled { leaveNotInstalled() } }
    }
    var pluginQuery = "" {
        // 검색어가 바뀌면 검색 중에 접은 구역은 잊는다(맞는 구역 자동 펼침, 지우면 원래 접힘 상태).
        didSet { if oldValue != pluginQuery { searchCollapsed = [] } }
    }
    /// 접어 둔 구역(앱을 켜 둔 동안 기억). 번들은 처음에 접혀 있다.
    private(set) var collapsed: Set<PluginSection> = [.bundled]
    /// 검색 중에 접은 구역. 검색 중에는 맞는 것이 있는 구역을 모두 펼친다.
    private(set) var searchCollapsed: Set<PluginSection> = []
    /// 미설치 거르기가 쓰는 공식 카탈로그 검색. 프로필이 바뀌면 새로 만든다.
    private(set) var catalog: PluginCatalogModel

    @ObservationIgnored private let api: ToolConnectionsAPI
    @ObservationIgnored private let catalogSleep: PluginCatalogModel.Sleep
    @ObservationIgnored private var bannerSerial = 0
    /// 미설치 화면에서 마지막으로 찾은 검색어. nil이면 아직 들어오지 않음(들어올 때는 바로 찾는다).
    @ObservationIgnored private var catalogActiveQuery: String?

    init(api: ToolConnectionsAPI,
         catalogSleep: @escaping PluginCatalogModel.Sleep = { try await Task.sleep(for: $0) }) {
        self.api = api
        self.catalogSleep = catalogSleep
        catalog = PluginCatalogModel(api: api, profile: "default", sleep: catalogSleep)
    }

    private var trimmedQuery: String { pluginQuery.trimmingCharacters(in: .whitespacesAndNewlines) }

    var isSearching: Bool { !trimmedQuery.isEmpty }

    /// 구역 안에서 검색에 맞는 플러그인(서버 순서 그대로).
    func plugins(in section: PluginSection) -> [PluginItem] {
        plugins.filter { PluginSection.of($0) == section && ToolPresentation.matches($0, query: pluginQuery) }
    }

    /// 지금 거르기·검색에 맞는 플러그인. 미설치는 카탈로그 항목이라 여기에 없다.
    var visiblePlugins: [PluginItem] {
        switch pluginFilter {
        case .all: plugins.filter { ToolPresentation.matches($0, query: pluginQuery) }
        case .installed: plugins(in: .installed)
        case .bundled: plugins(in: .bundled)
        case .notInstalled: []
        }
    }

    /// 칩 옆 개수(검색과 상관없는 전체 수). 미설치는 카탈로그 크기를 모르므로 nil.
    func chipCount(_ filter: PluginFilter) -> Int? {
        switch filter {
        case .all: plugins.count
        case .installed: plugins.filter { PluginSection.of($0) == .installed }.count
        case .bundled: plugins.filter { PluginSection.of($0) == .bundled }.count
        case .notInstalled: nil
        }
    }

    func isExpanded(_ section: PluginSection) -> Bool {
        if isSearching { return !searchCollapsed.contains(section) }
        return !collapsed.contains(section)
    }

    func toggle(_ section: PluginSection) {
        if isSearching {
            searchCollapsed.formSymmetricDifference([section])
        } else {
            collapsed.formSymmetricDifference([section])
        }
    }

    /// 카탈로그 결과가 지금 검색어의 것인지(입력 직후·실패 뒤에는 앞 검색어 결과라 보이지 않는다).
    var catalogIsCurrent: Bool { catalog.page != nil && catalog.pageQuery == trimmedQuery }

    /// 지금 검색어로 카탈로그를 못 받았는지.
    var catalogFailed: Bool {
        catalog.failedQuery == trimmedQuery || (catalog.page == nil && catalog.loadFailed)
    }

    /// 미설치: 지금 검색어의 카탈로그 결과 중 아직 설치하지 않은 것.
    var notInstalledEntries: [CatalogEntry] {
        guard catalogIsCurrent, let page = catalog.page else { return [] }
        return page.entries.filter { !$0.installed }
    }

    var catalogTotal: Int? { catalog.page?.total }

    /// 받은 카탈로그 항목 수(limit 50까지).
    var catalogFetchedCount: Int { catalog.page?.entries.count ?? 0 }

    /// 미설치 화면의 검색: 들어올 때(다시 들어올 때·프로필이 바뀔 때)는 바로, 머무는 동안 검색어가 바뀌면 디바운스.
    func searchCatalogForCurrentQuery() async {
        let typing = catalogActiveQuery.map { $0 != pluginQuery } ?? false
        catalogActiveQuery = pluginQuery
        await searchCatalog(immediately: !typing)
    }

    /// 미설치 화면을 떠남(거르기·세그먼트를 바꿈).
    func leaveNotInstalled() { catalogActiveQuery = nil }

    /// 검색어로 카탈로그를 찾는다(입력은 300ms 디바운스, 처음 열 때·다시 불러오기는 바로).
    func searchCatalog(immediately: Bool = false) async {
        catalog.query = pluginQuery
        await catalog.search(immediately: immediately)
    }

    var currentProfileLabel: String {
        profiles.first { $0.name == profile }.map(ToolPresentation.profileLabel) ?? profile
    }

    func refresh() async {
        let target = profile
        do {
            async let list = api.mcpServers(profile: target)
            async let items = api.plugins(profile: target)
            let (mcp, plugs) = try await (list, items)
            // 기다리는 사이 다른 프로필을 골랐으면 옛 응답은 버린다.
            guard target == profile else { return }
            servers = mcp.servers
            appChatsUseMcp = mcp.appChatsUseMcp
            plugins = plugs
            loaded = true
            loadFailed = false
        } catch is CancellationError {
            return
        } catch {
            guard target == profile else { return }
            if !loaded { loadFailed = true }
        }
    }

    /// 다른 프로필의 목록이 잠깐이라도 보이지 않게 비우고 새로 받는다.
    func select(profile name: String) async {
        guard name != profile || !loaded else { return }
        profile = name
        catalog = PluginCatalogModel(api: api, profile: name, sleep: catalogSleep)
        catalogActiveQuery = nil
        servers = []
        plugins = []
        appChatsUseMcp = "all"
        loaded = false
        loadFailed = false
        await refresh()
    }

    /// 프로필 목록을 받는다. 현재 프로필이 목록에 없으면 기본 프로필로 맞추고 다시 받는다.
    func setProfiles(_ list: [ProfileSummary]) async {
        profiles = list
        guard !list.isEmpty, !list.contains(where: { $0.name == profile }) else { return }
        let fallback = list.first(where: \.isDefault)?.name ?? list[0].name
        await select(profile: fallback)
    }

    func replace(_ s: McpSummary) {
        if let i = servers.firstIndex(where: { $0.name == s.name }) { servers[i] = s }
    }

    func replace(_ p: PluginItem) {
        if let i = plugins.firstIndex(where: { $0.key == p.key }) { plugins[i] = p }
    }

    func removed(server name: String) { servers.removeAll { $0.name == name } }

    func removed(plugin key: String) { plugins.removeAll { $0.key == key } }

    func showBanner(_ text: String, lifetime: Duration = .seconds(4)) {
        bannerSerial += 1
        let serial = bannerSerial
        banner = text
        Task { [weak self] in
            try? await Task.sleep(for: lifetime)
            guard let self, self.bannerSerial == serial else { return }
            self.banner = nil
        }
    }
}

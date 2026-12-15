// 구현 목적: 플러그인 카탈로그(시안 Catalog)의 상태 — 검색(입력 300ms 디바운스, limit 50), 행 펼침, 필요한 키 입력, 설치.
// 설계: 디바운스는 세대 번호로 — 기다리는 사이 새 검색이 오면 옛 검색은 아무것도 안 한다. sleep은 주입받아 테스트가 시간을 쥔다.
// 키 값은 설치 본문으로만 보내고, 성공하면 입력을 비운다(앱에 다시 보이지 않음).
import Foundation
import Observation

@Observable @MainActor
final class PluginCatalogModel {
    typealias Sleep = @Sendable (Duration) async throws -> Void

    static let limit = 50
    static let debounce: Duration = .milliseconds(300)
    static let outsideNote = "카탈로그 밖 플러그인(깃 주소 직접 설치)은 맥에서만"
    static let keysNote = "서버의 .env에 저장, 앱에는 다시 보이지 않음"
    static let enableRefusedNote = "설치됨 · 켜기 거절"

    var query = ""
    private(set) var page: CatalogPage?
    /// 펼친 행의 카탈로그 이름.
    var expanded: String?
    /// 카탈로그 이름 → (키 이름 → 입력 값).
    var keyDrafts: [String: [String: String]] = [:]
    /// 설치 중인 카탈로그 이름.
    private(set) var installing: String?
    var notice: String?
    private(set) var loadFailed = false
    /// `page`를 받은 검색어(앞뒤 공백 뺀 것).
    private(set) var pageQuery: String?
    /// 마지막으로 실패한 검색어. 그 뒤 성공하면 nil.
    private(set) var failedQuery: String?

    @ObservationIgnored private let api: ToolConnectionsAPI
    @ObservationIgnored let profile: String
    @ObservationIgnored private let sleep: Sleep
    @ObservationIgnored private var generation = 0

    init(api: ToolConnectionsAPI, profile: String, sleep: @escaping Sleep = { try await Task.sleep(for: $0) }) {
        self.api = api
        self.profile = profile
        self.sleep = sleep
    }

    /// 입력이 멈춘 뒤 한 번만 검색한다. `immediately`는 처음 열 때·다시 불러오기용.
    func search(immediately: Bool = false) async {
        generation += 1
        let mine = generation
        if !immediately {
            do { try await sleep(Self.debounce) } catch { return }
        }
        guard mine == generation else { return }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let result = try await api.pluginCatalog(profile: profile, query: q, limit: Self.limit)
            guard mine == generation else { return }
            page = result
            pageQuery = q
            failedQuery = nil
            loadFailed = false
            if notice == "불러오기 실패" { notice = nil }
        } catch is CancellationError {
            return
        } catch let e as URLError where e.code == .cancelled {
            // 화면이 검색을 취소한 것: 실패로 보이지 않는다.
            return
        } catch {
            guard mine == generation else { return }
            failedQuery = q
            if page == nil { loadFailed = true } else { notice = "불러오기 실패" }
        }
    }

    /// 필요한 키 중 서버에 없는 것은 모두 채워야 설치 가능. 이미 설치된 것·설치 중에는 불가.
    func canInstall(_ entry: CatalogEntry) -> Bool {
        guard !entry.installed, installing == nil else { return false }
        let drafts = filled(entry.name)
        return entry.missingEnv.allSatisfy { drafts[$0] != nil }
    }

    func install(_ entry: CatalogEntry) async -> PluginInstallResult? {
        guard canInstall(entry) else { return nil }
        let allowed = Set(entry.requiresEnv)
        let env = filled(entry.name).filter { allowed.contains($0.key) }
        installing = entry.name
        defer { installing = nil }
        do {
            let result = try await api.installPlugin(profile: profile, catalogName: entry.name, env: env)
            markInstalled(entry.name)
            keyDrafts[entry.name] = nil
            if expanded == entry.name { expanded = nil }
            // 파일은 놓였지만 켜기가 거절되면 설치된 채 꺼져 있다(다시 설치할 필요 없음, 사유 원문은 보이지 않는다).
            notice = result.enableRefused == nil ? "설치됨" : Self.enableRefusedNote
            return result
        } catch {
            notice = "설치 실패"
            return nil
        }
    }

    // MARK: 내부

    private func filled(_ name: String) -> [String: String] {
        (keyDrafts[name] ?? [:]).compactMapValues { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    private func markInstalled(_ name: String) {
        guard var p = page, let i = p.entries.firstIndex(where: { $0.name == name }) else { return }
        p.entries[i].installed = true
        page = p
    }
}

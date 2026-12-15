// 구현 목적: 설정 › 도구 연결 캡처 전용 테스트(환경 변수가 없으면 건너뜀). 목록(MCP/플러그인), MCP 상세, 명령형 추가 → 명령 확인 →
// 저장 뒤 새 서버 상세로 이동, 플러그인 상세, 카탈로그(펼친 행), 플러그인 거르기(번들·미설치)·검색을 찍는다. 실제 게이트웨이가 아닌 가짜 서버에서만 돈다.
// 서버는 TEST_RUNNER_HERMES_UITEST_SERVER, 저장 폴더는 HERMES_SHOT_DIR, 접미사는 HERMES_SHOT_SUFFIX(light|dark).
// 밝기는 실행 전 `xcrun simctl ui <기기> appearance dark|light`로 정한다. 가짜 서버는 추가한 서버를 기억하므로 실행마다 새로 띄운다.
import XCTest

final class ToolConnectionsScreenshotTests: XCTestCase {
    private var app: XCUIApplication!
    private var dir = ""
    private var suffix = ""
    private var server = ""

    override func setUpWithError() throws {
        let env = ProcessInfo.processInfo.environment
        guard let server = env["HERMES_UITEST_SERVER"], let dir = env["HERMES_SHOT_DIR"], let suffix = env["HERMES_SHOT_SUFFIX"] else {
            throw XCTSkip("캡처 환경 변수가 없어 건너뜀")
        }
        self.server = server
        self.dir = dir
        self.suffix = suffix
        continueAfterFailure = false
    }

    private func launchToTools() {
        app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = "fake-token"
        app.launch()
        let settingsTab = app.tabBars.buttons["설정"]
        XCTAssertTrue(settingsTab.waitForExistence(timeout: 15))
        settingsTab.tap()
        let entry = el("settings.tools")
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        entry.tap()
        XCTAssertTrue(el("tools.mcp.github").waitForExistence(timeout: 10))
    }

    private func shot(_ name: String, wait: TimeInterval = 1.0) {
        Thread.sleep(forTimeInterval: wait)
        let data = XCUIScreen.main.screenshot().pngRepresentation
        XCTAssertNoThrow(try data.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name)-\(suffix).png")))
    }

    private func el(_ id: String) -> XCUIElement { app.descendants(matching: .any)[id].firstMatch }

    private func segment(_ title: String) {
        el("tools.segment").buttons[title].tap()
    }

    private func back() {
        app.navigationBars.buttons.element(boundBy: 0).tap()
    }

    /// 목록 두 장(밝기 비교용). 밝은 모드에서는 이것만 돌린다.
    func test1Lists() {
        launchToTools()
        XCTAssertTrue(app.staticTexts["주소형 · 연결됨 · 도구 26개"].exists)
        XCTAssertEqual(app.switches.count, 0, "목록 행에는 토글이 없다")
        shot("tools-1-mcp-list")
        segment("플러그인")
        XCTAssertTrue(el("tools.plugin.google").waitForExistence(timeout: 5))
        XCTAssertEqual(app.switches.count, 0, "목록 행에는 토글이 없다")
        // 전체: 설치됨은 펼쳐 있고 번들은 접혀 있다.
        XCTAssertEqual(el("tools.pluginSection.bundled").label, "기본 포함 11개")
        XCTAssertFalse(el("tools.plugin.telegram").exists, "번들은 처음에 접혀 있다")
        shot("tools-2-plugin-list")
    }

    /// 플러그인 거르기·검색: 번들 칩, 미설치 칩(카탈로그), 전체에서 검색(맞는 구역 자동 펼침), 미설치 행 → 카탈로그 펼침.
    func test4PluginFilters() {
        launchToTools()
        segment("플러그인")
        XCTAssertTrue(el("tools.plugin.google").waitForExistence(timeout: 5))

        el("tools.pluginSection.bundled").tap()
        XCTAssertTrue(el("tools.plugin.telegram").waitForExistence(timeout: 5), "번들 머리를 누르면 펼친다")
        el("tools.pluginSection.bundled").tap()

        el("tools.pluginFilter.bundled").tap()
        XCTAssertTrue(el("tools.plugin.telegram").waitForExistence(timeout: 5))
        XCTAssertFalse(el("tools.plugin.google").exists, "번들 거르기에는 설치한 플러그인이 없다")
        shot("tools-10-plugin-bundled")

        el("tools.pluginFilter.notInstalled").tap()
        XCTAssertTrue(el("tools.uninstalled.notion").waitForExistence(timeout: 10))
        XCTAssertFalse(el("tools.uninstalled.google").exists, "설치된 카탈로그 항목은 미설치에 없다")
        XCTAssertTrue(app.staticTexts["카탈로그 앞 9개 중 미설치 7개 · 나머지는 검색으로"].exists)
        shot("tools-11-plugin-uninstalled")

        // 한 번 받은 뒤 새 검색어가 실패하면 앞 결과 대신 실패를 보인다.
        let catalogSearch = el("tools.pluginSearch")
        catalogSearch.tap()
        catalogSearch.typeText("fail\n")
        XCTAssertTrue(el("tools.uninstalled.failed").waitForExistence(timeout: 10))
        XCTAssertFalse(el("tools.uninstalled.notion").exists, "실패한 검색어 아래 앞 결과가 남지 않는다")
        shot("tools-15-uninstalled-failed")
        el("tools.pluginSearch.clear").tap()

        el("tools.pluginFilter.all").tap()
        let search = el("tools.pluginSearch")
        XCTAssertTrue(search.waitForExistence(timeout: 5))
        search.tap()
        search.typeText("google\n")
        XCTAssertTrue(el("tools.plugin.google").waitForExistence(timeout: 5))
        XCTAssertTrue(el("tools.plugin.gemini").waitForExistence(timeout: 5), "검색 중에는 맞는 번들 구역을 펼친다")
        XCTAssertFalse(el("tools.plugin.weixin").exists)
        shot("tools-12-plugin-search")

        search.tap()
        search.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 6) + "zzz\n")
        XCTAssertTrue(app.staticTexts["검색 결과 없음"].waitForExistence(timeout: 5))
        shot("tools-13-plugin-search-empty")

        el("tools.pluginSearch.clear").tap()
        el("tools.pluginFilter.notInstalled").tap()
        let linear = el("tools.uninstalled.linear")
        XCTAssertTrue(linear.waitForExistence(timeout: 10))
        linear.tap()
        XCTAssertTrue(el("tools.catalog.installExpanded").waitForExistence(timeout: 10), "미설치 행은 카탈로그를 그 항목을 펼친 채 연다")
        XCTAssertTrue(el("tools.catalog.key.LINEAR_API_KEY").exists)
        shot("tools-14-uninstalled-open")
    }

    func test2McpDetailAndAddStdio() {
        launchToTools()
        el("tools.mcp.github").tap()
        XCTAssertTrue(el("tools.mcpDetail.enabled").waitForExistence(timeout: 10))
        XCTAssertTrue(el("tools.mcpDetail.more").waitForExistence(timeout: 5))
        shot("tools-3-mcp-detail")
        back()

        el("tools.add").tap()
        let transport = el("tools.addMcp.transport")
        XCTAssertTrue(transport.waitForExistence(timeout: 5))
        transport.buttons["명령형"].tap()
        el("tools.addMcp.name").tap()
        el("tools.addMcp.name").typeText("docs-fs")
        el("tools.addMcp.command").tap()
        el("tools.addMcp.command").typeText("npx")
        el("tools.addMcp.args").tap()
        el("tools.addMcp.args").typeText("-y\n@modelcontextprotocol/server-filesystem\n~/Documents")
        el("tools.addMcp.addEnv").tap()
        let key = app.textFields["KEY"].firstMatch
        XCTAssertTrue(key.waitForExistence(timeout: 5))
        key.tap()
        key.typeText("API_KEY")
        let value = app.secureTextFields["값"].firstMatch
        value.tap()
        // 비밀 칸에 초점이 남으면 iOS가 캡처에서 키보드 자리·입력 내용을 가린다. 리턴으로 초점을 거두고 키보드를 내린다.
        value.typeText("secret-value\n")
        shot("tools-4-add-stdio")

        el("tools.addMcp.save").tap()
        let line = el("tools.confirmCommand.line")
        XCTAssertTrue(line.waitForExistence(timeout: 5))
        XCTAssertEqual(line.label, "npx -y @modelcontextprotocol/server-filesystem ~/Documents")
        shot("tools-5-confirm-command")

        el("tools.confirmCommand.save").tap()
        // 시트가 닫힌 뒤 새 서버 상세로 넘어가야 한다.
        XCTAssertTrue(app.navigationBars["docs-fs"].waitForExistence(timeout: 10), "저장 뒤 새 서버 상세로 이동")
        XCTAssertTrue(el("tools.mcpDetail.enabled").waitForExistence(timeout: 10))
        shot("tools-6-added-detail")
    }

    func test3PluginDetailAndCatalog() {
        launchToTools()
        segment("플러그인")
        let google = el("tools.plugin.google")
        XCTAssertTrue(google.waitForExistence(timeout: 5))
        google.tap()
        XCTAssertTrue(el("tools.pluginDetail.enabled").waitForExistence(timeout: 10))
        shot("tools-7-plugin-detail")
        back()

        let weixin = el("tools.plugin.weixin")
        XCTAssertTrue(weixin.waitForExistence(timeout: 5))
        weixin.tap()
        XCTAssertTrue(el("tools.pluginDetail.enabled").waitForExistence(timeout: 10))
        shot("tools-8-plugin-detail-keys")
        back()

        el("tools.add").tap()
        XCTAssertTrue(el("tools.catalog.count").waitForExistence(timeout: 10))
        let search = app.searchFields.firstMatch
        search.tap()
        search.typeText("notion\n")
        let notion = el("tools.catalog.notion")
        XCTAssertTrue(notion.waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["공식 카탈로그 2,970개 중 3개"].waitForExistence(timeout: 5))
        notion.tap()
        XCTAssertTrue(el("tools.catalog.installExpanded").waitForExistence(timeout: 5))
        let key = el("tools.catalog.key.NOTION_API_KEY")
        key.tap()
        key.typeText("secret-value\n")
        shot("tools-9-catalog-expanded")
    }
}

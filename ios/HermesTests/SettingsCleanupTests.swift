// 구현 목적: 설정 정리(2026-11-29) — 주소 가리기, 눈 아이콘, 저장 전 연결 확인 시트, 첫 화면 문구를 확인한다.
import XCTest
@testable import Hermes

final class ServerAddressMaskTests: XCTestCase {
    func testMasksHostAfterThreeCharactersAndKeepsPort() {
        XCTAssertEqual(ServerAddressMask.masked("http://my-mac.tailnet:8643"), "http://my-•••••:8643")
    }

    func testHttpsWithoutPortHasNoPortSuffix() {
        XCTAssertEqual(ServerAddressMask.masked("https://example.ts.net/app"), "https://exa•••••")
    }

    func testPathAndQueryNeverShown() {
        XCTAssertEqual(ServerAddressMask.masked("https://host.example/app/secret?x=1"), "https://hos•••••")
    }

    func testShortHostShowsNoHostCharacters() {
        XCTAssertEqual(ServerAddressMask.masked("http://abc:8643"), "http://•••••:8643")
        XCTAssertEqual(ServerAddressMask.masked("https://h/app"), "https://•••••")
    }

    func testIPAddressFollowsSameRule() {
        XCTAssertEqual(ServerAddressMask.masked("http://100.64.1.2:8643"), "http://100•••••:8643")
    }

    func testInvalidAddressShowsOnlyDots() {
        XCTAssertEqual(ServerAddressMask.masked("not a url"), "•••••")
        XCTAssertEqual(ServerAddressMask.masked("my-mac:8643"), "•••••")
        XCTAssertEqual(ServerAddressMask.masked(""), "•••••")
    }

    func testIPv6KeepsBracketsBalanced() {
        XCTAssertEqual(ServerAddressMask.masked("http://[fd7a:115c::1]:8643/app"), "http://[fd7•••••]:8643")
        XCTAssertEqual(ServerAddressMask.masked("http://[::1]:8643"), "http://[•••••]:8643")
    }

    func testURLOverloadMatchesString() {
        let url = URL(string: "https://my-mac.tailnet/app")!
        XCTAssertEqual(ServerAddressMask.masked(url), "https://my-•••••")
    }
}

final class ServerAddressRevealTests: XCTestCase {
    private let url = URL(string: "http://my-mac.tailnet:8643/app")!

    func testHiddenByDefault() {
        let reveal = ServerAddressReveal()
        XCTAssertEqual(reveal.text(url), "http://my-•••••:8643")
        XCTAssertEqual(reveal.iconName, "eye")
        XCTAssertEqual(reveal.accessibilityLabel, "주소 보기")
    }

    func testToggleShowsFullAddressThenHidesAgain() {
        var reveal = ServerAddressReveal()
        reveal.toggle()
        XCTAssertEqual(reveal.text(url), url.absoluteString)
        XCTAssertEqual(reveal.iconName, "eye.slash")
        XCTAssertEqual(reveal.accessibilityLabel, "주소 가리기")
        reveal.toggle()
        XCTAssertEqual(reveal.text(url), "http://my-•••••:8643")
    }

    /// VoiceOver는 가린 주소의 `•`를 하나씩 기호로 읽으므로 가렸을 때는 `가려진 주소`로 읽는다.
    func testAccessibilityTextOfAddress() {
        var reveal = ServerAddressReveal()
        XCTAssertEqual(reveal.accessibilityText(url), "가려진 주소")
        reveal.toggle()
        XCTAssertEqual(reveal.accessibilityText(url), url.absoluteString)
    }

    func testLeavingScreenHides() {
        var reveal = ServerAddressReveal()
        reveal.toggle()
        reveal.hide()
        XCTAssertFalse(reveal.revealed)
        XCTAssertEqual(reveal.text(url), "http://my-•••••:8643")
    }
}

/// 시뮬레이터 테스트는 서명 없이 돌아 실제 키체인을 쓸 수 없다(-34018). 메모리 저장소로 바꾼다.
private final class MemoryKeychain: TokenStoring {
    var store: [String: String] = [:]
    func get(_ account: String) -> String? { store[account] }
    func set(_ value: String, for account: String) throws { store[account] = value }
}

final class SettingsPresentationTests: XCTestCase {
    private var suite: String!

    override func setUp() { suite = "hermes.tests.\(UUID().uuidString)" }
    override func tearDown() { UserDefaults().removePersistentDomain(forName: suite) }

    func testTerminalRouteOpensWhenReadyElseSettings() {
        XCTAssertEqual(SettingsPresentation.terminalRoute(isReady: true), .openTerminal)
        XCTAssertEqual(SettingsPresentation.terminalRoute(isReady: false), .showSettings)
    }

    func testHomeVisibleCount() {
        let s = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: MemoryKeychain())
        XCTAssertEqual(SettingsPresentation.homeVisibleText(s), "4개 표시")
        s.showWaiting = false
        s.showJobs = false
        XCTAssertEqual(SettingsPresentation.homeVisibleText(s), "2개 표시")
        s.showSummary = false
        s.showRecent = false
        XCTAssertEqual(SettingsPresentation.homeVisibleText(s), "0개 표시")
    }

    func testTokenTextNeverShowsValue() {
        XCTAssertEqual(SettingsPresentation.tokenText("abc123"), "설정됨 · 키체인")
        XCTAssertEqual(SettingsPresentation.tokenText(""), "없음")
    }

    func testConnectionStatusText() {
        XCTAssertEqual(SettingsPresentation.status(.connected), .connected)
        XCTAssertEqual(SettingsPresentation.status(.connecting), .checking)
        XCTAssertEqual(SettingsPresentation.status(.offline), .disconnected)
        XCTAssertEqual(SettingsPresentation.status(.unauthorized), .rejected)
        XCTAssertEqual(ConnectionStatus.connected.text, "● 연결됨")
        XCTAssertEqual(ConnectionStatus.disconnected.text, "연결 안 됨")
        XCTAssertEqual(ConnectionStatus.checking.text, "확인 중")
        XCTAssertEqual(ConnectionStatus.rejected.text, "토큰 거절")
    }

    /// VoiceOver는 `●`를 기호 이름으로 읽으므로 접근성 글에는 넣지 않는다.
    func testConnectionStatusAccessibilityTextHasNoSymbol() {
        XCTAssertEqual(ConnectionStatus.connected.accessibilityText, "연결됨")
        XCTAssertEqual(ConnectionStatus.disconnected.accessibilityText, "연결 안 됨")
        XCTAssertEqual(ConnectionStatus.checking.accessibilityText, "확인 중")
        XCTAssertEqual(ConnectionStatus.rejected.accessibilityText, "토큰 거절")
    }

    func testCheckFailureReasons() {
        XCTAssertEqual(ConnectionCheck.reason(APIError.unauthorized), "토큰 불일치")
        XCTAssertEqual(ConnectionCheck.reason(APIError.unreachable), "서버 연결 불가 · Tailscale 켜짐 확인 필요")
        XCTAssertEqual(ConnectionCheck.reason(APIError.server(500)), "서버 응답 없음")
    }
}

/// 후보 주소·토큰으로 확인할 때 저장된 설정을 건드리지 않고, 요청은 후보 값으로 나간다.
final class CandidateConnectionCheckTests: XCTestCase {
    private var suite: String!
    private var settings: AppSettings!
    private var session: URLSession!

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: MemoryKeychain())
        settings.serverURL = URL(string: "https://saved/app")!
        try settings.saveToken("savedtoken")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        session = URLSession(configuration: cfg)
        StubURLProtocol.handler = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() { UserDefaults().removePersistentDomain(forName: suite) }

    func testCandidateUsesGivenURLAndTokenWithoutChangingSettings() async throws {
        var seen: [(String, String?)] = []
        StubURLProtocol.handler = { req in
            seen.append((req.url!.absoluteString, req.value(forHTTPHeaderField: "Authorization")))
            return req.url!.path.hasSuffix("conversations") ? (200, Data(#"{"conversations":[]}"#.utf8)) : (200, Data("{}".utf8))
        }
        let api = ConnectionCheck.candidate(serverURL: URL(string: "https://new.example/app")!, token: "newtoken", session: session)
        try await ConnectionCheck.run(api)
        XCTAssertEqual(seen.map(\.0), ["https://new.example/app/health", "https://new.example/app/conversations"])
        XCTAssertEqual(seen.map(\.1), ["Bearer newtoken", "Bearer newtoken"])
        XCTAssertEqual(settings.serverURL.absoluteString, "https://saved/app")
        XCTAssertEqual(settings.token, "savedtoken")
    }

    func testCandidateUnauthorizedThrows() async {
        StubURLProtocol.handler = { req in req.url!.path.hasSuffix("health") ? (200, Data("{}".utf8)) : (401, Data()) }
        let api = ConnectionCheck.candidate(serverURL: URL(string: "https://new.example/app")!, token: "bad", session: session)
        do {
            try await ConnectionCheck.run(api)
            XCTFail("401이면 실패해야 함")
        } catch {
            XCTAssertEqual(error as? APIError, .unauthorized)
        }
    }
}

@MainActor
final class ConnectionEditModelTests: XCTestCase {
    private let current = URL(string: "https://old.example/app")!
    private var checks: [(URL, String)] = []
    private var saves: [(URL, String)] = []
    private var checkError: Error?
    private var saveError: Error?
    /// 있으면 확인이 이 신호를 기다린다(진행 중 흉내).
    private var gate: AsyncStream<Void>?

    override func setUp() {
        checks = []
        saves = []
        checkError = nil
        saveError = nil
        gate = nil
    }

    private func makeModel(token: String = "oldtoken") -> ConnectionEditModel {
        ConnectionEditModel(
            currentURL: current, currentToken: token,
            check: { [unowned self] url, token in
                self.checks.append((url, token))
                if let gate = self.gate { for await _ in gate { break } }
                if let error = self.checkError { throw error }
            },
            save: { [unowned self] url, token in
                if let error = self.saveError { throw error }
                self.saves.append((url, token))
            })
    }

    func testStartsWithCurrentURLAndEmptyToken() {
        let model = makeModel()
        XCTAssertEqual(model.urlText, current.absoluteString)
        XCTAssertEqual(model.tokenText, "")
    }

    func testSuccessSavesAndCloses() async {
        let model = makeModel()
        model.urlText = "https://new.example/app"
        model.tokenText = "newtoken"
        let closed = await model.confirm()
        XCTAssertTrue(closed)
        XCTAssertEqual(checks.map(\.0.absoluteString), ["https://new.example/app"])
        XCTAssertEqual(checks.map(\.1), ["newtoken"])
        XCTAssertEqual(saves.map(\.0.absoluteString), ["https://new.example/app"])
        XCTAssertEqual(saves.map(\.1), ["newtoken"])
        XCTAssertNil(model.failure)
        XCTAssertFalse(model.checking)
    }

    func testEmptyTokenUsesCurrentToken() async {
        let model = makeModel()
        model.urlText = "https://new.example/app"
        model.tokenText = "  \n"
        _ = await model.confirm()
        XCTAssertEqual(checks.map(\.1), ["oldtoken"])
        XCTAssertEqual(saves.map(\.1), ["oldtoken"])
    }

    func testNewTokenIsSanitizedBeforeCheck() async {
        let model = makeModel()
        model.tokenText = " newtoken%\n"
        _ = await model.confirm()
        XCTAssertEqual(checks.map(\.1), ["newtoken"])
    }

    func testFailureAsksAndDoesNotSave() async {
        checkError = APIError.unauthorized
        let model = makeModel()
        model.urlText = "https://new.example/app"
        let closed = await model.confirm()
        XCTAssertFalse(closed)
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(model.failure, "토큰 불일치")
        XCTAssertFalse(model.checking)
    }

    func testFailureThenSaveAnywaySavesCandidate() async {
        checkError = APIError.unreachable
        let model = makeModel()
        model.urlText = "https://new.example/app"
        model.tokenText = "newtoken"
        _ = await model.confirm()
        XCTAssertEqual(model.failure, "서버 연결 불가 · Tailscale 켜짐 확인 필요")
        let closed = model.saveAnyway()
        XCTAssertTrue(closed)
        XCTAssertEqual(saves.map(\.0.absoluteString), ["https://new.example/app"])
        XCTAssertEqual(saves.map(\.1), ["newtoken"])
        XCTAssertNil(model.failure)
    }

    func testFailureThenCancelKeepsEverything() async {
        checkError = APIError.server(500)
        let model = makeModel()
        model.urlText = "https://new.example/app"
        _ = await model.confirm()
        model.dismissFailure()
        XCTAssertNil(model.failure)
        XCTAssertTrue(saves.isEmpty)
        XCTAssertEqual(model.urlText, "https://new.example/app")
        XCTAssertFalse(model.saveAnyway(), "취소 뒤에는 그래도 저장할 후보가 없음")
        XCTAssertTrue(saves.isEmpty)
    }

    func testInvalidURLNeitherChecksNorSaves() async {
        let model = makeModel()
        model.urlText = "ftp://new.example"
        let closed = await model.confirm()
        XCTAssertFalse(closed)
        XCTAssertTrue(checks.isEmpty)
        XCTAssertEqual(model.error, "http:// 또는 https://로 시작하는 주소 필요")
    }

    func testKeychainFailureKeepsSheetOpen() async {
        saveError = KeychainError(status: -1)
        let model = makeModel()
        model.tokenText = "newtoken"
        let closed = await model.confirm()
        XCTAssertFalse(closed)
        XCTAssertEqual(model.error, "토큰 저장 실패")
    }

    func testDoubleTapWhileCheckingChecksOnce() async {
        var cont: AsyncStream<Void>.Continuation!
        gate = AsyncStream { cont = $0 }
        let model = makeModel()
        let first = Task { await model.confirm() }
        while !model.checking { await Task.yield() }
        XCTAssertFalse(model.canConfirm)
        let second = await model.confirm()
        XCTAssertFalse(second)
        cont.yield()
        let firstClosed = await first.value
        XCTAssertTrue(firstClosed)
        XCTAssertEqual(checks.count, 1)
        XCTAssertEqual(saves.count, 1)
        XCTAssertTrue(model.canConfirm)
    }

    func testCancelledCheckDoesNotSave() async {
        var cont: AsyncStream<Void>.Continuation!
        gate = AsyncStream { cont = $0 }
        let model = makeModel()
        let task = Task { await model.confirm() }
        while !model.checking { await Task.yield() }
        task.cancel()
        cont.yield()
        let closed = await task.value
        XCTAssertFalse(closed)
        XCTAssertTrue(saves.isEmpty)
        XCTAssertNil(model.failure)
    }
}

/// 서버 연결 화면의 `연결 확인`: 저장 뒤(reset)에 끝난 오래된 결과는 상태를 덮지 않는다.
@MainActor
final class ServerCheckModelTests: XCTestCase {
    func testOkShowsConnectedAndNilFallsBackToStream() async {
        let model = ServerCheckModel(check: {})
        XCTAssertEqual(model.status(fallback: .offline), .disconnected)
        await model.run()
        XCTAssertEqual(model.status(fallback: .offline), .connected)
        XCTAssertNil(model.failureReason)
    }

    func testUnauthorizedShowsRejectedWithReason() async {
        let model = ServerCheckModel(check: { throw APIError.unauthorized })
        await model.run()
        XCTAssertEqual(model.status(fallback: .connected), .rejected)
        XCTAssertEqual(model.failureReason, "토큰 불일치")
    }

    func testUnreachableShowsDisconnected() async {
        let model = ServerCheckModel(check: { throw APIError.unreachable })
        await model.run()
        XCTAssertEqual(model.status(fallback: .connected), .disconnected)
        XCTAssertEqual(model.failureReason, "서버 연결 불가 · Tailscale 켜짐 확인 필요")
    }

    func testStaleResultAfterResetIsIgnored() async {
        var cont: AsyncStream<Void>.Continuation!
        let gate = AsyncStream<Void> { cont = $0 }
        let model = ServerCheckModel(check: {
            for await _ in gate { break }
            throw APIError.unreachable
        })
        let task = Task { await model.run() }
        while !model.checking { await Task.yield() }
        XCTAssertEqual(model.status(fallback: .connected), .checking)
        model.reset()  // 연결 정보를 저장했다
        cont.yield()
        await task.value
        XCTAssertEqual(model.status(fallback: .connected), .connected, "오래된 실패가 저장 뒤 상태를 덮음")
        XCTAssertNil(model.failureReason)
        XCTAssertFalse(model.checking)
    }
}

/// 터미널 `서버` 칸은 Hermes 호스트로 채우지 않는다(리뷰 I1). 비어 있으면 접속할 때 서버 연결 주소의 호스트를 쓴다.
final class TerminalHostDefaultTests: XCTestCase {
    private var suite: String!
    override func setUp() { suite = "hermes.tests.\(UUID().uuidString)" }
    override func tearDown() { UserDefaults().removePersistentDomain(forName: suite) }

    func testUnsavedHostStaysEmptyAndFallsBackAtConnect() {
        let s = TerminalSettings(defaults: UserDefaults(suiteName: suite)!, serverURL: URL(string: "https://mac.example.test/app")!)
        XCTAssertEqual(s.host, "")
        XCTAssertEqual(s.effectiveHost, "mac.example.test")
        s.user = "me"
        XCTAssertTrue(s.isReadyToConnect)
    }

    func testTypedHostIsKeptAndUsed() {
        let d = UserDefaults(suiteName: suite)!
        let url = URL(string: "https://mac.example.test/app")!
        let s = TerminalSettings(defaults: d, serverURL: url)
        s.host = " other.test "
        XCTAssertEqual(TerminalSettings(defaults: d, serverURL: url).host, " other.test ")
        XCTAssertEqual(s.effectiveHost, "other.test")
        s.host = " \n "
        XCTAssertEqual(s.effectiveHost, "mac.example.test")
    }

    func testAppBasedDefaultFollowsSavedServerURL() {
        let app = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: MemoryKeychain())
        app.serverURL = URL(string: "https://first.test/app")!
        let s = TerminalSettings(defaults: UserDefaults(suiteName: suite)!, app: app)
        XCTAssertEqual(s.effectiveHost, "first.test")
        app.serverURL = URL(string: "https://second.test/app")!
        XCTAssertEqual(s.effectiveHost, "second.test")
        XCTAssertEqual(s.host, "")
    }

    @MainActor
    func testProbeCopiesEffectiveHost() {
        let s = TerminalSettings(defaults: UserDefaults(suiteName: suite)!, serverURL: URL(string: "https://mac.example.test/app")!)
        s.user = "me"
        let probe = RegistrationCheck.probeSettings(from: s)
        XCTAssertEqual(probe.effectiveHost, "mac.example.test")
    }
}

/// 기본 서버 주소는 빌드 설정(Info.plist)에서만 온다. 없으면 주소 없이 시작하고 서버 연결 화면이 입력을 받는다.
final class DefaultServerURLTests: XCTestCase {
    private var suite: String!
    private var defaults: UserDefaults!

    override func setUp() {
        suite = "hermes.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDown() { UserDefaults().removePersistentDomain(forName: suite) }

    func testConfiguredServerURLReadsInfoPlistKey() {
        let key = AppSettings.defaultServerURLInfoKey
        XCTAssertEqual(AppSettings.configuredServerURL([key: "https://my-mac.example.ts.net/app"])?.absoluteString,
                       "https://my-mac.example.ts.net/app")
        XCTAssertNil(AppSettings.configuredServerURL(nil))
        XCTAssertNil(AppSettings.configuredServerURL([:]))
        XCTAssertNil(AppSettings.configuredServerURL([key: ""]), "빌드 설정이 없으면 빈 글")
        XCTAssertNil(AppSettings.configuredServerURL([key: "https:"]), "xcconfig에서 `//` 뒤가 주석으로 잘린 값")
        XCTAssertNil(AppSettings.configuredServerURL([key: "$(HERMES_DEFAULT_SERVER_URL)"]))
    }

    func testNoDefaultStartsWithoutAddress() {
        let settings = AppSettings(defaults: defaults, keychain: MemoryKeychain(), defaultServerURL: nil)
        XCTAssertEqual(settings.serverURL, AppSettings.noServerURL)
        XCTAssertNil(defaults.string(forKey: "serverURL"), "빈 자리는 저장하지 않는다")
        XCTAssertEqual(ServerAddressReveal().text(settings.serverURL), "없음")
        XCTAssertEqual(ServerAddressReveal().accessibilityText(settings.serverURL), "없음")
    }

    @MainActor
    func testNoAddressEditorStartsEmpty() {
        let model = ConnectionEditModel(currentURL: AppSettings.noServerURL, currentToken: "",
                                        check: { _, _ in }, save: { _, _ in })
        XCTAssertEqual(model.urlText, "")
    }

    func testNoAddressRequestFailsAsUnreachable() async {
        let settings = AppSettings(defaults: defaults, keychain: MemoryKeychain(), defaultServerURL: nil)
        do {
            _ = try await APIClient(settings: settings).health()
            XCTFail("주소가 없으면 요청하지 않는다")
        } catch {
            XCTAssertEqual(error as? APIError, .unreachable)
        }
    }

    func testBuildDefaultUsedOnlyWithoutSavedAddress() {
        let fallback = URL(string: "https://my-mac.example.ts.net/app")!
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: MemoryKeychain(), defaultServerURL: fallback).serverURL,
                       fallback)
        defaults.set("https://saved.example/app", forKey: "serverURL")
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: MemoryKeychain(), defaultServerURL: fallback)
            .serverURL.absoluteString, "https://saved.example/app", "저장한 주소가 먼저")
        XCTAssertEqual(AppSettings(defaults: defaults, keychain: MemoryKeychain(), defaultServerURL: nil)
            .serverURL.absoluteString, "https://saved.example/app")
    }
}

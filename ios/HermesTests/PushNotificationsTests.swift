// 구현 목적: 푸시 알림 앱 쪽 검사. payload 딥링크 파싱, 설정 직렬화 키, APNs 환경 선택, cold start 보류 후 적용,
// 토큰 등록·설정 반영 호출, 권한 요청 시점, 배지 수.
import XCTest
@testable import Hermes

@MainActor
final class FakePushCenter: PushCenter {
    var status: PushAuthorization = .notDetermined
    /// requestAuthorization이 돌려줄 사용자 답. 답한 뒤 status가 바뀐다.
    var grants = true
    private(set) var requestCalls = 0
    private(set) var registerCalls = 0
    private(set) var badges: [Int] = []

    func authorization() async -> PushAuthorization { status }
    func requestAuthorization() async -> Bool {
        requestCalls += 1
        status = grants ? .authorized : .denied
        return grants
    }
    func registerForRemoteNotifications() { registerCalls += 1 }
    func setBadgeCount(_ count: Int) async { badges.append(count) }
}

@MainActor
final class PushNotificationsTests: XCTestCase {
    private var suite: String!
    private var settings: AppSettings!
    private var api: FakeAPI!
    private var center: FakePushCenter!
    private var push: PushNotifications!

    override func setUp() async throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        api = FakeAPI()
        center = FakePushCenter()
        push = PushNotifications(center: center, environment: .sandbox)
        push.configure(api: api, settings: settings)
    }

    override func tearDown() async throws {
        UserDefaults().removePersistentDomain(forName: suite)
    }

    // MARK: - payload 파싱

    func testRouteParsesEachId() {
        XCTAssertEqual(PushRoute(userInfo: ["chat_id": "c_1", "kind": "reply"]), .chat("c_1"))
        XCTAssertEqual(PushRoute(userInfo: ["inbox_id": "i_2", "kind": "notice"]), .inbox("i_2"))
        XCTAssertEqual(PushRoute(userInfo: ["job_id": "j_3"]), .job("j_3"))
    }

    func testRoutePrefersInboxItemThenChatThenJob() {
        XCTAssertEqual(PushRoute(userInfo: ["inbox_id": "i_1", "job_id": "j_1", "kind": "cron"]), .inbox("i_1"))
        XCTAssertEqual(PushRoute(userInfo: ["chat_id": "c_1", "job_id": "j_1"]), .chat("c_1"))
    }

    func testRouteIgnoresUnknownEmptyAndNonStringValues() {
        XCTAssertNil(PushRoute(userInfo: [:]))
        XCTAssertNil(PushRoute(userInfo: ["aps": ["badge": 3], "kind": "reply", "thread_id": "x"]))
        XCTAssertNil(PushRoute(userInfo: ["chat_id": "  ", "inbox_id": 42]))
        XCTAssertEqual(PushRoute(userInfo: ["chat_id": "", "job_id": "j_9"]), .job("j_9"))
    }

    func testRouteAppliesToNavigation() {
        let nav = AppNavigation(tab: .home)
        PushRoute.chat("c_1").apply(to: nav)
        XCTAssertEqual(nav.tab, .chat)
        XCTAssertEqual(nav.chatPath.last?.chatId, "c_1")
        PushRoute.inbox("i_1").apply(to: nav)
        XCTAssertEqual(nav.tab, .inbox)
        XCTAssertEqual(nav.inboxPath, [.item("i_1")])
        PushRoute.job("j_1").apply(to: nav)
        XCTAssertEqual(nav.tab, .jobs)
        XCTAssertEqual(nav.jobsPath.count, 1)
    }

    // MARK: - cold start

    func testRouteBeforeAttachIsHeldThenApplied() {
        push.open(.inbox("i_7"))
        XCTAssertEqual(push.pendingRoute, .inbox("i_7"))
        let nav = AppNavigation(tab: .home)
        push.attach(nav)
        XCTAssertNil(push.pendingRoute)
        XCTAssertEqual(nav.tab, .inbox)
        XCTAssertEqual(nav.inboxPath, [.item("i_7")])
    }

    func testRouteAfterAttachAppliesImmediately() {
        let nav = AppNavigation(tab: .home)
        push.attach(nav)
        XCTAssertEqual(nav.tab, .home)
        push.open(.chat("c_2"))
        XCTAssertNil(push.pendingRoute)
        XCTAssertEqual(nav.tab, .chat)
    }

    // MARK: - 설정 직렬화

    func testSettingsEncodeWithServerKeys() throws {
        let value = PushSettings(replies: false, inbox: true, jobs: .failures, preview: false, badge: true)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? [String: Any])
        XCTAssertEqual(Set(json.keys), ["replies", "inbox", "jobs", "preview", "badge"])
        XCTAssertEqual(json["jobs"] as? String, "failures")
        XCTAssertEqual(json["replies"] as? Bool, false)
        let body = value.body
        XCTAssertEqual(Set(body.keys), Set(json.keys))
        XCTAssertEqual(body["jobs"] as? String, "failures")
        XCTAssertEqual(body["preview"] as? Bool, false)
    }

    func testSettingsDecodeMissingAndUnknownAsDefaults() throws {
        let decoded = try JSONDecoder().decode(PushSettings.self, from: Data(#"{"inbox":false,"jobs":"weekly","extra":1}"#.utf8))
        XCTAssertEqual(decoded, PushSettings(replies: true, inbox: false, jobs: .all, preview: true, badge: true))
        XCTAssertEqual(PushSettings.default, PushSettings(replies: true, inbox: true, jobs: .all, preview: true, badge: true))
    }

    func testAppSettingsPersistPushSettings() {
        settings.pushSettings = PushSettings(jobs: .off, badge: false)
        let reread = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        XCTAssertEqual(reread.pushSettings, PushSettings(jobs: .off, badge: false))
    }

    // MARK: - 환경

    /// embedded.mobileprovision 흉내: CMS 바이너리 사이에 plist가 들어 있다.
    private func profile(aps: String?) -> Data {
        let entitlements = aps.map { "<key>aps-environment</key><string>\($0)</string>" } ?? ""
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict><key>Name</key><string>iOS Team Provisioning Profile</string>
        <key>Entitlements</key><dict><key>application-identifier</key><string>T.com.bansakdo.hermes</string>\(entitlements)</dict>
        </dict></plist>
        """
        return Data([0x30, 0x82, 0x1f, 0x00, 0x06, 0x09, 0xff]) + Data(xml.utf8) + Data([0xa0, 0x82, 0x00, 0x3c, 0x00])
    }

    func testEnvironmentFromProvisioningProfile() {
        XCTAssertEqual(PushEnvironment.fromProvisioningProfile(profile(aps: "development")), .sandbox)
        XCTAssertEqual(PushEnvironment.fromProvisioningProfile(profile(aps: "production")), .production)
        XCTAssertEqual(PushEnvironment.fromProvisioningProfile(nil), .production, "프로필 없음 = App Store·TestFlight")
        XCTAssertEqual(PushEnvironment.fromProvisioningProfile(profile(aps: nil)), .sandbox, "값 없음 = 개발용 프로필로 본다")
        XCTAssertEqual(PushEnvironment.fromProvisioningProfile(Data([0x00, 0x01, 0x02])), .sandbox, "plist 없음")
        XCTAssertEqual(PushEnvironment.current, .sandbox, "시뮬레이터")
        XCTAssertEqual(PushEnvironment.sandbox.rawValue, "sandbox")
        XCTAssertEqual(PushEnvironment.production.rawValue, "production")
    }

    // MARK: - 등록·설정 반영

    func testDeviceTokenIsHexAndRegisteredOncePerServer() async {
        await push.didRegister(deviceToken: Data([0x00, 0xab, 0x10, 0xff]))
        XCTAssertEqual(push.deviceToken, "00ab10ff")
        XCTAssertEqual(api.registerDeviceCalls.count, 1)
        XCTAssertEqual(api.registerDeviceCalls.first?.token, "00ab10ff")
        XCTAssertEqual(api.registerDeviceCalls.first?.environment, "sandbox")
        XCTAssertEqual(api.registerDeviceCalls.first?.settings, .default)

        await push.didRegister(deviceToken: Data([0x00, 0xab, 0x10, 0xff]))
        XCTAssertEqual(api.registerDeviceCalls.count, 1, "같은 토큰·서버는 다시 보내지 않는다")

        settings.serverURL = URL(string: "https://other.example/app")!
        await push.didRegister(deviceToken: Data([0x00, 0xab, 0x10, 0xff]))
        XCTAssertEqual(api.registerDeviceCalls.count, 2, "서버가 바뀌면 다시 등록")
    }

    func testServerChangeRegistersAgainAndDeletesFromOldServer() async throws {
        var made: [(URL, String, FakeAPI)] = []
        push.configure(api: api, settings: settings, makeAPI: { url, token in
            let old = FakeAPI()
            made.append((url, token, old))
            return old
        })
        settings.serverURL = URL(string: "https://old.example/app")!
        try settings.saveToken("old-token")
        await push.didRegister(deviceToken: Data([0x0c]))
        XCTAssertEqual(api.registerDeviceCalls.count, 1)

        await push.serverChanged()
        XCTAssertEqual(api.registerDeviceCalls.count, 1, "바뀐 게 없으면 다시 보내지 않는다")
        XCTAssertTrue(made.isEmpty)

        settings.serverURL = URL(string: "https://new.example/app")!
        await push.serverChanged()
        XCTAssertEqual(api.registerDeviceCalls.count, 2, "새 서버에 바로 등록")
        XCTAssertEqual(made.count, 1)
        XCTAssertEqual(made.first?.0, URL(string: "https://old.example/app")!)
        XCTAssertEqual(made.first?.1, "old-token")
        XCTAssertEqual(made.first?.2.deleteDeviceCalls, ["0c"])

        try settings.saveToken("new-token")
        await push.serverChanged()
        XCTAssertEqual(api.registerDeviceCalls.count, 3, "앱 토큰만 바뀌어도 다시 등록")
        XCTAssertEqual(made.count, 1, "같은 서버에서는 지우지 않는다")
    }

    func testServerChangeWithoutTokenDoesNothing() async {
        await push.serverChanged()
        XCTAssertTrue(api.registerDeviceCalls.isEmpty)
    }

    func testFailedRegistrationRetriesNextTime() async {
        api.registerDeviceError = .unreachable
        await push.didRegister(deviceToken: Data([1]))
        api.registerDeviceError = nil
        await push.didRegister(deviceToken: Data([1]))
        XCTAssertEqual(api.registerDeviceCalls.count, 2)
    }

    func testSettingsChangeSavesAndSendsToServer() async {
        await push.didRegister(deviceToken: Data([0x0a]))
        let new = PushSettings(replies: false, jobs: .failures)
        await push.update(new)
        XCTAssertEqual(settings.pushSettings, new)
        XCTAssertEqual(api.updateDeviceSettingsCalls.count, 1)
        XCTAssertEqual(api.updateDeviceSettingsCalls.first?.token, "0a")
        XCTAssertEqual(api.updateDeviceSettingsCalls.first?.settings, new)

        await push.update(new)
        XCTAssertEqual(api.updateDeviceSettingsCalls.count, 1, "같은 값이면 보내지 않는다")
    }

    func testSettingsChangeWithoutTokenOnlySaves() async {
        await push.update(PushSettings(inbox: false))
        XCTAssertEqual(settings.pushSettings.inbox, false)
        XCTAssertTrue(api.updateDeviceSettingsCalls.isEmpty)
    }

    func testUnknownDeviceOnSettingsChangeRegistersAgain() async {
        await push.didRegister(deviceToken: Data([0x0b]))
        api.updateDeviceSettingsError = .notFound
        let new = PushSettings(preview: false)
        await push.update(new)
        XCTAssertEqual(api.registerDeviceCalls.count, 2)
        XCTAssertEqual(api.registerDeviceCalls.last?.settings, new)
    }

    // MARK: - 권한

    func testRequestAsksOnlyWhenNotDeterminedAndRegistersWhenGranted() async {
        await push.requestAuthorizationIfNeeded()
        XCTAssertEqual(center.requestCalls, 1)
        XCTAssertEqual(push.authorization, .authorized)
        XCTAssertEqual(center.registerCalls, 1)

        await push.requestAuthorizationIfNeeded()
        XCTAssertEqual(center.requestCalls, 1, "이미 정했으면 다시 묻지 않는다")
    }

    func testDeniedRequestDoesNotRegister() async {
        center.grants = false
        await push.requestAuthorizationIfNeeded()
        XCTAssertEqual(push.authorization, .denied)
        XCTAssertEqual(center.registerCalls, 0)
    }

    func testRefreshRegistersOnlyWhenAuthorized() async {
        center.status = .denied
        await push.refreshAuthorization()
        XCTAssertEqual(center.registerCalls, 0)
        center.status = .authorized
        await push.refreshAuthorization()
        XCTAssertEqual(push.authorization, .authorized)
        XCTAssertEqual(center.registerCalls, 1)
        XCTAssertEqual(center.requestCalls, 0, "활성화 때는 묻지 않는다")
    }

    func testPermissionRequestWaitsUntilCallEnds() async {
        var inCall = true
        push.permissionBlocked = { inCall }
        await push.messageSent()
        XCTAssertEqual(center.requestCalls, 0, "통화 중에는 묻지 않는다")
        XCTAssertTrue(push.permissionDeferred)
        await push.permissionUnblocked()
        XCTAssertEqual(center.requestCalls, 0, "아직 통화 중")
        inCall = false
        await push.permissionUnblocked()
        XCTAssertEqual(center.requestCalls, 1)
        XCTAssertFalse(push.permissionDeferred)
        await push.permissionUnblocked()
        XCTAssertEqual(center.requestCalls, 1)
    }

    func testMessageSentAsksWhenNotBlocked() async {
        await push.messageSent()
        XCTAssertEqual(center.requestCalls, 1)
        XCTAssertFalse(push.permissionDeferred)
    }

    func testRapidChangesSendOnlyLatestSettings() async throws {
        push = PushNotifications(center: center, environment: .sandbox, settingsDelay: .milliseconds(50))
        push.configure(api: api, settings: settings)
        await push.didRegister(deviceToken: Data([0x0d]))
        push.change(PushSettings(replies: false))
        push.change(PushSettings(replies: false, inbox: false))
        push.change(PushSettings(replies: false, inbox: false, jobs: .off))
        for _ in 0..<100 where api.updateDeviceSettingsCalls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(api.updateDeviceSettingsCalls.count, 1)
        XCTAssertEqual(api.updateDeviceSettingsCalls.first?.settings, PushSettings(replies: false, inbox: false, jobs: .off))
    }

    func testSendingRequestIsCancelledByNewerChange() async throws {
        push = PushNotifications(center: center, environment: .sandbox, settingsDelay: .zero)
        push.configure(api: api, settings: settings)
        await push.didRegister(deviceToken: Data([0x0e]))
        // 첫 요청은 취소될 때까지 붙잡는다.
        api.updateDeviceSettingsGate = { try await Task.sleep(for: .seconds(5)) }
        push.change(PushSettings(preview: false))
        for _ in 0..<100 where api.updateDeviceSettingsCalls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(api.updateDeviceSettingsCalls.count, 1)
        api.updateDeviceSettingsGate = nil
        push.change(PushSettings(preview: false, badge: false))
        for _ in 0..<100 where api.updateDeviceSettingsCalls.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(api.updateDeviceSettingsCalls.last?.settings, PushSettings(preview: false, badge: false))
        XCTAssertEqual(api.registerDeviceCalls.count, 1, "취소는 실패로 보지 않는다")
    }

    func testFirstSentMessageTriggersCallback() async {
        let store = ChatStore(api: api)
        var sent = 0
        store.onMessageSent = { sent += 1 }
        _ = await store.send(text: "안녕", in: nil, route: false)
        XCTAssertEqual(sent, 1)
        api.sendError = .unreachable
        _ = await store.send(text: "다시", in: nil, route: false)
        XCTAssertEqual(sent, 1, "실패한 보내기는 부르지 않는다")
    }

    // MARK: - 배지

    func testBadgeFollowsUnreadAndSetting() async {
        XCTAssertEqual(PushNotifications.badgeCount(unread: 4, settings: .default), 4)
        XCTAssertEqual(PushNotifications.badgeCount(unread: -1, settings: .default), 0)
        XCTAssertEqual(PushNotifications.badgeCount(unread: 4, settings: PushSettings(badge: false)), 0)

        await push.updateBadge(unread: 3)
        await push.update(PushSettings(badge: false))
        await push.update(PushSettings(badge: true))
        XCTAssertEqual(center.badges, [3, 0, 3])
    }

    func testForegroundNotificationsShowNoBanner() {
        XCTAssertEqual(PushNotifications.foregroundOptions, [])
    }
}

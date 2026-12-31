// 구현 목적: 푸시 알림의 앱 쪽. 알림 권한, 기기 토큰 서버 등록(POST /devices), 알림 설정 서버 반영(PUT /devices/{token}/settings),
// 알림 탭 딥링크(꺼져 있던 앱도 화면이 준비되면 적용), 앱 아이콘 배지(안 읽은 편지함 수, 배지 끔이면 0).
// 서버 주소·토큰을 바꾸면 새 서버에 다시 등록하고 예전 서버에서 지운다(DELETE /devices/{token}). APNs 환경은 설치된 프로필로 정한다.
// 디자인 패턴: 시스템 호출(UNUserNotificationCenter·UIApplication)은 PushCenter로 감싸 테스트에서 바꾼다.
// 앱 대리자와 앱 화면이 같은 인스턴스(shared)를 쓴다: 대리자는 앱 구조체보다 먼저 알림을 받을 수 있다.
import Foundation
import Observation
import UIKit
import UserNotifications

/// 알림을 눌렀을 때 갈 곳. payload 사용자 키(chat_id·inbox_id·job_id)에서 읽는다.
enum PushRoute: Equatable, Sendable {
    case chat(String)
    case inbox(String)
    case job(String)
    /// 단체방(kind `room`): 그 방을 열고, 카드가 있으면 그 카드로 간다.
    case room(id: String, cardId: String?)

    /// 단체방 알림은 kind로 먼저 가른다. 그 밖에는 편지함 항목 > 대화 > 작업 순으로 고른다(작업 결과 알림은 inbox_id와 job_id를 함께 실어 결과 항목을 연다).
    /// 문자열이 아니거나 비어 있는 값은 없는 것으로 본다. 아무것도 없으면 nil(앱만 연다).
    init?(userInfo: [AnyHashable: Any]) {
        func id(_ key: String) -> String? {
            guard let raw = userInfo[key] as? String else { return nil }
            let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }
        if id("kind") == "room", let value = id("room_id") {
            self = .room(id: value, cardId: id("card_id"))
        } else if let value = id("inbox_id") {
            self = .inbox(value)
        } else if let value = id("chat_id") {
            self = .chat(value)
        } else if let value = id("job_id") {
            self = .job(value)
        } else {
            return nil
        }
    }

    @MainActor func apply(to navigation: AppNavigation) {
        switch self {
        case .chat(let id): navigation.openChat(id)
        case .inbox(let id): navigation.openInboxItem(id)
        case .job(let id): navigation.openJob(id)
        case .room(let id, let cardId): navigation.openRoom(id, cardId: cardId)
        }
    }
}

/// 받을 알림 설정. 서버 기기 설정과 같은 키(replies·inbox·jobs·preview·badge)로 저장·전송한다.
struct PushSettings: Codable, Equatable, Sendable {
    enum Jobs: String, Codable, CaseIterable, Sendable {
        case all, failures, off
    }

    var replies = true
    var inbox = true
    var jobs: Jobs = .all
    var preview = true
    var badge = true

    static let `default` = PushSettings()

    init(replies: Bool = true, inbox: Bool = true, jobs: Jobs = .all, preview: Bool = true, badge: Bool = true) {
        self.replies = replies
        self.inbox = inbox
        self.jobs = jobs
        self.preview = preview
        self.badge = badge
    }

    private enum CodingKeys: String, CodingKey { case replies, inbox, jobs, preview, badge }

    /// 빠진 키·모르는 값은 기본값(모두 켬, 작업 결과 모두)으로 읽는다.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        replies = (try? c.decodeIfPresent(Bool.self, forKey: .replies)) ?? true
        inbox = (try? c.decodeIfPresent(Bool.self, forKey: .inbox)) ?? true
        jobs = ((try? c.decodeIfPresent(String.self, forKey: .jobs)) ?? nil).flatMap(Jobs.init(rawValue:)) ?? .all
        preview = (try? c.decodeIfPresent(Bool.self, forKey: .preview)) ?? true
        badge = (try? c.decodeIfPresent(Bool.self, forKey: .badge)) ?? true
    }

    /// 서버 요청 본문(POST /devices의 settings, PUT /devices/{token}/settings).
    var body: [String: Any] {
        ["replies": replies, "inbox": inbox, "jobs": jobs.rawValue, "preview": preview, "badge": badge]
    }
}

/// 기기 토큰이 속한 APNs 환경. 서버가 sandbox 토큰을 production 호스트로 보내면 BadDeviceToken이 나므로 함께 보낸다.
/// 빌드 구성이 아니라 실제 서명으로 정한다: entitlements는 모든 구성에서 development이고(재서명 설치는 Release도 개발용 프로필),
/// App Store·TestFlight 내보내기 때 배포 프로필로 다시 서명되며 production이 된다.
enum PushEnvironment: String, Sendable {
    case sandbox, production

    /// 번들의 embedded.mobileprovision(CMS로 감싼 plist)에서 Entitlements.aps-environment를 읽는다.
    /// 파일이 없으면 App Store·TestFlight 설치라 production. 파일은 있는데 값을 못 읽으면 개발용 프로필로 보고 sandbox.
    static func fromProvisioningProfile(_ data: Data?) -> PushEnvironment {
        guard let data else { return .production }
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data.subdata(in: start.lowerBound..<end.upperBound),
                                                                       format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let aps = entitlements["aps-environment"] as? String else { return .sandbox }
        return aps == "production" ? .production : .sandbox
    }

    /// 시뮬레이터는 sandbox. 기기는 설치된 프로필로.
    static let current: PushEnvironment = {
        #if targetEnvironment(simulator)
        return .sandbox
        #else
        let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision")
        return fromProvisioningProfile(url.flatMap { try? Data(contentsOf: $0) })
        #endif
    }()
}

enum PushAuthorization: Equatable, Sendable {
    /// 아직 묻지 않았다(시스템 값을 읽기 전 포함).
    case unknown, notDetermined, denied, authorized
}

/// 알림 권한·원격 등록·배지 시스템 호출.
@MainActor protocol PushCenter: AnyObject {
    func authorization() async -> PushAuthorization
    func requestAuthorization() async -> Bool
    func registerForRemoteNotifications()
    func setBadgeCount(_ count: Int) async
}

@MainActor final class SystemPushCenter: PushCenter {
    func authorization() async -> PushAuthorization {
        switch await UNUserNotificationCenter.current().notificationSettings().authorizationStatus {
        case .notDetermined: .notDetermined
        case .denied: .denied
        default: .authorized   // authorized·provisional·ephemeral
        }
    }

    func requestAuthorization() async -> Bool {
        (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge])) ?? false
    }

    func registerForRemoteNotifications() {
        UIApplication.shared.registerForRemoteNotifications()
    }

    func setBadgeCount(_ count: Int) async {
        try? await UNUserNotificationCenter.current().setBadgeCount(count)
    }
}

@Observable @MainActor
final class PushNotifications {
    static let shared = PushNotifications(center: SystemPushCenter())

    /// 앱이 앞에 있을 때 온 알림의 표시: 편지함·작업 목록이 실시간으로 바뀌므로 배너 없이 넘긴다.
    nonisolated static let foregroundOptions: UNNotificationPresentationOptions = []

    private(set) var authorization: PushAuthorization = .unknown
    /// 시스템이 준 기기 토큰(hex). 서명·권한이 없는 빌드에서는 nil로 남는다.
    private(set) var deviceToken: String?
    /// 화면이 준비되기 전에 누른 알림(cold start). attach 때 적용한다.
    @ObservationIgnored private(set) var pendingRoute: PushRoute?

    let environment: PushEnvironment
    @ObservationIgnored private let center: PushCenter
    /// 설정 변경을 묶는 시간: 이 안에 다시 바꾸면 마지막 값만 보낸다.
    @ObservationIgnored private let settingsDelay: Duration
    @ObservationIgnored private var api: HermesAPI?
    @ObservationIgnored private var appSettings: AppSettings?
    /// 예전 서버에서 기기를 지울 때 쓸 API(주소·토큰 고정).
    @ObservationIgnored private var makeAPI: ((URL, String) -> HermesAPI)?
    @ObservationIgnored private weak var navigation: AppNavigation?
    /// 마지막으로 등록에 성공한 토큰·서버 주소·앱 토큰. 같으면 다시 보내지 않는다(앱을 다시 켜면 비어 있어 한 번 보낸다).
    @ObservationIgnored private var registeredKey: String?
    /// 마지막으로 등록에 성공한 서버(주소·앱 토큰). 서버를 바꾸면 여기서 기기를 지운다.
    @ObservationIgnored private var registeredServer: (url: URL, token: String)?
    @ObservationIgnored private var settingsTask: Task<Void, Never>?
    @ObservationIgnored private var unread = 0
    /// 통화처럼 권한 창을 띄우면 안 되는 동안 true. 앱이 연결한다.
    @ObservationIgnored var permissionBlocked: @MainActor () -> Bool = { false }
    /// 막혀 있어 미룬 권한 요청이 있는지.
    @ObservationIgnored private(set) var permissionDeferred = false

    init(center: PushCenter, environment: PushEnvironment = .current, settingsDelay: Duration = .milliseconds(300)) {
        self.center = center
        self.environment = environment
        self.settingsDelay = settingsDelay
    }

    /// 지금 설정(AppSettings에 저장). 연결 전에는 기본값.
    var settings: PushSettings { appSettings?.pushSettings ?? .default }

    func configure(api: HermesAPI, settings: AppSettings, makeAPI: ((URL, String) -> HermesAPI)? = nil) {
        self.api = api
        self.appSettings = settings
        self.makeAPI = makeAPI
    }

    // MARK: - 딥링크

    /// 알림을 눌렀다. 화면이 준비됐으면 바로 열고, 아니면 attach까지 보류한다.
    func open(_ route: PushRoute) {
        if let navigation {
            route.apply(to: navigation)
        } else {
            pendingRoute = route
        }
    }

    /// 앱 화면이 준비됐다. 보류한 알림이 있으면 연다.
    func attach(_ navigation: AppNavigation) {
        self.navigation = navigation
        if let route = pendingRoute {
            pendingRoute = nil
            route.apply(to: navigation)
        }
    }

    // MARK: - 권한·등록

    /// 시스템 권한을 다시 읽는다(앱이 앞으로 올 때, 설정 화면). 허용돼 있으면 원격 등록을 다시 한다(토큰은 바뀔 수 있다).
    func refreshAuthorization() async {
        authorization = await center.authorization()
        if authorization == .authorized { center.registerForRemoteNotifications() }
    }

    /// 아직 묻지 않았으면 권한을 묻는다(설정 › 알림을 처음 열 때). 이미 정해졌으면 상태만 읽는다.
    func requestAuthorizationIfNeeded() async {
        authorization = await center.authorization()
        guard authorization == .notDetermined else { return }   // 허용이면 활성화 때 이미 등록했다
        _ = await center.requestAuthorization()
        await refreshAuthorization()
    }

    /// 메시지를 보낸 뒤: 통화 중이면 권한 창을 통화가 끝날 때까지 미룬다.
    func messageSent() async {
        if permissionBlocked() {
            permissionDeferred = true
            return
        }
        await requestAuthorizationIfNeeded()
    }

    /// 권한 창을 막던 것(통화)이 끝났다: 미룬 요청이 있으면 지금 묻는다.
    func permissionUnblocked() async {
        guard permissionDeferred, !permissionBlocked() else { return }
        permissionDeferred = false
        await requestAuthorizationIfNeeded()
    }

    /// 시스템이 기기 토큰을 줬다: 서버에 등록한다.
    func didRegister(deviceToken data: Data) async {
        deviceToken = Self.hex(data)
        await registerDevice()
    }

    /// 토큰과 지금 설정을 서버에 등록한다(POST는 덮어쓰기). 실패하면 다음 활성화 때 다시 보낸다.
    func registerDevice() async {
        guard let api, let token = deviceToken, let appSettings else { return }
        let server = (url: appSettings.serverURL, token: appSettings.token)
        let key = [token, server.url.absoluteString, server.token].joined(separator: "\n")
        guard key != registeredKey else { return }
        do {
            try await api.registerDevice(token: token, environment: environment.rawValue, settings: settings)
            registeredKey = key
            registeredServer = server
        } catch {}
    }

    /// 서버 주소나 앱 토큰을 바꿨다: 새 서버에 바로 등록하고, 주소가 바뀌었으면 예전 서버에서 기기를 지운다(실패는 무시).
    func serverChanged() async {
        guard let appSettings, let token = deviceToken else { return }
        let old = registeredServer
        await registerDevice()
        guard let old, old.url != appSettings.serverURL, let makeAPI else { return }
        // 새 서버 등록이 실패해 아직 예전 서버가 남아 있으면 비운다(지운 서버를 다음에 또 지우지 않게).
        if registeredServer?.url == old.url { registeredServer = nil }
        try? await makeAPI(old.url, old.token).deleteDevice(token: token)
    }

    // MARK: - 설정

    /// 설정을 저장하고 서버에 바로 반영한다. 서버가 기기를 모르면(404) 새로 등록한다. 실패하면 저장한 값은 그대로 두고
    /// 다음 등록(POST)이 설정을 함께 보낸다.
    func update(_ new: PushSettings) async {
        guard save(new) else { return }
        settingsTask?.cancel()
        await applyBadge()
        await sendSettings()
    }

    /// 화면용(토글·선택): 값을 바로 저장해 컨트롤이 되돌아가지 않게 하고, 서버 반영은 잠깐 묶었다가 마지막 값만 보낸다
    /// (보내는 중이던 앞 요청은 취소한다).
    func change(_ new: PushSettings) {
        guard save(new) else { return }
        settingsTask?.cancel()
        settingsTask = Task { [settingsDelay] in
            await applyBadge()
            try? await Task.sleep(for: settingsDelay)
            guard !Task.isCancelled else { return }
            await sendSettings()
        }
    }

    private func save(_ new: PushSettings) -> Bool {
        guard let appSettings, new != appSettings.pushSettings else { return false }
        appSettings.pushSettings = new
        return true
    }

    /// 보내기 직전의 현재 설정을 보낸다.
    private func sendSettings() async {
        guard let api, let token = deviceToken else { return }
        do {
            try await api.updateDeviceSettings(token: token, settings: settings)
        } catch is CancellationError {
            // 더 새 값이 뒤따른다.
        } catch APIError.notFound {
            registeredKey = nil
            await registerDevice()
        } catch {
            registeredKey = nil
        }
    }

    // MARK: - 배지

    /// 안 읽은 편지함 수가 바뀌었거나 앱이 앞으로 왔다.
    func updateBadge(unread: Int) async {
        self.unread = unread
        await applyBadge()
    }

    private func applyBadge() async {
        await center.setBadgeCount(Self.badgeCount(unread: unread, settings: settings))
    }

    static func badgeCount(unread: Int, settings: PushSettings) -> Int {
        settings.badge ? max(0, unread) : 0
    }

    static func hex(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }
}

// 구현 목적: 설정 › 알림의 판정(권한 꺼짐 안내, 작업 결과 문구)과 화면 변경이 저장·서버 반영으로 이어지는지 검사.
import XCTest
@testable import Hermes

@MainActor
final class NotificationSettingsTests: XCTestCase {
    func testPermissionWarningOnlyWhenDenied() {
        XCTAssertTrue(NotificationSettingsPresentation.showsPermissionWarning(.denied))
        XCTAssertFalse(NotificationSettingsPresentation.showsPermissionWarning(.authorized))
        XCTAssertFalse(NotificationSettingsPresentation.showsPermissionWarning(.notDetermined))
        XCTAssertFalse(NotificationSettingsPresentation.showsPermissionWarning(.unknown))
    }

    func testJobsText() {
        XCTAssertEqual(PushSettings.Jobs.allCases.map(NotificationSettingsPresentation.jobsText), ["모두", "실패만", "끔"])
    }

    func testChangeSavesImmediatelyAndSendsToServer() async throws {
        let suite = "hermes.tests.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: Keychain(service: suite))
        let api = FakeAPI()
        let center = FakePushCenter()
        let push = PushNotifications(center: center, environment: .sandbox, settingsDelay: .zero)
        push.configure(api: api, settings: settings)
        await push.didRegister(deviceToken: Data([0xbe, 0xef]))

        var next = push.settings
        next.jobs = .failures
        push.change(next)
        XCTAssertEqual(settings.pushSettings.jobs, .failures, "컨트롤이 되돌아가지 않게 바로 저장")

        for _ in 0..<50 where api.updateDeviceSettingsCalls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(api.updateDeviceSettingsCalls.count, 1)
        XCTAssertEqual(api.updateDeviceSettingsCalls.first?.token, "beef")
        XCTAssertEqual(api.updateDeviceSettingsCalls.first?.settings.jobs, .failures)
    }

    func testRequestAndDenialShowsWarning() async {
        let push = PushNotifications(center: {
            let c = FakePushCenter()
            c.grants = false
            return c
        }(), environment: .sandbox)
        XCTAssertFalse(NotificationSettingsPresentation.showsPermissionWarning(push.authorization))
        await push.requestAuthorizationIfNeeded()
        XCTAssertTrue(NotificationSettingsPresentation.showsPermissionWarning(push.authorization))
    }
}

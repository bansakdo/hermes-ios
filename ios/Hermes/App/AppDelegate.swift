// 구현 목적: 앱 대리자. 화면 방향 허용(OrientationPolicy)과 푸시 알림(기기 토큰, 알림 탭, 포그라운드 표시)을 받는다.
// 알림 대리자는 실행이 끝나기 전(didFinishLaunching)에 붙여야 꺼져 있던 앱을 알림으로 열었을 때(cold start)도 탭을 받는다.
// 받은 것은 모두 PushNotifications.shared로 넘긴다(앱 화면이 아직 없으면 거기서 보류했다가 적용한다).
import SwiftUI
import UIKit
import UserNotifications

final class AppDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        OrientationPolicy.mask(isPad: UIDevice.current.userInterfaceIdiom == .pad, windowSize: window?.bounds.size)
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Task { @MainActor in await PushNotifications.shared.didRegister(deviceToken: deviceToken) }
    }

    /// 서명·권한이 없는 빌드(시뮬레이터 서명 없음 등)에서는 토큰을 받지 못한다. 알림만 오지 않을 뿐 앱은 그대로 쓴다.
    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {}

    /// 앱이 앞에 있을 때 온 알림: 목록이 실시간으로 바뀌므로 배너·소리 없이 넘긴다(대화 답장은 서버가 아예 보내지 않는다).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        PushNotifications.foregroundOptions
    }

    /// 알림을 눌렀다: payload의 chat_id·inbox_id·job_id로 그 화면을 연다.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        guard let route = PushRoute(userInfo: response.notification.request.content.userInfo) else { return }
        await PushNotifications.shared.open(route)
    }
}

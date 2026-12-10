// 구현 목적: 화면 방향 허용을 창 크기로 정한다. 아이패드는 네 방향, 아이폰은 세로만이고 Duo 안쪽 화면(창의 짧은 변 600pt 이상)일 때만
// 가로를 허용한다. Info.plist의 아이폰 목록은 세로만이라(가로로 들고 실행해도 실행 화면이 세로) 가로는 앱 대리자가 창마다 답해 연다
// (대리자가 답하면 Info.plist 목록 대신 그 값을 쓴다: 아이폰 17에서 대리자만 바꿔 가로로 도는 것 확인).
// 창 크기가 바뀌면(접기·펼치기) 다시 묻게 한다(refreshAll): 바깥 화면이 되면 세로로 돌아간다.
import SwiftUI
import UIKit

enum OrientationPolicy {
    /// 창에 허용할 방향(순수 계산, 단위 테스트). 창을 모르면(시작 직후) 아이폰은 세로.
    static func mask(isPad: Bool, windowSize: CGSize?) -> UIInterfaceOrientationMask {
        if isPad { return .all }
        guard let windowSize, ChatLayoutMode.isDuoInnerScreen(windowSize) else { return .portrait }
        return [.portrait, .landscapeLeft, .landscapeRight]
    }

    /// 모든 창에 허용 방향을 다시 묻게 한다(창 크기가 바뀐 뒤).
    @MainActor static func refreshAll() {
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows { window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations() }
        }
    }
}

// 구현 목적: 기능을 한곳에서 켜고 끈다. 끈 기능은 화면에 버튼이 생기지 않는다.
import Foundation

enum FeatureFlags {
    /// 음성 통화(Hermes와 손을 쓰지 않는 음성 대화). M14부터 모든 빌드에서 켠다.
    /// 켜져 있으면 빈 입력창의 오른쪽 원(글이 있을 때 보내기 자리)이 음성 통화 버튼이 된다. 끄려면 여기만 false로.
    static let voiceCall = true
}

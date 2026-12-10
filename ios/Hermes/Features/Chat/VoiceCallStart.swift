// 구현 목적: 입력창의 음성 통화 버튼이 통화를 여는 쪽에 넘기는 값. 통화 화면(VoiceCallController)이 이 값으로 통화를 시작한다.
import Foundation

struct VoiceCallStart: Equatable {
    /// 통화할 대화. nil이면 새 대화(첫 말을 보낼 때 대화가 생긴다).
    let chatId: String?
    /// 새 대화에서 고른 프로필(nil = 자동, "default" = 기본). 기존 대화는 그 대화의 프로필을 쓰므로 nil.
    let profile: String?
    /// 통화를 연 화면. 새 대화 화면은 첫 말이 대화를 만들면 그 대화로 바뀐다(그 화면만).
    var origin: UUID? = nil
}

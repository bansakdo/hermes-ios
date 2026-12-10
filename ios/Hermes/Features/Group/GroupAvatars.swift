// 구현 목적: 그룹 대화의 겹친 아바타(채팅 목록 행·그룹 정보 머리). 진행자와 첫 멤버를 대각선으로 겹쳐 둘 이상임을 보인다.
import SwiftUI

struct GroupAvatarStack: View {
    let facilitator: String
    let members: [String]
    var size: CGFloat = 36

    var body: some View {
        let small = size * 0.7
        ZStack {
            ProfileAvatarView(name: members.first, size: small)
                .overlay(Circle().strokeBorder(Theme.bg, lineWidth: 2))
                .offset(x: size * 0.15, y: size * 0.15)
            ProfileAvatarView(name: facilitator, size: small)
                .overlay(Circle().strokeBorder(Theme.bg, lineWidth: 2))
                .offset(x: -size * 0.15, y: -size * 0.15)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

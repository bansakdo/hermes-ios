// 구현 목적: 대화를 위로 올려 맨 아래가 멀어지면 입력창 위 가운데에 띄우는 `↓` 원. 누르면 맨 아래로 가 다시 따라간다.
// 보일지는 목록의 따라가기 상태가 정한다(ChatFollow.showsButton), 가는 일은 ChatListCommands.scrollToBottom이 한다.
import SwiftUI

/// 입력창 위 가운데의 `↓` 원(38pt, 눌림 영역 44pt).
struct ScrollToBottomButton: View {
    @Environment(\.colorScheme) private var scheme
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.down")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.strong)
                .frame(width: 38, height: 38)
                .background(Theme.surface, in: Circle())
                .overlay(Circle().strokeBorder(Theme.hairline, lineWidth: 1))
                .shadow(color: .black.opacity(scheme == .dark ? 0.4 : 0.15), radius: 8, x: 0, y: 3)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("맨 아래로")
        .accessibilityIdentifier("chat.scrollToBottom")
    }
}

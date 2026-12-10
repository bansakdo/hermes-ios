// 구현 목적: SwiftUI(ChatView)에서 UIKit 목록으로 가는 명령 통로(설계 §3.1). ChatView가 @State로 들고, 목록이 만들어지면
// Coordinator가 붙는다. 상태를 바꾸지 않고 Coordinator 메서드만 부른다. 붙기 전에 온 보내기·검색 이동은 붙을 때 한 번 처리한다.
import Foundation

@MainActor
final class ChatListCommands {
    weak var coordinator: ChatListCoordinator? {
        didSet {
            guard let coordinator else { return }
            if pendingSend {
                pendingSend = false
                coordinator.didSend()
            }
            if pendingDetach {
                pendingDetach = false
                coordinator.beginJump()
            }
            if let target = pendingJump {
                pendingJump = nil
                coordinator.jump(to: target)
            }
        }
    }
    private var pendingSend = false
    private var pendingDetach = false
    private var pendingJump: String?

    /// 대화를 최신부터 (다시) 연다: 창이 없거나 떠날 때 보던 메시지가 잘려 나갔다. 목록이 맨 아래를 따라간다.
    /// 목록이 아직 없으면 할 일이 없다(새 목록은 따라가기로 시작한다).
    func opened() { coordinator?.opened() }

    /// `맨 아래로`: 맨 아래로 가고 따라가기로 돌아간다.
    func scrollToBottom(animated: Bool) { coordinator?.scrollToBottom(animated: animated) }

    /// `↓`로 창을 최신 페이지로 바꾸기 시작한다 / 바뀌었다(그 칸 목록부터 따라간다) / 받지 못했다.
    func armFollow() { coordinator?.armFollow() }
    func followNextRows() { coordinator?.followNextRows() }
    func cancelFollow() { coordinator?.cancelFollow() }

    /// 내가 보냈다: 다음 레이아웃에서 맨 아래로(애니메이션 없이) 가고 따라간다.
    func didSend() {
        if let coordinator { coordinator.didSend() } else { pendingSend = true }
    }

    /// 검색 결과로 이동을 시작한다: 창을 그 메시지 주변으로 바꾸기 전에 따라가기를 멈춘다(맨 아래로 끌리지 않게).
    func beginJump() {
        if let coordinator { coordinator.beginJump() } else { pendingDetach = true }
    }

    /// 검색 결과로 이동: 그 메시지가 든 칸(묶음이면 펼친 묶음)이 목록에 들어오면 가운데로 두고 따라가기를 멈춘다.
    func jump(to messageId: String) {
        if let coordinator { coordinator.jump(to: messageId) } else { pendingJump = messageId }
    }

    /// 창을 자를 기준(ChatStore.TrimAnchor): 목록이 보는 메시지와 따라가는지. 목록이 없으면 nil(자르지 않는다).
    func trimAnchor() -> (anchorId: String?, following: Bool)? {
        coordinator?.trimAnchor
    }
}

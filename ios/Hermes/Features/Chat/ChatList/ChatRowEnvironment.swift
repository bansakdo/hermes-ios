// 구현 목적: 목록 셀(UIHostingConfiguration) 안의 SwiftUI 행에 ChatView의 환경을 다시 넣는다(설계 §3.2, 위험 R1).
// 호스팅 셀은 ChatView 환경을 물려받지 않아 `@Environment(InboxStore.self)` 같은 읽기가 없으면 그 자리에서 멈춘다.
// 행 뷰들이 읽는 것: ChatStore(첨부·아바타·PromptCard), InboxStore(PromptCard·GroupPlanCard·행 종류), AppNavigation(PromptCard),
// TerminalPresenter(ToolCallCard 터미널 메뉴), SpeechReader·VoiceCallController(읽기·통화 잠금), openURL(마크다운 링크).
// 색·글자 크기·Reduce Motion은 셀의 trait collection을 따른다. 강조색(tint)은 UIKit에서 와 시스템 파랑이 되므로 앱 루트와 같게
// 다시 준다(입력 커서·글 선택 손잡이).
import SwiftUI

struct ChatRowEnvironment: ViewModifier {
    let store: ChatStore
    let inbox: InboxStore
    let navigation: AppNavigation
    let terminal: TerminalPresenter?
    let speech: SpeechReader
    let calls: VoiceCallController
    /// 셀을 다시 써도 남아야 할 카드 상태(펼침·적던 글). 화면이 든다.
    let memory: ChatRowMemory
    let openURL: OpenURLAction

    func body(content: Content) -> some View {
        content
            .environment(store)
            .environment(inbox)
            .environment(navigation)
            .environment(terminal)
            .environment(speech)
            .environment(calls)
            .environment(memory)
            .environment(\.openURL, openURL)
            .tint(Theme.primary)
    }
}

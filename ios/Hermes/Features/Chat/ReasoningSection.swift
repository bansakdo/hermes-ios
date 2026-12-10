// 구현 목적: 답변 위의 `생각 과정 · N초` 접힘 행. 글이 없으면 아무것도 그리지 않는다.
import SwiftUI

enum ReasoningPresentation {
    /// 진행 중이면 `생각 중`, 끝났으면 `생각 과정 · N초`(시간을 모르면 `생각 과정`).
    static func header(reasoningMs: Int?, streaming: Bool) -> String {
        if streaming { return "생각 중" }
        guard let ms = reasoningMs else { return "생각 과정" }
        return "생각 과정 · \(max(1, Int((Double(ms) / 1000).rounded())))초"
    }
}

struct ReasoningSection: View {
    let text: String?
    let reasoningMs: Int?
    let streaming: Bool
    /// 펼침을 기억할 키(목록 셀 안: ChatRowMemory, 셀을 다시 써도 남는다). 없으면 이 뷰의 @State.
    var memoryKey: String?
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var localExpanded = false

    private var expanded: Bool {
        if let memory, let memoryKey { memory.isExpanded(memoryKey) } else { localExpanded }
    }

    var body: some View {
        if let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                Button {
                    withAnimation(.easeOut(duration: 0.15)) {
                        if let memory, let memoryKey { memory.toggle(memoryKey) } else { localExpanded.toggle() }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(ReasoningPresentation.header(reasoningMs: reasoningMs, streaming: streaming))
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(Theme.muted)
                            .rotationEffect(.degrees(expanded ? 180 : 0))
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("message.reasoning.toggle")
                if expanded {
                    HStack(alignment: .top, spacing: 10) {
                        Rectangle().fill(Theme.accent).frame(width: 2)
                        Text(text)
                            .font(.callout)
                            .foregroundStyle(Theme.muted)
                            .textSelection(.enabled)
                    }
                    .padding(.bottom, 8)
                    .accessibilityIdentifier("message.reasoning")
                }
            }
        }
    }
}

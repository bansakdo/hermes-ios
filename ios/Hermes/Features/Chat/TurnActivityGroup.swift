// 구현 목적: 끝난 턴의 도구 호출·생각 과정·중간 답을 담는 접힘 줄(`도구 12개 · 실패 1 · 생각 과정 · 48초`)과 펼친 내용.
// 펼친 내용(도구 카드·중간 답)은 ChatView가 넘긴다. 펼침 상태는 화면이 들고 있다(대화를 다시 열면 접힘).
// 접힘 줄은 상자 없이 흐린 설명 글처럼 둔다(시안 `바꾼 뒤 1`: 질문 말풍선과 구별). 펼친 내용만 예전 상자에 담는다.
import SwiftUI

/// Equatable: 끝난 턴은 바뀌지 않으므로, 다른 턴이 스트리밍되는 동안 펼친 카드들을 다시 그리지 않는다.
/// 비교는 묶음·펼침·묶음 안의 강조만 본다(content·onToggle은 같은 화면 상태를 가리킨다).
struct TurnActivityGroup<Content: View>: View, Equatable {
    nonisolated static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.activity == rhs.activity && lhs.expanded == rhs.expanded && lhs.highlightedId == rhs.highlightedId
    }

    let activity: TurnActivity
    let expanded: Bool
    /// 묶음 안에서 강조할 메시지(없으면 nil).
    var highlightedId: String?
    let onToggle: () -> Void
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    ReasoningSection(text: activity.reasoning, reasoningMs: activity.reasoningMs, streaming: false,
                                     memoryKey: ChatRowMemory.reasoningKey(activity.finalId))
                    content()
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
                .padding(.top, activity.reasoning == nil ? 10 : 0)
                .background(Theme.surface, in: .rect(cornerRadius: 14, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
            }
        }
    }

    private var header: some View {
        Button(action: onToggle) {
            HStack(spacing: 8) {
                // 생각 과정만 묶였으면 전구(시안의 생각 과정 줄과 같은 표시), 도구가 있으면 렌치.
                // 아이콘은 글보다 흐리게(시안의 faint), 글자 크기를 따라간다.
                Image(systemName: activity.toolCount > 0 ? "wrench.and.screwdriver" : "lightbulb")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted.opacity(0.7))
                    .accessibilityHidden(true)
                summary
                    .font(.footnote)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.muted.opacity(0.7))
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 4)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(TurnActivitySummary.text(activity))
        .accessibilityValue(expanded ? "펼침" : "접힘")
        .accessibilityIdentifier("turn.activity")
    }

    /// 모두 muted, 실패만 warn. 사이 ` · `는 더 흐리게.
    private var summary: Text {
        TurnActivitySummary.parts(activity).enumerated().reduce(Text("")) { text, element in
            let (i, part) = element
            let separator = i == 0 ? Text("") : Text(" · ").foregroundStyle(Theme.muted.opacity(0.7))
            let piece = Text(part.text).foregroundStyle(part.isWarning ? Theme.warn : Theme.muted)
            return Text("\(text)\(separator)\(piece)")
        }
    }
}

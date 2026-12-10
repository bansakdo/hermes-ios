// 구현 목적: 진행자가 올린 실행 계획 카드(kind group_plan). 담당 목록과 `이대로 진행`·`고치기`.
// `고치기`는 입력창에서 수정 의견을 받아 choice revise + text로 보낸다(그 입력은 대화 화면이 맡는다).
// 편지함에서는 PromptCard가 이 카드를 그리고, `고치기`는 그 그룹 대화를 연다.
import SwiftUI

enum GroupPlanText {
    static let title = "실행 계획"

    /// 닫힌 카드의 상태 라벨. 열려 있으면 nil.
    static func statusLabel(_ p: Prompt) -> String? {
        switch p.state {
        case "open": nil
        case "answered": p.answer == "revise" ? "고치기 요청" : "승인됨"
        case "expired": "만료됨"
        default: "처리됨"
        }
    }

    /// 편지함 카드의 `고치기`가 열 그룹 대화(계획 카드는 그룹에 달린다). 모르면 nil.
    static func reviseChatId(_ p: Prompt) -> String? { p.chatId.isEmpty ? nil : p.chatId }
}

struct GroupPlanCard: View {
    let prompt: Prompt
    let names: [String: String]
    /// 지금 이 카드의 수정 의견을 입력창에서 받는 중인지.
    var revising = false
    let onRevise: () -> Void
    @Environment(InboxStore.self) private var inbox
    @State private var sending = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(GroupPlanText.title)
                .font(.headline)
                .foregroundStyle(Theme.strong)
            VStack(alignment: .leading, spacing: 10) {
                ForEach(Array((prompt.payload.assignments ?? []).enumerated()), id: \.offset) { _, a in
                    HStack(alignment: .top, spacing: 10) {
                        ProfileAvatarView(name: a.member, size: 24).padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(names[a.member] ?? a.member)
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.muted)
                            Text(a.task)
                                .font(.subheadline)
                                .foregroundStyle(Theme.text)
                        }
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.chip, in: .rect(cornerRadius: 8))
            if let note = prompt.payload.note, !note.isEmpty {
                Text(note).font(.footnote).foregroundStyle(Theme.muted)
            }
            if let status = GroupPlanText.statusLabel(prompt) {
                Text(status)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("prompt.status")
            } else {
                HStack(spacing: 10) {
                    Button { send { await inbox.choose(prompt, "approve") } } label: {
                        Text(GroupPresentation.planApprove).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AccentCapsuleButtonStyle())
                    .accessibilityIdentifier("groupPlan.approve")
                    Button(action: onRevise) {
                        Text(GroupPresentation.planRevise).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .opacity(revising ? 0.6 : 1)
                    .accessibilityIdentifier("groupPlan.revise")
                }
            }
            if let error = inbox.answerErrors[prompt.id] {
                Text(error).font(.footnote).foregroundStyle(Theme.warn).accessibilityIdentifier("prompt.error")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .disabled(sending)
    }

    private func send(_ answer: @escaping @MainActor () async -> Bool) {
        sending = true
        Task {
            _ = await answer()
            sending = false
        }
    }
}

/// 계획 승인 같은 주 행동: accent 바탕, onPrimary 글자, 높이 44 이상 캡슐.
struct AccentCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var horizontalPadding: CGFloat = 20
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.onPrimary)
            .padding(.horizontal, horizontalPadding)
            .frame(minHeight: 44)
            .background(Theme.accent, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

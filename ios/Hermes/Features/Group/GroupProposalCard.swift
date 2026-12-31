// 구현 목적: 일반 대화에서 에이전트가 제안한 그룹 카드(kind group_proposal). 구성 요약과 `넘기기`.
// 새 그룹 만들기는 단체방으로 바뀌어 서버가 거절하므로, 남아 있는 제안은 읽고 넘기기만 한다.
// 일반 대화와 편지함이 같은 카드를 쓴다.
import SwiftUI

enum GroupProposalText {
    static let title = "👥 그룹 제안"
    /// 열린 카드에 만들기가 없는 까닭.
    static let endedNote = "새 그룹 만들기 종료"
    static let dismiss = "넘기기"
    static let closedText = "이미 처리된 제안"
    static let linkLine = "그룹으로 이어감"

    /// 닫힌 카드의 상태 라벨. 열려 있으면 nil.
    static func statusLabel(_ p: Prompt) -> String? {
        switch p.state {
        case "open": nil
        case "answered": p.answer == "dismiss" ? "넘김" : "만들어짐"
        default: "처리됨"
        }
    }

    /// 서버가 카드에 남긴 실패 사유(payload.error)를 화면 문구로.
    static func errorText(_ reason: String) -> String {
        if reason.hasPrefix("profile not eligible") { return "프로필 사용 불가\n앱 대화 확인 필요" }
        if reason == "profiles unavailable" { return "만들기 실패\n잠시 후 다시" }
        return "만들기 실패\n입력 확인 필요"
    }

    /// `기본  dev  ops`: 진행자 먼저. 이름을 모르면 프로필 id.
    static func lineLine(_ p: Prompt, names: [String: String]) -> String {
        (([p.payload.facilitator] + (p.payload.members ?? []).map { Optional($0) }).compactMap { $0 })
            .map { names[$0] ?? $0 }.joined(separator: "  ")
    }

    static func planConfirmText(_ p: Prompt) -> String { p.payload.planConfirm == false ? "계획 확인 끔" : "계획 확인 켬" }

    /// 이 줄이 눌러서 갈 그룹(`그룹으로 이어감` 줄). 시스템 줄에만 의미가 있다.
    static func linkTarget(_ m: ChatMessage) -> String? {
        guard m.role == .system, let id = m.linkChatId, !id.isEmpty else { return nil }
        return id
    }
}

struct GroupProposalCard: View {
    let prompt: Prompt
    let names: [String: String]
    @Environment(InboxStore.self) private var inbox
    /// 목록 셀 안이면 넘길 요청 펼침을 화면(ChatRowMemory)이 든다: 셀을 다시 써도 남는다. 편지함에서는 이 카드의 @State.
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var sending = false
    @State private var localBriefExpanded = false

    private var briefExpanded: Bool {
        if let memory { memory.isExpanded(ChatRowMemory.briefKey(prompt.id)) } else { localBriefExpanded }
    }

    private func toggleBrief() {
        if let memory { memory.toggle(ChatRowMemory.briefKey(prompt.id)) } else { localBriefExpanded.toggle() }
    }

    private var members: [String] { prompt.payload.members ?? [] }
    private var shownError: String? {
        guard prompt.isOpen else { return nil }
        if let reason = prompt.payload.error { return GroupProposalText.errorText(reason) }
        return inbox.answerErrors[prompt.id]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(GroupProposalText.title)
                .font(.headline)
                .foregroundStyle(Theme.strong)
            Text(prompt.payload.title ?? "")
                .font(.body.weight(.semibold))
                .foregroundStyle(Theme.text)
                .accessibilityIdentifier("groupProposal.name")
            lineup
            if let brief = prompt.payload.brief, !brief.isEmpty { briefView(brief) }
            if let error = shownError {
                Text(error).font(.footnote).foregroundStyle(Theme.warn).accessibilityIdentifier("prompt.error")
            }
            if let status = GroupProposalText.statusLabel(prompt) {
                Text(status)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("prompt.status")
            } else {
                Text(GroupProposalText.endedNote)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("groupProposal.ended")
                Button { send { await inbox.choose(prompt, "dismiss") } } label: {
                    Text(GroupProposalText.dismiss).frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .accessibilityIdentifier("groupProposal.dismiss")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .disabled(sending)
    }

    private var lineup: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: -6) {
                    ForEach(Array(([prompt.payload.facilitator].compactMap { $0 } + members).enumerated()), id: \.offset) { _, id in
                        ProfileAvatarView(name: id, size: 24)
                    }
                }
                .accessibilityHidden(true)
                Text(GroupProposalText.lineLine(prompt, names: names))
                    .font(.subheadline)
                    .foregroundStyle(Theme.text)
                    .lineLimit(2)
                    .accessibilityIdentifier("groupProposal.lineup")
            }
            Text(GroupProposalText.planConfirmText(prompt))
                .font(.footnote)
                .foregroundStyle(Theme.muted)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chip, in: .rect(cornerRadius: 8))
    }

    private func briefView(_ brief: String) -> some View {
        Button { toggleBrief() } label: {
            HStack(alignment: .top, spacing: 6) {
                Text(brief)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(briefExpanded ? nil : 2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: briefExpanded ? "chevron.up" : "chevron.down")
                    .imageScale(.small)
                    .foregroundStyle(Theme.muted)
                    .padding(.top, 2)
                    .accessibilityHidden(true)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("넘길 요청")
        .accessibilityValue(briefExpanded ? "펼침" : "접힘")
        .accessibilityIdentifier("groupProposal.brief")
    }

    private func send(_ answer: @escaping @MainActor () async -> Bool) {
        sending = true
        Task {
            _ = await answer()
            sending = false
        }
    }
}

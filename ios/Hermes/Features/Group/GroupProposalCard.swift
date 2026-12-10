// 구현 목적: 일반 대화에서 에이전트가 제안한 그룹 카드(kind group_proposal). 구성 요약과 `만들기`·`고치기`·`넘기기`.
// `만들기`는 카드에 create로 답하고 만들어진 그룹으로 이동, `고치기`는 새 그룹 시트를 카드 구성으로 열어 거기서 답한다.
// 일반 대화와 편지함이 같은 카드를 쓴다.
import SwiftUI

enum GroupProposalText {
    static let title = "👥 그룹 제안"
    static let create = "만들기"
    static let edit = "고치기"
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
        if reason.hasPrefix("profile not eligible") { return "프로필 사용 불가 · 앱 대화 확인 필요" }
        if reason == "profiles unavailable" { return "만들기 실패 · 잠시 후 다시" }
        return "만들기 실패 · 입력 확인 필요"
    }

    /// 만들기가 안 됐을 때 보일 문구: 카드에 남은 사유, 이미 닫힘, 전송 실패 순.
    static func failureText(_ p: Prompt?, sendError: String?) -> String {
        if let p, !p.isOpen { return closedText }
        if sendError == closedText { return closedText }  // 409: 다른 기기가 처리 중
        if let reason = p?.payload.error { return errorText(reason) }
        return sendError ?? InboxStore.answerFailedText
    }

    /// 고친 구성을 카드 답의 text로 보낼 JSON(`{title, facilitator, members, plan_confirm}`).
    static func lineupJSON(title: String, facilitator: String, members: [String], planConfirm: Bool) -> String? {
        let object: [String: Any] = ["title": title, "facilitator": facilitator, "members": members, "plan_confirm": planConfirm]
        guard let data = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// `기본·dev·ops`: 진행자 먼저. 이름을 모르면 프로필 id.
    static func lineLine(_ p: Prompt, names: [String: String]) -> String {
        (([p.payload.facilitator] + (p.payload.members ?? []).map { Optional($0) }).compactMap { $0 })
            .map { names[$0] ?? $0 }.joined(separator: "·")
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
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @Environment(ChatStore.self) private var chatStore: ChatStore?
    /// 목록 셀 안이면 넘길 요청 펼침을 화면(ChatRowMemory)이 든다: 셀을 다시 써도 남는다. 편지함에서는 이 카드의 @State.
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var sending = false
    @State private var editing = false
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
                HStack(spacing: 8) {
                    Button { send { await create() } } label: {
                        Text(GroupProposalText.create).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(AccentCapsuleButtonStyle(horizontalPadding: 8))
                    .accessibilityIdentifier("groupProposal.create")
                    Button { editing = true } label: {
                        Text(GroupProposalText.edit).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .accessibilityIdentifier("groupProposal.edit")
                    Button { send { await inbox.choose(prompt, "dismiss") } } label: {
                        Text(GroupProposalText.dismiss).frame(maxWidth: .infinity)
                    }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .accessibilityIdentifier("groupProposal.dismiss")
                }
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .disabled(sending)
        .sheet(isPresented: $editing) {
            NewGroupSheet(proposal: prompt) { navigation?.openChat($0) }
                .presentationBackground(Theme.bg)
        }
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

    @MainActor
    private func create() async -> Bool {
        if case .success(let chatId) = await inbox.createProposal(prompt.id) {
            await chatStore?.refresh()  // 새 그룹이 목록에 있어야 첫 화면부터 그룹으로 그려진다
            navigation?.openChat(chatId)
            return true
        }
        return false
    }

    private func send(_ answer: @escaping @MainActor () async -> Bool) {
        sending = true
        Task {
            _ = await answer()
            sending = false
        }
    }
}

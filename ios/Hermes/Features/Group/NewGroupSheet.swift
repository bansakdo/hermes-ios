// 구현 목적: 새 그룹 만들기 시트. 이름·진행자(1)·멤버(1~5)·계획 확인(기본 켬). 검증 문구는 GroupPresentation.validate.
import SwiftUI

struct NewGroupSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(InboxStore.self) private var inbox: InboxStore?
    @State private var title: String
    @State private var facilitator: String?
    @State private var members: [String]
    @State private var planConfirm: Bool
    @State private var creating = false
    @State private var failure: String?
    /// 만들기에 성공하면 그 그룹의 chat_id로 불린다(시트는 닫히는 중이다).
    let onCreated: (String) -> Void
    /// 에이전트의 그룹 제안 카드를 고치는 중이면 그 카드. 만들기는 새 그룹을 따로 만들지 않고 이 카드에 create로 답한다.
    let proposal: Prompt?

    init(proposal: Prompt? = nil, onCreated: @escaping (String) -> Void) {
        self.proposal = proposal
        self.onCreated = onCreated
        _title = State(initialValue: proposal?.payload.title ?? "")
        _facilitator = State(initialValue: proposal?.payload.facilitator)
        _members = State(initialValue: proposal?.payload.members ?? [])
        _planConfirm = State(initialValue: proposal?.payload.planConfirm ?? true)
    }

    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var problem: String? { GroupPresentation.validate(facilitator: facilitator, members: members) }
    /// 진행자를 고른 뒤부터 안내한다(처음부터 경고를 켜지 않는다).
    private var message: String? { failure ?? (facilitator == nil ? nil : problem) }
    private var canCreate: Bool { !cleanTitle.isEmpty && problem == nil && !creating }

    var body: some View {
        NavigationStack {
            GroupForm(title: $title, facilitator: $facilitator, members: $members, planConfirm: $planConfirm,
                      keeping: proposal.map { ([$0.payload.facilitator].compactMap { $0 }) + ($0.payload.members ?? []) } ?? [],
                      message: message)
                .navigationTitle("새 그룹")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    CancelToolbarItem(identifier: "group.cancel", disabled: creating) { dismiss() }
                    ToolbarItem(placement: .confirmationAction) {
                        if creating {
                            ProgressView().controlSize(.small).accessibilityIdentifier("group.create")
                        } else {
                            ConfirmToolbarButton(label: "만들기", disabled: !canCreate) { create() }
                                .accessibilityIdentifier("group.create")
                        }
                    }
                }
        }
        .onChange(of: facilitator) { _, _ in failure = nil }
        .onChange(of: members) { _, _ in failure = nil }
        .interactiveDismissDisabled(creating)
    }

    private func create() {
        guard canCreate, let facilitator else { return }
        creating = true
        failure = nil
        Task {
            let result = await createResult(facilitator: facilitator)
            creating = false
            switch result {
            case .success(let chatId):
                dismiss()
                onCreated(chatId)
            case .failure(let error):
                failure = error.text
            }
        }
    }

    /// 새 그룹이면 POST /groups, 제안 카드를 고치는 중이면 그 카드에 고친 구성으로 답한다(422·400 사유는 시트에 보인다).
    private func createResult(facilitator: String) async -> Result<String, GroupFailure> {
        guard let proposal else {
            return await store.createGroup(title: cleanTitle, facilitator: facilitator, members: members,
                                           planConfirm: planConfirm).map(\.chatId)
        }
        guard let json = GroupProposalText.lineupJSON(title: cleanTitle, facilitator: facilitator, members: members,
                                                      planConfirm: planConfirm), let inbox else {
            return .failure(GroupFailure(text: GroupPresentation.createFailedText))
        }
        let result = await inbox.createProposal(proposal.id, lineupJSON: json)
        if case .success = result { await store.refresh() }  // 새 그룹이 목록에 있어야 첫 화면부터 그룹으로 그려진다
        return result
    }
}

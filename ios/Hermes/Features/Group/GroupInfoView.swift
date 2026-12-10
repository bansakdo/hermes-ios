// 구현 목적: 그룹 정보(대화 제목을 눌러 연다). 이름·진행자·멤버·계획 확인을 바꾸고 그룹을 지운다.
// 요청이 도는 동안은 진행자·멤버·계획 확인을 바꿀 수 없다(서버도 409).
import SwiftUI

struct GroupInfoView: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let conversation: Conversation
    /// 삭제가 끝나면 불린다(대화 화면이 목록으로 돌아간다).
    let onDeleted: () -> Void
    @State private var title: String
    @State private var facilitator: String?
    @State private var members: [String]
    @State private var planConfirm: Bool
    @State private var saving = false
    @State private var failure: String?
    @State private var deleting: Conversation?

    init(conversation: Conversation, onDeleted: @escaping () -> Void) {
        self.conversation = conversation
        self.onDeleted = onDeleted
        let g = conversation.group
        _title = State(initialValue: conversation.title ?? "")
        _facilitator = State(initialValue: g?.facilitator)
        _members = State(initialValue: g?.members ?? [])
        _planConfirm = State(initialValue: g?.planConfirm ?? true)
    }

    private var live: Conversation { store.conversation(conversation.chatId) ?? conversation }
    private var group: GroupInfo? { live.group }
    private var locked: Bool { GroupPresentation.isActive(group) }
    private var cleanTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var lineupChanged: Bool { facilitator != group?.facilitator || members != group?.members }
    private var changed: Bool { cleanTitle != live.title || lineupChanged || planConfirm != group?.planConfirm }
    private var problem: String? { GroupPresentation.validate(facilitator: facilitator, members: members) }
    private var planConfirmChanged: Bool { planConfirm != group?.planConfirm }
    private var canSave: Bool {
        changed && !cleanTitle.isEmpty && problem == nil && !saving
            && !GroupPresentation.changeLocked(lineupChanged: lineupChanged, planConfirmChanged: planConfirmChanged, active: locked)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                GroupForm(title: $title, facilitator: $facilitator, members: $members, planConfirm: $planConfirm,
                          lineupLocked: locked, showsLockNote: false, keeping: ([group?.facilitator].compactMap { $0 }) + (group?.members ?? []),
                          message: failure ?? problem)
                if locked {
                    Text(GroupPresentation.lockedText)
                        .font(.footnote)
                        .foregroundStyle(Theme.warn)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .background(Theme.bg)
                        .accessibilityIdentifier("group.locked")
                }
                Button { deleting = live } label: {
                    Label("그룹 삭제", systemImage: "trash").frame(maxWidth: .infinity)
                }
                .buttonStyle(DestructiveCapsuleButtonStyle())
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Theme.bg)
                .accessibilityIdentifier("group.delete")
            }
            .navigationTitle("그룹 정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(label: "닫기", identifier: "group.close") { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView().controlSize(.small).accessibilityIdentifier("group.save")
                    } else {
                        ConfirmToolbarButton(label: "저장", disabled: !canSave) { save() }
                            .accessibilityIdentifier("group.save")
                    }
                }
            }
            .deleteConfirmation($deleting) { target in
                Task {
                    if await store.delete(target.chatId) {
                        dismiss()
                        onDeleted()
                    }
                }
            }
        }
        .onChange(of: facilitator) { _, _ in failure = nil }
        .onChange(of: members) { _, _ in failure = nil }
    }

    private func save() {
        guard canSave, let group else { return }
        saving = true
        failure = nil
        Task {
            let result = await store.updateGroup(
                conversation.chatId,
                title: cleanTitle != live.title ? cleanTitle : nil,
                facilitator: facilitator != group.facilitator ? facilitator : nil,
                members: members != group.members ? members : nil,
                planConfirm: planConfirm != group.planConfirm ? planConfirm : nil)
            saving = false
            switch result {
            case .success: dismiss()
            case .failure(let error): failure = error.text
            }
        }
    }
}

// 구현 목적: 그룹 만들기 시트와 그룹 정보가 같이 쓰는 입력 칸 묶음(이름·진행자·멤버·계획 확인). 저장·만들기 버튼은 쓰는 쪽이 둔다.
import SwiftUI

struct GroupForm: View {
    @Environment(ChatStore.self) private var store
    @Binding var title: String
    @Binding var facilitator: String?
    @Binding var members: [String]
    @Binding var planConfirm: Bool
    /// 요청이 도는 중이면 진행자·멤버·계획 확인을 바꿀 수 없다.
    var lineupLocked = false
    /// 잠김 안내를 폼 안에 둘지(그룹 정보는 삭제 줄 위에 따로 고정한다).
    var showsLockNote = true
    /// 지금 구성에 들어 있는 id(지금은 못 쓰는 프로필이어도 목록에 남긴다).
    var keeping: [String] = []
    /// 검증·서버 실패 문구.
    var message: String?

    private static let titleMax = 80

    var body: some View {
        let candidates = GroupPresentation.candidates(store.profiles, keeping: keeping)
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("이름")
                TextField("업무 점검", text: $title)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .frame(minHeight: 44)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.surfaceBorder, lineWidth: 1))
                    .onChange(of: title) { _, new in if new.count > Self.titleMax { title = String(new.prefix(Self.titleMax)) } }
                    .accessibilityIdentifier("group.title")
                if candidates.isEmpty {
                    Text("앱 대화가 허용된 프로필 필요")
                        .font(.footnote)
                        .foregroundStyle(Theme.warn)
                        .padding(.top, 8)
                }
                SectionLabel("진행자").padding(.top, 12)
                card(candidates) { c in
                    pickRow(c, selected: facilitator == c.id, multi: false, enabled: !lineupLocked) { selectFacilitator(c.id) }
                        .accessibilityIdentifier("group.facilitator.\(c.id)")
                }
                HStack {
                    SectionLabel("멤버")
                    Spacer()
                    Text("\(members.count)/\(GroupPresentation.maxMembers)")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
                .padding(.top, 12)
                card(candidates.filter { $0.id != facilitator }) { c in
                    let selected = members.contains(c.id)
                    let full = members.count >= GroupPresentation.maxMembers && !selected
                    pickRow(c, selected: selected, multi: true, enabled: !lineupLocked && !full) {
                        members = GroupPresentation.toggled(members, c.id, facilitator: facilitator)
                    }
                    .accessibilityIdentifier("group.member.\(c.id)")
                }
                if lineupLocked, showsLockNote {
                    Text(GroupPresentation.lockedText)
                        .font(.footnote)
                        .foregroundStyle(Theme.warn)
                        .accessibilityIdentifier("group.locked")
                }
                SectionLabel("계획 확인").padding(.top, 12)
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("계획 확인", isOn: $planConfirm)
                        .tint(Theme.accent)
                        .foregroundStyle(Theme.strong)
                        .frame(minHeight: 44)
                        .disabled(lineupLocked)
                        .accessibilityIdentifier("group.planConfirm")
                    Text(GroupPresentation.planConfirmNote)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .themeCard()
                if let message {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.warn)
                        .padding(.top, 8)
                        .accessibilityIdentifier("group.message")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .task { if !store.profilesLoaded { await store.loadProfiles() } }
    }

    private func selectFacilitator(_ id: String) {
        facilitator = id
        members.removeAll { $0 == id }
    }

    private func card(_ list: [(id: String, title: String)], @ViewBuilder row: @escaping ((id: String, title: String)) -> some View) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(list.enumerated()), id: \.element.id) { index, c in
                if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 56) }
                row(c)
            }
        }
        .themeCard()
    }

    private func pickRow(_ c: (id: String, title: String), selected: Bool, multi: Bool, enabled: Bool,
                         action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                ProfileAvatarView(name: c.id, size: 32)
                Text(c.title)
                    .font(.body)
                    .foregroundStyle(Theme.strong)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Image(systemName: selected ? (multi ? "checkmark.circle.fill" : "largecircle.fill.circle") : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Theme.accent : Theme.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled || selected ? 1 : 0.4)
        .accessibilityLabel(c.title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

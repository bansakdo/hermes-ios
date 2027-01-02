// 구현 목적: 새 대화의 프로필 고르기에서 둘 이상 고르면 단체방을 만드는 시트. 하나만 고르면 지금처럼 그 프로필의 새 대화다.
// 만들 권한이 없는 서버에서는 이 시트를 쓰지 않는다(ProfilePickerSheet가 하나만 고르게 하고 까닭을 보인다).
import SwiftUI

struct RoomPickerSheet: View {
    @Environment(ChatStore.self) private var chats
    @Environment(RoomStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    /// 새 대화 칩의 선택(nil = 자동).
    @Binding var selection: String?
    /// 새 대화에 올려 둔 첨부가 있는지. 방으로는 옮길 수 없어 만들기 전에 묻는다.
    let hasAttachments: Bool
    let onRoomCreated: (Room) -> Void
    @State private var confirmingAttachments = false
    @State private var picked: [String]
    @State private var lead: String?
    @State private var creating = false
    @State private var failure: String?

    init(selection: Binding<String?>, hasAttachments: Bool, onRoomCreated: @escaping (Room) -> Void) {
        _selection = selection
        self.hasAttachments = hasAttachments
        self.onRoomCreated = onRoomCreated
        _picked = State(initialValue: selection.wrappedValue.map { [$0] } ?? [])
    }

    private var isRoom: Bool { picked.count >= RoomPresentation.minMembers }
    /// 고른 대장이 빠지면 첫 참여자.
    private var shownLead: String? { lead.flatMap { picked.contains($0) ? $0 : nil } ?? picked.first }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("대화 상대 선택").font(.title2.weight(.bold)).foregroundStyle(Theme.strong).accessibilityAddTraits(.isHeader)
                        Text("둘 이상 선택 시 단체방, 최대 \(store.maxMembers)명").font(.subheadline).foregroundStyle(Theme.muted)
                    }
                    .padding(.horizontal, 4)
                    .padding(.bottom, 4)
                    VStack(spacing: 0) {
                        ProfileChoiceRow(title: ProfileChat.autoTitle, subtitle: ProfileChat.autoSubtitle,
                                         selected: selection == nil && picked.isEmpty, identifier: "profileSheet.auto") {
                            AutoProfileIcon(size: 36)
                        } action: {
                            selection = nil
                            dismiss()
                        }
                        ForEach(ProfileChat.selectable(chats.profiles)) { profile in
                            let name = ProfileChat.requestName(profile)
                            Divider().overlay(Theme.hairline).padding(.leading, 62)
                            RoomPickRow(profile: name, selected: picked.contains(name),
                                        note: store.seatable.contains(name) ? nil : RoomPresentation.notSeatable) {
                                failure = nil
                                picked = RoomPresentation.toggled(picked, name, seatable: store.seatable, maxMembers: store.maxMembers)
                            }
                        }
                    }
                    .themeCard()
                    .disabled(creating)
                    Text(ProfileChat.sheetNote)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("profileSheet.note")
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .background(Theme.bg)
            .safeAreaInset(edge: .bottom, spacing: 0) { if isRoom { leadBar } }
            .navigationTitle(creating ? "단체방 만드는 중" : picked.isEmpty ? ProfileChat.sheetTitle : "\(picked.count)명 선택")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(identifier: "roomPicker.cancel", disabled: creating) { dismiss() }
                ToolbarItem(placement: .confirmationAction) {
                    if creating {
                        ProgressView().controlSize(.small)
                    } else {
                        ConfirmToolbarButton(label: isRoom ? "단체방 만들기" : "선택", disabled: picked.isEmpty) { confirm() }
                            .accessibilityIdentifier("roomPicker.confirm")
                    }
                }
            }
        }
        .interactiveDismissDisabled(creating)
        .alert(RoomPresentation.attachmentsStay, isPresented: $confirmingAttachments) {
            Button("첨부 없이 만들기") { create() }
            Button("취소", role: .cancel) {}
        }
        .onChange(of: chats.profiles, initial: true) { _, profiles in
            if !creating { picked = RoomPresentation.stillListed(picked, profiles: profiles) }
        }
        .task { await chats.loadProfiles() }
    }

    /// 결론을 쓸 대장 고르기.
    private var leadBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let failure {
                Label(failure, systemImage: "exclamationmark.triangle")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                    .accessibilityIdentifier("roomPicker.failure")
            }
            Menu {
                ForEach(picked, id: \.self) { name in
                    Button { lead = name } label: {
                        if name == shownLead { Label(title(name), systemImage: "checkmark") } else { Text(title(name)) }
                    }
                }
            } label: {
                HStack(spacing: 10) {
                    Text("결론을 쓸 대장").font(.subheadline).foregroundStyle(Theme.muted)
                    Spacer(minLength: 8)
                    ProfileAvatarView(name: shownLead, size: 26)
                    Text(shownLead.map(title) ?? "").font(.subheadline.weight(.semibold)).foregroundStyle(Theme.strong).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
                }
                .frame(minHeight: 52)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(creating)
            .accessibilityIdentifier("roomPicker.lead")
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 6)
        .background(Theme.surface)
        .overlay(alignment: .top) { Rectangle().fill(Theme.hairline).frame(height: 1) }
    }

    private func title(_ name: String) -> String { ProfileChat.displayName(name, profiles: chats.profiles) }

    private func confirm() {
        guard isRoom else {
            selection = picked.first
            dismiss()
            return
        }
        if hasAttachments { confirmingAttachments = true } else { create() }
    }

    private func create() {
        guard let lead = shownLead else { return }
        creating = true
        failure = nil
        Task {
            let result = await store.create(profiles: picked, lead: lead)
            creating = false
            switch result {
            case .success(let room):
                dismiss()
                onRoomCreated(room)
            case .failure(let error):
                failure = error.text
            }
        }
    }
}

/// 여러 개를 고르는 프로필 한 줄(동그란 체크).
struct RoomPickRow: View {
    @Environment(ChatStore.self) private var chats
    let profile: String
    let selected: Bool
    /// 설명 대신 보일 안내(단체방에 앉을 수 없는 프로필).
    var note: String?
    let action: () -> Void

    var body: some View {
        let summary = chats.profile(named: profile)
        let subtitle = note ?? summary.flatMap { $0.description.isEmpty ? $0.model : $0.description }
        Button(action: action) {
            HStack(spacing: 12) {
                ProfileAvatarView(name: profile, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ProfileChat.displayName(profile, profiles: chats.profiles))
                        .font(.body.weight(.semibold)).foregroundStyle(Theme.strong).lineLimit(1)
                    if let subtitle { Text(subtitle).font(.footnote).foregroundStyle(Theme.muted).lineLimit(1) }
                }
                Spacer(minLength: 8)
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .font(.title3)
                    .foregroundStyle(selected ? Theme.accent : Theme.muted)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("profileSheet.row.\(profile)")
    }
}

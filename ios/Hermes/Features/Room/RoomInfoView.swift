// 구현 목적: 단체방 정보. 참여자와 기본 모델을 보이고, 이름·대장·참여자 추가와 방 없애기를 한다.
// 서버가 고칠 수 없다고 한 방(can_edit false)이면 보기만 한다.
import SwiftUI

struct RoomInfoView: View {
    @Environment(RoomStore.self) private var store
    @Environment(ChatStore.self) private var chats
    @Environment(\.dismiss) private var dismiss
    let roomId: String
    @State private var name = ""
    @State private var adding: [String] = []
    @State private var showAdd = false
    @State private var confirmingDelete = false
    @State private var saving = false
    @State private var failure: String?

    private var room: Room? { store.room(roomId) }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameChanged: Bool { !cleanName.isEmpty && cleanName != room?.name }
    /// 이 방에 더 앉힐 수 있는 프로필.
    private var candidates: [String] {
        let seated = Set((room?.members ?? []).compactMap(\.profile))
        return store.seatable.filter { !seated.contains($0) }
    }
    private var openSeats: Int { max(0, store.maxMembers - (room?.members.count ?? 0)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                if let room {
                    VStack(alignment: .leading, spacing: 10) {
                        SectionLabel("참여자")
                        VStack(spacing: 0) {
                            ForEach(Array(room.members.enumerated()), id: \.element.id) { index, member in
                                if index > 0 { divider }
                                memberRow(member, lead: room.lead?.memberId == member.memberId)
                            }
                        }
                        .themeCard()
                        VStack(spacing: 0) {
                            nameRow(room)
                            if room.canEdit {
                                if openSeats > 0, !candidates.isEmpty {
                                    divider
                                    Button { adding = []; showAdd = true } label: {
                                        settingRow("참여자 추가", value: "최대 \(store.maxMembers)명", chevron: true)
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityIdentifier("roomInfo.add")
                                }
                                divider
                                leadRow(room)
                                if let by = room.conclusionBy {
                                    divider
                                    conclusionRow(by)
                                }
                            }
                            divider
                            settingRow("알림", value: "결론과 확인만")
                        }
                        .themeCard()
                        .padding(.top, 8)
                        if let failure {
                            Label(failure, systemImage: "exclamationmark.triangle")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Theme.warn)
                                .accessibilityIdentifier("roomInfo.failure")
                        }
                        if room.canEdit {
                            Button { confirmingDelete = true } label: {
                                Label("방 없애기", systemImage: "trash").frame(maxWidth: .infinity)
                            }
                            .buttonStyle(DestructiveCapsuleButtonStyle())
                            .padding(.top, 12)
                            .accessibilityIdentifier("roomInfo.delete")
                        }
                    }
                    .padding(16)
                    .disabled(saving)
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg)
            .navigationTitle("단체방 정보")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(label: "닫기", identifier: "roomInfo.close") { dismiss() }
                if nameChanged {
                    ConfirmToolbarItem(label: "이름 저장", identifier: "roomInfo.save", disabled: saving) { save { await store.update(roomId, name: cleanName) } }
                }
            }
            .navigationDestination(isPresented: $showAdd) { addList }
            .confirmationDialog("방 없애기 확인", isPresented: $confirmingDelete, titleVisibility: .visible) {
                Button("방 없애기", role: .destructive) {
                    save { await store.delete(roomId) }
                }
                Button("취소", role: .cancel) {}
            } message: {
                Text("질문과 토론 기록 모두 삭제, 복구 불가")
            }
        }
        .interactiveDismissDisabled(saving)
        .onAppear { name = room?.name ?? "" }
        .onChange(of: room?.name) { old, new in if name == old { name = new ?? "" } }  // 고치는 중이 아니면 새 이름을 따라간다
        .onChange(of: room == nil) { _, gone in if gone { dismiss() } }
        .task { if !chats.profilesLoaded { await chats.loadProfiles() } }
    }

    private var divider: some View { Divider().overlay(Theme.hairline).padding(.leading, 14) }

    private func memberRow(_ member: RoomMember, lead: Bool) -> some View {
        HStack(spacing: 12) {
            RoomMemberAvatar(member: member, size: 36)
            VStack(alignment: .leading, spacing: 2) {
                RoomMemberName(member: member, isLead: lead, font: .body.weight(.semibold))
                if let model = member.profile.flatMap({ chats.profile(named: $0) })?.model, !model.isEmpty {
                    Text("기본 모델 \(model)").font(.footnote).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 56)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func nameRow(_ room: Room) -> some View {
        if room.canEdit {
            HStack(spacing: 12) {
                Text("방 이름").foregroundStyle(Theme.strong)
                TextField("방 이름", text: $name)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(Theme.text)
                    .submitLabel(.done)
                    .onChange(of: name) { _, new in if new.count > 80 { name = String(new.prefix(80)) } }
                    .accessibilityIdentifier("roomInfo.name")
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 52)
        } else {
            settingRow("방 이름", value: room.name)
        }
    }

    private func leadRow(_ room: Room) -> some View {
        Menu {
            ForEach(room.members) { member in
                Button {
                    guard member.memberId != room.lead?.memberId else { return }
                    save { await store.update(roomId, leadMemberId: member.memberId) }
                } label: {
                    if member.memberId == room.lead?.memberId {
                        Label(member.name, systemImage: "checkmark")
                    } else {
                        Text(member.name)
                    }
                }
            }
        } label: {
            settingRow("대장 바꾸기", value: room.lead?.name ?? "", chevron: true)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("roomInfo.lead")
    }

    private func conclusionRow(_ by: RoomConclusionBy) -> some View {
        Toggle(isOn: Binding(get: { by == .relay }, set: { on in save { await store.update(roomId, conclusionBy: on ? .relay : .members) } })) {
            VStack(alignment: .leading, spacing: 2) {
                Text("결론 자동 요청").foregroundStyle(Theme.strong)
                Text("끄면 참여자가 대장을 부를 때만 결론\n다음 질문부터 적용").font(.footnote).foregroundStyle(Theme.muted)
            }
        }
        .tint(Theme.accent)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .frame(minHeight: 52)
        .accessibilityIdentifier("roomInfo.autoConclusion")
    }

    private func settingRow(_ title: String, value: String, chevron: Bool = false) -> some View {
        HStack(spacing: 8) {
            Text(title).foregroundStyle(Theme.strong)
            Spacer(minLength: 12)
            Text(value).foregroundStyle(Theme.muted).lineLimit(1)
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 52)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private var addList: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(Array(candidates.enumerated()), id: \.element) { index, profile in
                    if index > 0 { divider }
                    RoomPickRow(profile: profile, selected: adding.contains(profile)) {
                        if let i = adding.firstIndex(of: profile) { adding.remove(at: i) } else if adding.count < openSeats { adding.append(profile) }
                    }
                }
            }
            .themeCard()
            .padding(16)
            .disabled(saving)
        }
        .background(Theme.bg)
        .navigationBarBackButtonHidden(saving)
        .navigationTitle(saving ? "참여자 추가 중" : "참여자 추가")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    ProgressView().controlSize(.small)
                } else {
                    ConfirmToolbarButton(label: "추가", disabled: adding.isEmpty) {
                        let profiles = adding
                        save {
                            let problem = await store.update(roomId, addProfiles: profiles)
                            showAdd = false
                            return problem
                        }
                    }
                    .accessibilityIdentifier("roomInfo.addConfirm")
                }
            }
        }
    }

    private func save(_ work: @escaping @MainActor () async -> String?) {
        guard !saving else { return }
        saving = true
        failure = nil
        Task {
            failure = await work()
            saving = false
        }
    }
}

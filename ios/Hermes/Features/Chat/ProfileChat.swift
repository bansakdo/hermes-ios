// 구현 목적: 대화별 프로필(M13) 화면 조각. 새 대화 입력창의 프로필 칩과 고르기 시트, 자동 연결 알약,
// 애매할 때 묻는 시트, 대화 제목 아래 프로필 줄, 프로필을 쓸 수 없는 대화의 읽기 전용 안내.
// 문구·고를 수 있는 프로필·사용 가능 여부는 ProfileChat의 순수 함수로 계산한다(테스트가 이 값을 본다).
import SwiftUI

/// 대화의 프로필을 쓸 수 있는지. 꺼짐(파킹·서빙 안 됨·별도 게이트웨이)·없음(지워짐)은 읽기 전용이다.
enum ProfileAvailability: Equatable {
    case available, off, missing
}

enum ProfileChat {
    /// 서버가 프로필을 쓸 수 없어 전달하지 못한 메시지의 dispatch_error.
    static let unavailableCode = "profile_unavailable"
    static let autoTitle = "자동"
    static let autoSubtitle = "첫 메시지 주제로 프로필을 고름"
    static let sheetTitle = "프로필"
    static let sheetNote = "대화를 시작하면 바꿀 수 없음. 앱 대화가 허용된 프로필만 보임."
    static let undoTitle = "되돌리기"
    static let askTitle = "어느 프로필로 보낼지 선택"
    static let askDescription = "주제가 둘 이상에 걸쳐 있음"
    static let unavailableOff = "프로필 사용 불가 · 꺼짐"
    static let unavailableMissing = "프로필 사용 불가 · 없음"

    /// 새 대화에서 고를 수 있는 프로필: 기본, 그다음 앱 대화가 허용되고 지금 서빙 중인(꺼지지 않은) 프로필(목록 순서).
    static func selectable(_ profiles: [ProfileSummary]) -> [ProfileSummary] {
        let named = profiles.filter {
            !$0.isDefault && $0.appChat?.enabled == true && $0.served && !$0.parked && !$0.standalone
        }
        return profiles.filter(\.isDefault) + named
    }

    /// 새 대화 칩의 선택을 지금 목록에 맞춘다: 더는 고를 수 없는 프로필이면 nil(`자동`). 목록이 비었으면(아직 못 받음) 그대로.
    static func keptSelection(_ selection: String?, profiles: [ProfileSummary]) -> String? {
        guard let selection, !profiles.isEmpty else { return selection }
        return selectable(profiles).contains { requestName($0) == selection } ? selection : nil
    }

    /// 요청에 보낼 이름: 기본은 "default".
    static func requestName(_ profile: ProfileSummary) -> String { profile.isDefault ? "default" : profile.name }

    /// 새 대화 칩 문구: 고르지 않았으면(nil) `자동`, 아니면 프로필 표시 이름.
    static func chipText(selection: String?, profiles: [ProfileSummary]) -> String {
        guard let selection else { return autoTitle }
        return displayName(selection, profiles: profiles)
    }

    /// 표시 이름. 목록에 없으면(지워짐) 영문 이름 그대로.
    static func displayName(_ name: String?, profiles: [ProfileSummary]) -> String {
        let isDefault = name == nil || name == "default"
        let found = isDefault ? profiles.first(where: \.isDefault) : profiles.first { $0.name == name }
        if let found { return ProfilePresentation.title(found) }
        return isDefault ? "기본" : name ?? "기본"
    }

    /// 대화 제목 아래 프로필 줄에 쓸 이름. 기본 프로필 대화도 "default"로 보여 준다(사용자 결정 2026-11-26).
    /// 프로필을 모르는 옛 서버이거나 그룹·레인 대화면 nil(그룹은 멤버 줄을 쓴다).
    static func titleLineProfile(_ profile: String?, supported: Bool, kind: String?) -> String? {
        guard supported, kind == nil else { return nil }
        return profile ?? "default"
    }

    /// 제목 아래 프로필 줄의 글: 보관한 대화면 `<이름> · 보관됨`(넘긴 원래 대화는 보관함으로 간다).
    static func titleLineText(_ name: String, archived: Bool) -> String {
        archived ? "\(name) · 보관됨" : name
    }

    /// 자동 연결 알약: `<표시 이름> 프로필로 연결`.
    static func autoRouteText(_ name: String, profiles: [ProfileSummary]) -> String {
        "\(displayName(name, profiles: profiles)) 프로필로 연결"
    }

    /// 대화의 프로필(nil = 기본)을 쓸 수 있는지. 목록을 아직 못 받았으면 막지 않는다.
    static func availability(of name: String?, in profiles: [ProfileSummary], loaded: Bool) -> ProfileAvailability {
        guard let name, name != "default", loaded else { return .available }
        guard let p = profiles.first(where: { $0.name == name }) else { return .missing }
        return p.served && !p.parked && !p.standalone ? .available : .off
    }

    /// 기존 대화에 음성 통화 버튼을 둘 수 있는지: 그 대화의 프로필을 쓸 수 있다고 확인된 때만.
    /// 기본 프로필 대화는 늘 된다. 대화나 프로필 목록을 아직 모르면 숨겨, 쓸 수 없는 프로필 대화에서 잠깐 보였다 사라지지 않게 한다.
    static func canCall(conversationKnown: Bool, profile: String?, profiles: [ProfileSummary], loaded: Bool) -> Bool {
        guard conversationKnown else { return false }
        guard let profile, profile != "default" else { return true }
        guard loaded else { return false }
        return availability(of: profile, in: profiles, loaded: loaded) == .available
    }

    /// 새 대화에 음성 통화 버튼을 둘 수 있는지: `자동`이거나 고른 프로필을 지금 고를 수 있을 때.
    static func canCall(newChatSelection selection: String?, profiles: [ProfileSummary]) -> Bool {
        guard let selection else { return true }
        return selectable(profiles).contains { requestName($0) == selection }
    }

    static func unavailableText(_ availability: ProfileAvailability) -> String? {
        switch availability {
        case .available: nil
        case .off: unavailableOff
        case .missing: unavailableMissing
        }
    }
}

// MARK: - 새 대화 프로필 칩과 고르기 시트

/// 새 대화 입력창 위 줄의 프로필 칩(아이콘 + `자동`/표시 이름). selection nil = 자동.
struct ProfileChipButton: View {
    @Environment(ChatStore.self) private var store
    @Environment(RoomStore.self) private var rooms
    @Binding var selection: String?
    let hasAttachments: Bool
    /// 둘 이상 골라 단체방을 만들었을 때.
    let onRoomCreated: (Room) -> Void
    @State private var showSheet = false

    var body: some View {
        Button { showSheet = true } label: {
            HStack(spacing: 6) {
                if selection == nil {
                    AutoProfileIcon(size: 20)
                } else {
                    ProfileAvatarView(name: selection, size: 20)
                }
                Text(ProfileChat.chipText(selection: selection, profiles: store.profiles))
                    .lineLimit(1)
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.strong)
            .padding(.leading, 4)
            .padding(.trailing, 8)
            .padding(.vertical, 4)
            .background(Theme.chip, in: Capsule())
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .dynamicTypeSize(...NewChatModel.maxChipTypeSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("프로필 \(ProfileChat.chipText(selection: selection, profiles: store.profiles))")
        .accessibilityIdentifier("chat.profileChip")
        .sheet(isPresented: $showSheet) {
            Group {
                if rooms.isSupported, RoomPresentation.canPickSeveral(canCreate: rooms.canCreate, seatable: rooms.seatable) {
                    RoomPickerSheet(selection: $selection, hasAttachments: hasAttachments, onRoomCreated: onRoomCreated)
                        .presentationDetents([.large])
                } else {
                    ProfilePickerSheet(selection: $selection, roomNote: rooms.isSupported ? RoomPresentation.cannotCreate : nil)
                        .presentationDetents([.medium, .large])
                }
            }
            .presentationBackground(Theme.bg)
        }
    }
}

/// `자동` 항목의 아이콘(반짝임). 프로필 아이콘이 아니라 accent 바탕에 흰 기호.
struct AutoProfileIcon: View {
    var size: CGFloat = 28
    var body: some View {
        Image(systemName: "sparkles")
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(Theme.onPrimary)
            .frame(width: size, height: size)
            .background(Theme.accent, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }
}

struct ProfilePickerSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Binding var selection: String?
    /// 단체방은 있지만 이 서버에서 만들 수 없을 때의 안내.
    var roomNote: String?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(spacing: 0) {
                        ProfileChoiceRow(title: ProfileChat.autoTitle, subtitle: ProfileChat.autoSubtitle,
                                         selected: selection == nil, identifier: "profileSheet.auto") {
                            AutoProfileIcon(size: 36)
                        } action: { choose(nil) }
                        ForEach(ProfileChat.selectable(store.profiles)) { p in
                            Divider().overlay(Theme.hairline).padding(.leading, 62)
                            let name = ProfileChat.requestName(p)
                            ProfileChoiceRow(title: ProfilePresentation.title(p), subtitle: p.description.isEmpty ? nil : p.description,
                                             selected: selection == name, identifier: "profileSheet.row.\(name)") {
                                ProfileAvatarView(name: name, size: 36)
                            } action: { choose(name) }
                        }
                    }
                    .themeCard()
                    Text(ProfileChat.sheetNote)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 4)
                        .accessibilityIdentifier("profileSheet.note")
                    if let roomNote {
                        Text(roomNote)
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .padding(.horizontal, 4)
                            .accessibilityIdentifier("profileSheet.roomNote")
                    }
                }
                .padding(.horizontal)
                .padding(.top, 4)
            }
            .background(Theme.bg)
            .navigationTitle(ProfileChat.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
        }
        // 열 때마다 목록을 새로 받는다(그 사이 앱 대화를 허용한 프로필이 보이게).
        .task { await store.loadProfiles() }
    }

    private func choose(_ name: String?) {
        selection = name
        dismiss()
    }
}

/// 프로필 고르기·묻기 시트의 한 줄: 아이콘, 이름, 설명, 선택 표시.
struct ProfileChoiceRow<Icon: View>: View {
    let title: String
    let subtitle: String?
    var selected = false
    let identifier: String
    @ViewBuilder let icon: () -> Icon
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                icon()
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.body.weight(.semibold)).foregroundStyle(Theme.strong).lineLimit(1)
                    if let subtitle {
                        Text(subtitle).font(.footnote).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                if selected {
                    Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Theme.accent)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(identifier)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

// MARK: - 애매할 때 묻는 시트

/// 자동 연결이 확신하지 못할 때: 후보 2~3개와 기본 중 하나를 고르면 그 프로필로 다시 보낸다.
/// 닫기는 고르기로만 한다(답하기 전에 닫으면 draft가 잠긴 채 남는다). 주제 라우터의 ask 알림과 같은 규칙이다.
struct ProfileAskSheet: View {
    @Environment(ChatStore.self) private var store
    let candidates: [String]
    let onChoose: (String) -> Void

    var body: some View {
        VStack(spacing: 14) {
            VStack(spacing: 4) {
                Text(ProfileChat.askTitle).font(.headline).foregroundStyle(Theme.strong)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("profileAsk.title")
                Text(ProfileChat.askDescription).font(.subheadline).foregroundStyle(Theme.muted)
            }
            .multilineTextAlignment(.center)
            .padding(.top, 22)
            VStack(spacing: 0) {
                ForEach(Array(candidates.enumerated()), id: \.element) { index, name in
                    if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 62) }
                    let p = store.profile(named: name)
                    ProfileChoiceRow(title: ProfileChat.displayName(name, profiles: store.profiles),
                                     subtitle: p.flatMap { $0.description.isEmpty ? nil : $0.description },
                                     identifier: "profileAsk.row.\(name)") {
                        ProfileAvatarView(name: name, size: 36)
                    } action: { onChoose(name) }
                }
            }
            .themeCard()
            Spacer(minLength: 0)
        }
        .padding(.horizontal)
        .background(Theme.bg)
        .interactiveDismissDisabled()
    }

    /// 제목·설명과 줄 수에 맞춘 시트 높이.
    static func height(for count: Int) -> CGFloat { 120 + CGFloat(count) * 57 + 24 }
}

// MARK: - 자동 연결 알약

/// `<표시 이름> 프로필로 연결` + `되돌리기`. 화면 위 가운데의 캡슐.
struct ProfileRouteBanner: View {
    @Environment(ChatStore.self) private var store
    let profile: String
    var undoing = false
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            ProfileAvatarView(name: profile, size: 22)
            Text(ProfileChat.autoRouteText(profile, profiles: store.profiles))
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.strong)
                .lineLimit(1)
            Button(ProfileChat.undoTitle, action: onUndo)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .disabled(undoing)
                .frame(minHeight: 44)
                .accessibilityIdentifier("profileRoute.undo")
        }
        .padding(.leading, 8)
        .padding(.trailing, 14)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.surfaceBorder, lineWidth: 1))
        .shadow(color: Theme.strong.opacity(0.08), radius: 8, y: 3)
        .padding(.top, 6)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("profileRoute.banner")
    }
}

// MARK: - 대화 제목 아래 프로필 줄

/// 기존 대화 제목 아래의 작은 줄: 아이콘 + 표시 이름(보관한 대화면 ` · 보관됨`).
struct ProfileTitleLine: View {
    @Environment(ChatStore.self) private var store
    let profile: String
    var archived = false

    var body: some View {
        let name = ProfileChat.displayName(profile, profiles: store.profiles)
        HStack(spacing: 4) {
            ProfileAvatarView(name: profile, size: 13)
            Text(ProfileChat.titleLineText(name, archived: archived))
                .font(.caption2)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("프로필 \(ProfileChat.titleLineText(name, archived: archived))")
        .accessibilityIdentifier("chat.profileLine")
    }
}

// MARK: - 읽기 전용 안내

/// 프로필을 쓸 수 없는 대화의 입력창 자리: 보낼 수 없다는 안내 한 줄.
struct ProfileUnavailableBar: View {
    let text: String
    /// 넓은 화면 오른쪽 칸이면 입력창과 같은 최대 폭.
    @Environment(\.chatReadableWidth) private var readableWidth

    var body: some View {
        Label(text, systemImage: "nosign")
            .font(.subheadline.weight(.medium))
            .foregroundStyle(Theme.warn)
            .frame(maxWidth: .infinity, minHeight: 52)
            .composerContainer()
            .padding(.horizontal)
            .chatReadableWidth(readableWidth)
            .padding(.vertical, 8)
            .background(Theme.bg)
            .accessibilityIdentifier("chat.profileUnavailable")
    }
}

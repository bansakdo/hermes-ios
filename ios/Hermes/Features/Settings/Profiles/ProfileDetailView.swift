// 구현 목적: 설정 › 프로필 상세(시안 2, 9). 동작(모델·성격·도구)·정보·상태를 보이고, 모델·성격·표시 이름·설명은 눌러서 편집한다
// (모델은 시트, 성격·정보는 화면). 도구는 읽기 전용 목록 시트. 저장 알림은 맨 위에 한 줄로 뜬다. 끄기·켜기(확인 시트는 끄기만)와 맨 아래 삭제 행(시안 7·9)이 있다.
// M13(시안 6): 머리에 프로필 아이콘과 `아이콘 바꾸기`(아이콘 편집 시트), `앱 대화` 섹션(앱에서 대화 허용·자동 연결 후보),
// 정보 섹션의 `설명 자동 생성`. 아이콘·앱 대화가 바뀌면 ChatStore의 프로필 목록을 다시 받아 새 대화 고르기·아이콘이 같은 값을 보인다.
import SwiftUI

struct ProfileDetailView: View {
    let api: HermesAPI
    let profile: ProfileSummary
    /// 프로필을 지운 뒤(시트가 닫히고 상세가 내려간 다음) 목록 쪽 처리. nil이면 아무것도 안 한다.
    var onDeleted: ((String, Bool) -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(ChatStore.self) private var chatStore
    @State private var editor: ProfileEditor
    @State private var showTools = false
    @State private var showModel = false
    @State private var showSoul = false
    @State private var showMemory = false
    @State private var showMeta = false
    @State private var confirmPark = false
    @State private var showDelete = false
    @State private var showIcon = false

    /// onChange: 저장·다시 불러오기로 상세가 바뀔 때 목록 쪽에도 알린다.
    init(api: HermesAPI, profile: ProfileSummary, onChange: ((ProfileDetail) -> Void)? = nil,
         onDeleted: ((String, Bool) -> Void)? = nil) {
        self.api = api
        self.profile = profile
        self.onDeleted = onDeleted
        let editor = ProfileEditor(api: api, name: profile.name)
        editor.onChange = onChange
        _editor = State(initialValue: editor)
    }

    private var detail: ProfileDetail? { editor.detail }
    private var loadFailed: Bool { editor.loadFailed }
    private var summary: ProfileSummary { detail?.summary ?? profile }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                if let notice = editor.notice {
                    ProfileNoticeBanner(notice: notice) { Task { await editor.reload() } }
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                }
                if let detail {
                    if ProfilePresentation.showsAppChat(detail.summary) { appChatSection(detail) }
                    section("동작") { actions(detail) }
                    section("정보") { info(detail) }
                    if ProfilePresentation.showsDescribe(detail.summary) {
                        footnote(ProfilePresentation.describeNote)
                    }
                    section("상태") { stateGrid(detail) }
                    parkControl(detail)
                    deleteRow
                } else if loadFailed {
                    VStack(spacing: 12) {
                        Text("불러오기 실패 · 서버 연결 확인 필요")
                            .font(.footnote)
                            .foregroundStyle(Theme.warn)
                        Button("다시 불러오기") { Task { await editor.load() } }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 40)
                } else {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                }
            }
            .padding(.bottom, 110)  // 떠 있는 탭 바 위로 마지막 행이 다 올라오게
        }
        .background(Theme.bg)
        .navigationTitle(ProfilePresentation.title(summary))
        .navigationBarTitleDisplayMode(.inline)
        .task { await editor.load() }
        .sheet(isPresented: $showTools) {
            if let detail { ProfileToolsSheet(detail: detail) }
        }
        .sheet(isPresented: $showModel) {
            ProfileModelSheet(editor: editor).presentationDetents([.medium, .large]).presentationDragIndicator(.visible)
        }
        .navigationDestination(isPresented: $showSoul) {
            ProfileSoulEditor(editor: editor, title: "성격")
        }
        .navigationDestination(isPresented: $showMemory) {
            ProfileMemoryView(api: api, profile: summary.name, displayName: ProfilePresentation.title(summary))
        }
        // 기억 스위치는 config.yaml에 쓰여 프로필 etag·기억 용량이 바뀐다: 돌아오면 새로 받아 다음 저장이 `다른 곳에서 바뀜`이 되지 않게.
        .onChange(of: showMemory) { _, shown in
            if !shown { Task { await editor.load() } }
        }
        .sheet(isPresented: $showDelete) {
            DeleteProfileSheet(api: api, profile: summary, ownGatewayRunning: editor.ownGatewayRunning) { outcome in
                guard case .deleted(let settling) = outcome else { return }
                onDeleted?(summary.name, settling)
                dismiss()
            }
        }
        .confirmationDialog("프로필 끄기", isPresented: $confirmPark, titleVisibility: .visible) {
            Button("끄기") { Task { await editor.park() } }
                .accessibilityIdentifier("profile.park.confirm")
            Button("취소", role: .cancel) {}
        } message: {
            Text(ProfilePresentation.parkConfirmText)
        }
        .navigationDestination(isPresented: $showMeta) {
            ProfileMetaEditor(editor: editor)
        }
        .sheet(isPresented: $showIcon) {
            ProfileIconEditor(editor: editor)
        }
        .confirmationDialog("직접 쓴 설명이 있음", isPresented: overwritePrompt, titleVisibility: .visible) {
            Button("자동 생성으로 바꾸기") { Task { await editor.describe(overwrite: true) } }
                .accessibilityIdentifier("profile.describe.overwrite")
            Button("취소", role: .cancel) {}
        }
        // 아이콘·앱 대화가 바뀌면(첫 불러오기는 빼고) 채팅 쪽 프로필 목록도 새로 받는다: 새 대화 고르기·채팅 목록 아이콘이 같은 값을 보인다.
        .onChange(of: editor.detail?.summary.icon) { old, _ in
            guard old != nil else { return }
            chatStore.avatars.invalidate(name: profile.name)
            Task { await chatStore.loadProfiles() }
        }
        .onChange(of: editor.detail?.summary.appChat) { old, _ in
            guard old != nil else { return }
            Task { await chatStore.loadProfiles() }
        }
    }

    private var overwritePrompt: Binding<Bool> {
        Binding { editor.overwritePrompt } set: { editor.overwritePrompt = $0 }
    }

    private var header: some View {
        HStack(spacing: 14) {
            ProfileAvatarView(profile: summary, size: 64)
            VStack(alignment: .leading, spacing: 2) {
                Text(ProfilePresentation.title(summary))
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(Theme.strong)
                    .lineLimit(2)
                Text(subtitle)
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(2)
                if detail.map({ ProfilePresentation.showsIconEditing($0.summary) }) == true {
                    Button("아이콘 바꾸기") { showIcon = true }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(minHeight: 32)
                        .contentShape(Rectangle())
                        .accessibilityIdentifier("profile.changeIcon")
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24)
        .padding(.top, 6)
    }

    /// 머리 아래 작은 줄: 영문 이름(표시 이름과 같으면 설명). M13 머리는 시안 6처럼 영문 이름만 보인다.
    private var subtitle: String {
        ProfilePresentation.slug(summary) ?? summary.description
    }

    private func footnote(_ text: String) -> some View {
        Text(text)
            .font(.footnote)
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 24)
            .padding(.top, 8)
    }

    // MARK: 앱 대화(M13 시안 6)

    private func appChatSection(_ d: ProfileDetail) -> some View {
        let chat = editor.appChat ?? ProfileAppChat(enabled: false, autoRoute: false)
        let guidance = ProfilePresentation.appChatGuidance(d.summary)
        let locked = guidance != nil || editor.appChatSaving
        return VStack(alignment: .leading, spacing: 0) {
            section("앱 대화") {
                VStack(spacing: 0) {
                    toggleRow("앱에서 대화 허용", isOn: chat.enabled, id: "profile.appChat") { on in
                        Task { await editor.setAppChat(enabled: on, autoRoute: on && chat.autoRoute) }
                    }
                    .disabled(locked)
                    Divider().overlay(Theme.hairline).padding(.leading, 16)
                    toggleRow("자동 연결 후보", isOn: chat.autoRoute, id: "profile.autoRoute") { on in
                        Task { await editor.setAppChat(enabled: true, autoRoute: on) }
                    }
                    .disabled(locked || !chat.enabled)
                }
                .themeCard()
                .padding(.horizontal, 16)
            }
            footnote(ProfilePresentation.appChatNote)
            if let guidance {
                footnote(guidance).accessibilityIdentifier("profile.appChat.guidance")
            }
            if editor.restartPending {
                Text(ProfileEditor.restartText)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                    .padding(.horizontal, 24)
                    .padding(.top, 6)
                    .accessibilityIdentifier("profile.appChat.restart")
            }
        }
    }

    private func toggleRow(_ title: String, isOn: Bool, id: String, set: @escaping (Bool) -> Void) -> some View {
        Toggle(isOn: Binding { isOn } set: { set($0) }) {
            Text(title).foregroundStyle(Theme.strong)
        }
        .tint(Theme.accent)
        .font(.system(size: 16))
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .accessibilityIdentifier(id)
    }

    private func section<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel(title).padding(.horizontal, 24)
            content()
        }
        .padding(.top, 20)
    }

    private func actions(_ d: ProfileDetail) -> some View {
        VStack(spacing: 0) {
            Button { showModel = true } label: {
                valueRow(icon: "cpu", title: "모델", badge: "다음 턴부터",
                         value: ProfilePresentation.modelLine(model: d.summary.model, effort: d.reasoningEffort), chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.model")
            Divider().overlay(Theme.hairline).padding(.leading, 48)
            Button { showSoul = true } label: {
                valueRow(icon: "heart", title: "성격", badge: "새 대화부터",
                         value: ProfilePresentation.byteText(d.soulBytes), chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.soul")
            Divider().overlay(Theme.hairline).padding(.leading, 48)
            Button { showMemory = true } label: {
                valueRow(icon: "brain", title: "기억", badge: "새 대화부터",
                         value: ProfilePresentation.byteText(d.memoryBytes), chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.memory")
            Divider().overlay(Theme.hairline).padding(.leading, 48)
            Button { showTools = true } label: {
                valueRow(icon: "wrench", title: "도구", value: "\(d.toolsets.count)개", chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.tools")
        }
        .themeCard()
        .padding(.horizontal, 16)
    }

    private func info(_ d: ProfileDetail) -> some View {
        VStack(spacing: 0) {
            Button { showMeta = true } label: {
                valueRow(icon: nil, title: "표시 이름", value: d.summary.displayName.isEmpty ? "없음" : d.summary.displayName,
                         chevron: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("profile.displayName")
            Divider().overlay(Theme.hairline).padding(.leading, 16)
            if editor.describeInProgress {
                // 생성 중에는 누를 수 없다(정보 저장도 서버가 거절한다).
                progressRow(title: "설명", status: "설명 생성 중")
            } else {
                Button { showMeta = true } label: {
                    valueRow(icon: nil, title: "설명", value: d.summary.description.isEmpty ? "없음" : d.summary.description,
                             chevron: true)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("profile.description")
            }
            if ProfilePresentation.showsDescribe(d.summary) {
                Divider().overlay(Theme.hairline).padding(.leading, 16)
                Button { Task { await editor.describe() } } label: {
                    Text("설명 자동 생성")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(editor.describeInProgress)
                .opacity(editor.describeInProgress ? 0.4 : 1)
                .accessibilityIdentifier("profile.describe")
            }
        }
        .themeCard()
        .padding(.horizontal, 16)
    }

    private func stateGrid(_ d: ProfileDetail) -> some View {
        let cells = ProfilePresentation.stateCells(d)
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible())], spacing: 10) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                VStack(alignment: .leading, spacing: 2) {
                    Text(cell.title)
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(cell.isWarn ? Theme.warn : Theme.strong)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    Text(cell.caption)
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
                .themeCard()
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 20)
    }

    /// 맨 아래 `프로필 삭제` 행(빨강). 누르면 삭제 확인 시트.
    private var deleteRow: some View {
        Button { showDelete = true } label: {
            Text("프로필 삭제")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Theme.destructive)
                .frame(maxWidth: .infinity, minHeight: 48)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .themeCard()
        .padding(.horizontal, 16)
        .padding(.top, 18)
        .accessibilityIdentifier("profile.delete")
    }

    /// 프로필 끄기·켜기 행. 끌 수 없는 프로필(default·별도 게이트웨이·자체 게이트웨이 실행 중)은 버튼 대신 안내 문구.
    @ViewBuilder
    private func parkControl(_ d: ProfileDetail) -> some View {
        if let guidance = ProfilePresentation.parkGuidance(d.summary, ownGatewayRunning: editor.ownGatewayRunning) {
            Text(guidance)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 24)
                .padding(.top, 12)
                .accessibilityIdentifier("profile.park.guidance")
        } else {
            let parked = d.summary.parked
            Button {
                if parked { Task { await editor.unpark() } } else { confirmPark = true }
            } label: {
                Text(parked ? "프로필 켜기" : "프로필 끄기")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(parked ? Theme.accent : Theme.warn)
                    .frame(maxWidth: .infinity, minHeight: 48)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(editor.parking)
            .themeCard()
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .accessibilityIdentifier(parked ? "profile.unpark" : "profile.park")
        }
    }

    /// 설명 생성 중: 값 자리에 진행 표시와 상태 문구.
    private func progressRow(title: String, status: String) -> some View {
        HStack(spacing: 10) {
            Text(title).foregroundStyle(Theme.strong)
            Spacer(minLength: 12)
            ProgressView().controlSize(.small).tint(Theme.muted)
            Text(status).foregroundStyle(Theme.muted).lineLimit(1)
        }
        .font(.system(size: 16))
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("profile.describe.progress")
    }

    private func valueRow(icon: String?, title: String, badge: String? = nil, value: String,
                          chevron: Bool = false) -> some View {
        HStack(spacing: 10) {
            if let icon {
                Image(systemName: icon).foregroundStyle(Theme.muted).frame(width: 24)
            }
            Text(title).foregroundStyle(Theme.strong)
            if let badge {
                Text(badge)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.muted)
                    .padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Theme.chip, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
            Spacer(minLength: 12)
            Text(value)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if chevron {
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
            }
        }
        .font(.system(size: 16))
        .padding(.horizontal, 16)
        .frame(minHeight: 48)
        .contentShape(Rectangle())
    }
}

/// 도구 목록 시트(읽기 전용): 프로필이 쓰는 도구 묶음 이름과 기준 플랫폼.
struct ProfileToolsSheet: View {
    let detail: ProfileDetail
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(detail.toolsets, id: \.self) { name in
                        Text(name).foregroundStyle(Theme.strong)
                            .listRowBackground(Theme.surface)
                    }
                } footer: {
                    Text(ProfilePresentation.toolsetsBasis(detail.toolsetsPlatform))
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.bg)
            .overlay {
                if detail.toolsets.isEmpty { ContentUnavailableView("도구 없음", systemImage: "wrench") }
            }
            .navigationTitle("도구")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(placement: .confirmationAction, label: "닫기") { dismiss() }
            }
        }
        .presentationDetents([.medium, .large])
        .accessibilityIdentifier("profile.toolsSheet")
    }
}

// 구현 목적: 설정 › 프로필 목록(시안 1). 줄마다 프로필 아이콘(M13)·표시 이름·영문 이름·설명·모델과 배지를 보이고 상세로 간다.
import SwiftUI

struct ProfilesView: View {
    let api: HermesAPI
    @State private var store: ProfilesStore
    @State private var showNew = false
    /// 방금 만든 프로필. 목록 위에 상세를 올린다.
    @State private var created: ProfileSummary?

    init(api: HermesAPI) {
        self.api = api
        _store = State(initialValue: ProfilesStore(api: api))
    }

    private func deleted(_ name: String, settling: Bool) {
        Task { await store.deleted(name: name, settling: settling) }
    }

    var body: some View {
        ScrollView {
            if store.loaded {
                VStack(alignment: .leading, spacing: 8) {
                    if let notice = store.notice {
                        ProfileNoticeBanner(notice: notice) {}
                            .padding(.horizontal, 16)
                    }
                    Text(ProfilePresentation.listHeader(store.profiles))
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 20)
                        .accessibilityIdentifier("profiles.header")
                    VStack(spacing: 0) {
                        ForEach(Array(store.profiles.enumerated()), id: \.element.id) { index, profile in
                            if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 66) }
                            NavigationLink {
                                ProfileDetailView(api: api, profile: profile, onChange: { store.apply($0.summary) },
                                                  onDeleted: deleted)
                            } label: {
                                ProfileRow(profile: profile)
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("profiles.row.\(profile.name)")
                        }
                    }
                    .themeCard()
                    .padding(.horizontal, 16)
                }
                .padding(.top, 8)
            }
        }
        .background(Theme.bg)
        .overlay {
            if !store.loaded {
                if store.loadFailed {
                    ContentUnavailableView {
                        Label("불러오기 실패", systemImage: "wifi.exclamationmark")
                    } description: {
                        Text("서버 연결 확인 필요")
                    } actions: {
                        Button("다시 불러오기") { Task { await store.refresh() } }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .navigationTitle("프로필")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { showNew = true } label: { Image(systemName: "plus") }
                    .disabled(!store.loaded)
                    .accessibilityLabel("새 프로필")
                    .accessibilityIdentifier("profiles.new")
            }
        }
        .sheet(isPresented: $showNew) {
            NewProfileView(api: api, profiles: store.profiles) { detail in
                created = detail.summary
                Task { await store.refresh() }
            }
        }
        .navigationDestination(item: $created) { profile in
            ProfileDetailView(api: api, profile: profile, onChange: { store.apply($0.summary) }, onDeleted: deleted)
        }
        .task { await store.refresh() }
        .refreshable { await store.refresh() }
    }
}

struct ProfileBadgeView: View {
    let badge: ProfileBadge

    var body: some View {
        Text(badge.text)
            .font(.system(size: 11, weight: .bold))
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .foregroundStyle(foreground)
            .background(background, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private var foreground: Color {
        switch badge.tone {
        case .accent: Theme.accent
        case .warn: Theme.warn
        case .plain: Theme.muted
        }
    }

    private var background: Color {
        switch badge.tone {
        case .accent: Theme.accent.opacity(0.14)
        case .warn: Theme.warn.opacity(0.14)
        case .plain: Theme.chip
        }
    }
}

private struct ProfileRow: View {
    let profile: ProfileSummary

    var body: some View {
        HStack(spacing: 12) {
            ProfileAvatarView(profile: profile, size: 38)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ProfilePresentation.title(profile))
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                    if let slug = ProfilePresentation.slug(profile) {
                        Text(slug)
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                }
                if !profile.description.isEmpty {
                    Text(profile.description)
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
                HStack(spacing: 6) {
                    Text(ProfilePresentation.modelLine(model: profile.model, effort: nil))
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                    ForEach(ProfileBadges.for(profile), id: \.text) { ProfileBadgeView(badge: $0) }
                }
                .padding(.top, 1)
            }
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.muted)
        }
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .padding(.vertical, 10)
        .frame(minHeight: 66)
        .contentShape(Rectangle())
    }
}

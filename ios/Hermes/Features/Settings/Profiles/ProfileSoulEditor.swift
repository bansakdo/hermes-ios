// 구현 목적: 프로필 성격(SOUL.md) 전문 편집(시안 3). 크기는 바이트로 세고 64KB를 넘으면 저장을 막는다.
import SwiftUI

struct ProfileSoulEditor: View {
    let editor: ProfileEditor
    let title: String
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var original = ""
    @State private var loaded = false
    @State private var started = false
    @State private var loadFailed = false
    @State private var confirmLeave = false
    @State private var confirmReload = false

    private var tooLarge: Bool { ProfileEditor.soulTooLarge(text) }
    private var hasChanges: Bool { loaded && text != original }
    private var canSave: Bool { hasChanges && !tooLarge && !editor.saving }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("SOUL.md · \(editor.name)")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.label)
                .padding(.horizontal, 20)
            if let notice = editor.notice {
                ProfileNoticeBanner(notice: notice) {
                    if hasChanges { confirmReload = true } else { Task { await reload() } }
                }
                    .padding(.horizontal, 16)
            }
            if loaded {
                TextEditor(text: $text)
                    .font(.system(size: 15, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .padding(.horizontal, 16)
                    .accessibilityLabel("성격")
                    .accessibilityIdentifier("profile.soul.text")
                HStack {
                    Text("저장하면 새 대화부터 반영. 진행 중인 대화는 이전 성격 유지.")
                    Spacer(minLength: 8)
                    Text("\(ProfilePresentation.byteText(text.utf8.count)) / 64KB")
                        .foregroundStyle(tooLarge ? Theme.warn : Theme.muted)
                        .accessibilityIdentifier("profile.soul.size")
                }
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 20)
            } else if loadFailed {
                VStack(spacing: 12) {
                    Text("불러오기 실패 · 서버 연결 확인 필요").font(.footnote).foregroundStyle(Theme.warn)
                    Button("다시 불러오기") { Task { await reload() } }.buttonStyle(SecondaryCapsuleButtonStyle())
                }
                .frame(maxWidth: .infinity).padding(.top, 40)
            } else {
                ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .padding(.top, 6)
        .background(Theme.bg)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        // 저장하지 않은 수정이 있으면 기본 뒤로 가기(와 스와이프)를 막고 확인을 거친다.
        .navigationBarBackButtonHidden(hasChanges)
        .toolbar {
            if hasChanges {
                ToolbarItem(placement: .topBarLeading) {
                    Button { confirmLeave = true } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("뒤로")
                        .accessibilityIdentifier("profile.soul.back")
                }
            }
            ConfirmToolbarItem(identifier: "profile.soul.save", disabled: !canSave) {
                Task { if await editor.saveSoul(text) { dismiss() } }
            }
        }
        .confirmationDialog("저장하지 않은 변경", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("저장") { Task { if canSave, await editor.saveSoul(text) { dismiss() } } }
            Button("버리기") { dismiss() }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("내 수정 버리고 다시 불러오기", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("내 수정 버리고 다시 불러오기") { Task { await reload() } }
            Button("취소", role: .cancel) {}
        }
        .task {
            // 첫 표시에서만: 탭 전환·딥링크·터미널 복귀로 다시 나타나도 쓰던 글과 충돌 알림을 건드리지 않는다.
            guard !started else { return }
            started = true
            editor.clearNotice()
            await load()
        }
    }

    private func load() async {
        loadFailed = false
        if let soul = await editor.loadSoul() {
            text = soul
            original = soul
            loaded = true
        } else if !loaded {
            loadFailed = true
        }
    }

    /// 충돌 뒤 다시 불러오기: 상세와 성격을 새로 받아 편집 중이던 글을 서버 값으로 바꾼다.
    private func reload() async {
        _ = await editor.reload()
        loaded = false
        await load()
    }
}

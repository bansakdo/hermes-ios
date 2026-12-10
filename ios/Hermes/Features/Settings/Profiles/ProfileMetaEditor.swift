// 구현 목적: 프로필 표시 이름·설명 편집. 영문 이름(slug)은 바꿀 수 없어 보이기만 한다.
import SwiftUI

struct ProfileMetaEditor: View {
    let editor: ProfileEditor
    @Environment(\.dismiss) private var dismiss
    @State private var displayName = ""
    @State private var description = ""
    @State private var started = false
    @State private var confirmLeave = false
    @State private var confirmReload = false

    private var changed: Bool {
        guard let s = editor.detail?.summary else { return false }
        return displayName.trimmingCharacters(in: .whitespacesAndNewlines) != s.displayName
            || description.trimmingCharacters(in: .whitespacesAndNewlines) != s.description
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                if let notice = editor.notice {
                    ProfileNoticeBanner(notice: notice) {
                        if changed { confirmReload = true } else { Task { await reload() } }
                    }
                }
                SectionLabel("표시 이름")
                TextField(editor.name, text: $displayName)
                    .field()
                    .accessibilityIdentifier("profile.meta.displayName")
                SectionLabel("설명").padding(.top, 12)
                TextField("무엇을 하는 프로필인지", text: $description, axis: .vertical)
                    .lineLimit(1...4)
                    .field()
                    .accessibilityIdentifier("profile.meta.description")
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
        }
        .background(Theme.bg)
        .navigationTitle("정보")
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(changed)
        .toolbar {
            if changed {
                ToolbarItem(placement: .topBarLeading) {
                    Button { confirmLeave = true } label: { Image(systemName: "chevron.left") }
                        .accessibilityLabel("뒤로")
                        .accessibilityIdentifier("profile.meta.back")
                }
            }
            ConfirmToolbarItem(identifier: "profile.meta.save", disabled: !changed || editor.saving) {
                Task { if await editor.saveMeta(displayName: displayName, description: description) { dismiss() } }
            }
        }
        .confirmationDialog("저장하지 않은 변경", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("저장") {
                Task { if await editor.saveMeta(displayName: displayName, description: description) { dismiss() } }
            }
            Button("버리기") { dismiss() }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("내 수정 버리고 다시 불러오기", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("내 수정 버리고 다시 불러오기") { Task { await reload() } }
            Button("취소", role: .cancel) {}
        }
        .onAppear {
            editor.clearNotice()
            fill()
        }
    }

    private func fill() {
        guard !started, let s = editor.detail?.summary else { return }
        started = true
        displayName = s.displayName
        description = s.description
    }

    private func reload() async {
        _ = await editor.reload()
        started = false
        fill()
    }
}

private extension View {
    func field() -> some View {
        self.font(.system(size: 16))
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 14)
            .frame(minHeight: 48, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

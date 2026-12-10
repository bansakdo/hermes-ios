// 구현 목적: 기억 항목 추가·수정 시트. 여러 줄 입력, 저장 뒤 합친 글자 수 표시(한도 초과면 warn + 저장 비활성),
// 나에 대한 정보는 적용 범위(이 프로필만·모든 프로필) 선택.
import SwiftUI

struct MemoryEntryEditor: View {
    /// original이 nil이면 추가.
    struct Subject: Identifiable {
        let target: MemoryTarget
        let original: String?
        var id: String { target.rawValue + "\u{1}" + (original ?? "") }
    }

    let store: ProfileMemoryStore
    let subject: Subject
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var allProfiles = false
    @State private var saving = false

    init(store: ProfileMemoryStore, subject: Subject) {
        self.store = store
        self.subject = subject
        _text = State(initialValue: subject.original ?? "")
    }

    private var state: MemoryTargetState? { store.memory?.targets[subject.target] }
    private var trimmed: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var projected: Int {
        guard let state else { return 0 }
        return MemoryPresentation.projectedChars(state: state, replacing: subject.original, with: text)
    }
    private var overLimit: Bool { state.map { projected > $0.limit } ?? false }
    private var canSave: Bool { !trimmed.isEmpty && trimmed != subject.original && !overLimit && !saving && state != nil }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 10) {
                TextEditor(text: $text)
                    .font(.system(size: 16))
                    .foregroundStyle(Theme.text)
                    .scrollContentBackground(.hidden)
                    .padding(10)
                    .frame(minHeight: 140, maxHeight: 220)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .accessibilityLabel(subject.target.title)
                    .accessibilityIdentifier("memory.editor.text")
                HStack {
                    if let notice = store.notice {
                        Text(notice.text).foregroundStyle(notice.isError ? Theme.warn : Theme.accent).accessibilityIdentifier("memory.editor.notice")
                    }
                    Spacer(minLength: 8)
                    if let state {
                        Text(MemoryPresentation.countText(projected, limit: state.limit))
                            .foregroundStyle(overLimit ? Theme.warn : Theme.muted)
                            .accessibilityIdentifier("memory.editor.count")
                    }
                }
                .font(.footnote)
                if subject.target == .user {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("적용 범위").font(.footnote.weight(.semibold)).foregroundStyle(Theme.label)
                        Picker("적용 범위", selection: $allProfiles) {
                            Text("이 프로필만").tag(false)
                            Text("모든 프로필").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("memory.editor.scope")
                    }
                    .padding(.top, 4)
                }
                Spacer(minLength: 0)
            }
            .padding(16)
            .background(Theme.bg)
            .navigationTitle("\(subject.target.title) · \(subject.original == nil ? "추가" : "수정")")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(identifier: "memory.editor.cancel") { dismiss() }
                ConfirmToolbarItem(identifier: "memory.editor.save", disabled: !canSave) { save() }
            }
            .onAppear { store.notice = nil }
        }
        .presentationDetents([.medium, .large])
    }

    private func save() {
        saving = true
        Task {
            let ok: Bool
            if let original = subject.original {
                ok = await store.replace(subject.target, old: original, content: trimmed, allProfiles: allProfiles)
            } else {
                ok = await store.add(subject.target, content: trimmed, allProfiles: allProfiles)
            }
            saving = false
            if ok { dismiss() }
        }
    }
}

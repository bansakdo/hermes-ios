// 구현 목적: 프로필 기억 화면(M15). 나에 대한 정보·메모 두 섹션의 항목 보기·추가·수정·삭제, 대화에 넣기 토글, 기억 저장 전 승인 토글,
// 맨 위 승인 대기 진입. 글자 수·문구 계산은 MemoryPresentation, 저장은 ProfileMemoryStore가 맡는다.
import SwiftUI

struct ProfileMemoryView: View {
    let profile: String
    let displayName: String
    @Environment(InboxStore.self) private var inbox
    @State private var store: ProfileMemoryStore
    @State private var editing: MemoryEntryEditor.Subject?
    @State private var deleting: Deletion?
    @State private var showPending = false

    struct Deletion: Identifiable {
        let target: MemoryTarget
        let entry: String
        var id: String { target.rawValue + "\u{1}" + entry }
    }

    init(api: HermesAPI, profile: String, displayName: String) {
        self.profile = profile
        self.displayName = displayName
        _store = State(initialValue: ProfileMemoryStore(api: api, profile: profile))
    }

    private var pendingCount: Int { inbox.openMemoryPrompts(profile: profile).count }

    var body: some View {
        List {
            if let notice = store.notice {
                ProfileNoticeBanner(notice: .memory(notice.text, ok: !notice.isError)) { }
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .accessibilityIdentifier("memory.notice")
            }
            if store.unsupported {
                Text("기억 기능 사용 불가")
                    .font(.footnote)
                    .foregroundStyle(Theme.warn)
                    .accessibilityIdentifier("memory.unsupported")
                    .listRowBackground(Color.clear)
            } else if let memory = store.memory {
                if pendingCount > 0 { pendingRow }
                ForEach(MemoryTarget.allCases, id: \.self) { target in
                    targetSection(target, state: memory.targets[target])
                }
                approvalSection(memory)
            } else if store.loadFailed {
                VStack(spacing: 12) {
                    Text("불러오기 실패 · 서버 연결 확인 필요").font(.footnote).foregroundStyle(Theme.warn)
                    Button("다시 불러오기") { Task { await store.load() } }.buttonStyle(SecondaryCapsuleButtonStyle())
                }
                .frame(maxWidth: .infinity)
                .listRowBackground(Color.clear)
            } else {
                ProgressView().frame(maxWidth: .infinity).listRowBackground(Color.clear)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .background(Theme.bg)
        .navigationTitle("기억 · \(displayName)")
        .navigationBarTitleDisplayMode(.inline)
        .task { await store.load() }
        .sheet(item: $editing) { subject in
            MemoryEntryEditor(store: store, subject: subject)
        }
        .sheet(isPresented: $showPending, onDismiss: { Task { await store.load() } }) {
            MemoryPendingSheet(profile: profile, displayName: displayName)
        }
        .confirmationDialog("이 항목 삭제", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            titleVisibility: .visible, presenting: deleting) { d in
            if d.target == .user {
                Button("이 프로필에서 삭제", role: .destructive) { remove(d, all: false) }
                    .accessibilityIdentifier("memory.delete.profile")
                Button("모든 프로필에서 삭제", role: .destructive) { remove(d, all: true) }
                    .accessibilityIdentifier("memory.delete.all")
            } else {
                Button("삭제", role: .destructive) { remove(d, all: false) }
                    .accessibilityIdentifier("memory.delete.confirm")
            }
            Button("취소", role: .cancel) {}
        } message: { d in
            Text(d.entry).lineLimit(3)
        }
    }

    private func remove(_ d: Deletion, all: Bool) {
        Task { _ = await store.remove(d.target, old: d.entry, allProfiles: all) }
    }

    private var pendingRow: some View {
        Section {
            Button { showPending = true } label: {
                HStack {
                    Text("승인 대기 \(pendingCount)건").foregroundStyle(Theme.strong)
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("memory.pending")
            .listRowBackground(Theme.surface)
        }
    }

    private func targetSection(_ target: MemoryTarget, state: MemoryTargetState) -> some View {
        Section {
            Toggle(isOn: Binding(get: { state.enabled }, set: { on in Task { await store.setEnabled(target, on) } })) {
                Text("대화에 넣기").foregroundStyle(Theme.strong)
            }
            .tint(Theme.accent)
            .frame(minHeight: 44)
            .accessibilityIdentifier("memory.enabled.\(target.rawValue)")
            .listRowBackground(Theme.surface)
            if !state.enabled {
                Text("대화에 안 들어감")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("memory.disabled.\(target.rawValue)")
                    .listRowBackground(Theme.surface)
            }
            ForEach(Array(state.entries.enumerated()), id: \.offset) { index, entry in
                Button { editing = .init(target: target, original: entry) } label: {
                    Text(entry)
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.text)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("memory.entry.\(target.rawValue).\(index)")
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button(role: .destructive) { deleting = .init(target: target, entry: entry) } label: {
                        Label("삭제", systemImage: "trash")
                    }
                    .tint(Theme.destructive)
                }
                .listRowBackground(Theme.surface)
            }
            Button { editing = .init(target: target, original: nil) } label: {
                Text("+ 항목 추가")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("memory.add.\(target.rawValue)")
            .listRowBackground(Theme.surface)
        } header: {
            HStack {
                Text(target.title).font(.footnote.weight(.semibold)).foregroundStyle(Theme.label)
                Spacer()
                Text(MemoryPresentation.countText(state.chars, limit: state.limit))
                    .font(.footnote)
                    .foregroundStyle(state.chars > state.limit ? Theme.warn : Theme.muted)
            }
            .textCase(nil)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("memory.section.\(target.rawValue)")
        }
    }

    private func approvalSection(_ memory: ProfileMemory) -> some View {
        Section {
            Toggle(isOn: Binding(get: { memory.writeApproval }, set: { on in Task { await store.setWriteApproval(on) } })) {
                Text("기억 저장 전 승인").foregroundStyle(Theme.strong)
            }
            .tint(Theme.accent)
            .frame(minHeight: 44)
            .accessibilityIdentifier("memory.approval")
            .listRowBackground(Theme.surface)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("켜면 Hermes의 모든 기억 변경을 편지함에서 승인. 꺼도 기억 정리(수정·삭제) 요청은 편지함으로 옴.")
                Text("고친 내용은 새 대화부터 적용")
            }
            .font(.footnote)
            .foregroundStyle(Theme.muted)
        }
    }
}

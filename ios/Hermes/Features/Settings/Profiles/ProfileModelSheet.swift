// 구현 목적: 프로필 모델·추론 강도 선택 시트(시안 4). M8 대화 모델 시트의 모델 행(ModelDrillRow)·칩(EffortChips)을 그대로 쓰되
// 프로필은 항상 모델이 정해져 있어 `기본` 선택이 없다. 저장하면 다음 턴부터 반영된다.
import SwiftUI

struct ProfileModelSheet: View {
    let editor: ProfileEditor
    @Environment(\.dismiss) private var dismiss
    @State private var catalog: ModelCatalog?
    @State private var catalogFailed = false
    @State private var draft = ProfileModelDraft(model: nil, reasoning: nil)
    @State private var original = ProfileModelDraft(model: nil, reasoning: nil)
    @State private var confirmReload = false
    @State private var confirmLeave = false
    @State private var path: [ModelPickerRoute] = []

    private var selectedModel: CatalogModel? {
        guard let catalog, let ref = draft.model else { return nil }
        return catalog.providers.first(where: { $0.slug == ref.provider })?.models.first(where: { $0.id == ref.id })
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let notice = editor.notice {
                        ProfileNoticeBanner(notice: notice) {
                            if draft != original { confirmReload = true } else { Task { await reload() } }
                        }
                    }
                    if let catalog {
                        Text("모델").font(.footnote.weight(.semibold)).foregroundStyle(Theme.label)
                        ModelDrillRow(catalog: catalog, selected: draft.model, showsDefaultBadge: false, path: $path) { ref in
                            draft = draft.selecting(ref, in: catalog)
                        }
                        Text("추론 강도").font(.footnote.weight(.semibold)).foregroundStyle(Theme.label).padding(.top, 14)
                        if let model = selectedModel {
                            EffortChips(model: model, selection: $draft.reasoning, idPrefix: "profileModel.effort",
                                        defaultValue: model.defaultEffort, allowsDefault: false)
                        } else {
                            Text("모델 정보 없음").font(.subheadline).foregroundStyle(Theme.muted)
                        }
                        Text("다음 턴부터 반영. 재시작 필요 없음.").font(.footnote).foregroundStyle(Theme.muted).padding(.top, 4)
                    } else if catalogFailed {
                        VStack(spacing: 12) {
                            Text("불러오기 실패 · 서버 연결 확인 필요").font(.footnote).foregroundStyle(Theme.warn)
                            Button("다시 불러오기") { Task { await loadCatalog() } }.buttonStyle(SecondaryCapsuleButtonStyle())
                        }
                        .frame(maxWidth: .infinity).padding(.top, 40)
                    } else {
                        ProgressView().frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(.horizontal)
            }
            .background(Theme.bg)
            .navigationTitle("모델")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem { if draft != original { confirmLeave = true } else { dismiss() } }
            }
            .safeAreaInset(edge: .bottom) {
                Button { Task { if await editor.saveModel(draft) { dismiss() } } } label: {
                    Text("저장").font(.headline).frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(Theme.onPrimary)
                        .background(Theme.primary, in: RoundedRectangle(cornerRadius: 22))
                }
                .disabled(catalog == nil || draft == original || editor.saving)
                .opacity(catalog == nil || draft == original ? 0.4 : 1)
                .padding()
                .background(Theme.bg)
                .accessibilityIdentifier("profileModel.save")
            }
        }
        .interactiveDismissDisabled(draft != original)
        .confirmationDialog("저장하지 않은 변경", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("버리기") { dismiss() }
            Button("취소", role: .cancel) {}
        }
        .confirmationDialog("내 수정 버리고 다시 불러오기", isPresented: $confirmReload, titleVisibility: .visible) {
            Button("내 수정 버리고 다시 불러오기") { Task { await reload() } }
            Button("취소", role: .cancel) {}
        }
        .task {
            editor.clearNotice()
            await loadCatalog()
        }
    }

    private func loadCatalog() async {
        catalogFailed = false
        if let loaded = await editor.loadCatalog(), let detail = editor.detail {
            catalog = loaded
            original = ProfileModelDraft(detail: detail)
            draft = original
        } else if catalog == nil {
            catalogFailed = true
        }
    }

    private func reload() async {
        _ = await editor.reload()
        await loadCatalog()
    }
}

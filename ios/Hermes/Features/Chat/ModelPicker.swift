// 구현 목적: 대화별 모델·추론 강도 선택. 입력창 위 칩과 아래에서 올라오는 시트, 그리고 둘이 쓰는 순수 로직.
import SwiftUI

extension ModelCatalog {
    /// 기본 모델(공급자·모델이 모두 있을 때만).
    var defaultRef: ModelRef? {
        guard let provider = defaultModel.provider, let model = defaultModel.model else { return nil }
        return ModelRef(provider: provider, id: model)
    }

    /// 설정이 가리키는 모델(nil이면 기본 모델). 목록에 없으면 nil.
    func resolved(_ settings: ChatSettings) -> (ref: ModelRef, model: CatalogModel)? {
        guard let ref = settings.model ?? defaultRef,
              let model = providers.first(where: { $0.slug == ref.provider })?.models.first(where: { $0.id == ref.id })
        else { return nil }
        return (ref, model)
    }

    func isDefault(_ ref: ModelRef) -> Bool { ref == defaultRef }

    /// 모델을 바꾼 설정. 기본 모델을 고르면 nil(기본)로 두고, 새 모델이 지원하지 않는 추론 강도는 기본으로 되돌린다.
    func selecting(_ ref: ModelRef, in settings: ChatSettings) -> ChatSettings {
        var next = settings
        next.model = isDefault(ref) ? nil : ref
        if let reasoning = next.reasoning {
            let model = resolved(next)?.model
            if model == nil || model?.supportsReasoning == false || model?.efforts.contains(where: { $0.value == reasoning }) != true {
                next.reasoning = nil
            }
        }
        return next
    }
}

enum ModelChip {
    /// 칩의 두 부분. effort가 nil이면 모델 이름만(추론 강도를 지원하지 않는 모델).
    struct Parts: Equatable {
        let model: String
        let effort: String?
        /// 화면·VoiceOver에 쓰는 전체 문자열 `<모델> · <강도>`.
        var text: String { effort.map { "\(model) · \($0)" } ?? model }
        /// 모델 이름 뒤에 붙는, 줄이지 않는 부분.
        var suffix: String { effort.map { " · \($0)" } ?? "" }
    }

    /// 모델을 고르지 않았으면 기본 모델 이름(모르면 `기본`), 강도를 고르지 않았으면 기본 단계의 이름(모르면 `기본`).
    static func parts(settings: ChatSettings?, catalog: ModelCatalog?) -> Parts {
        let settings = settings ?? ChatSettings(model: nil, reasoning: nil)
        let name = settings.model?.id ?? catalog?.defaultModel.model ?? "기본"
        guard let catalog, let model = catalog.resolved(settings)?.model else {
            return Parts(model: name, effort: settings.reasoning)
        }
        guard model.supportsReasoning else { return Parts(model: name, effort: nil) }
        if let reasoning = settings.reasoning { return Parts(model: name, effort: reasoning) }
        let fallback = settings.model == nil ? catalog.defaultModel.reasoning : model.defaultEffort
        return Parts(model: name, effort: fallback ?? "기본")
    }

    /// `<모델> · <강도>`. 추론 강도를 지원하지 않는 모델은 모델 이름만.
    static func text(settings: ChatSettings?, catalog: ModelCatalog?) -> String {
        parts(settings: settings, catalog: catalog).text
    }

    /// 한 줄 칩의 너비 나누기(순수). 강도 쪽(` · 강도`와 화살표)은 늘 제 너비를 받고, 모델 이름은 남는 너비만 받는다
    /// (모자라면 가운데가 `…`로 줄어든다). 모델 이름은 minimumModel 아래로는 줄이지 않는다(그때는 칩이 넘친다고 알린다).
    static func widths(model: CGFloat, fixed: CGFloat, available: CGFloat?, minimumModel: CGFloat) -> (model: CGFloat, fixed: CGFloat) {
        guard let available, available.isFinite else { return (model, fixed) }
        let floor = min(model, minimumModel)
        return (min(model, max(floor, available - fixed)), fixed)
    }

    /// 모델 이름을 이 너비보다 짧게 줄이지 않는다(글자 높이의 배수라 글씨 크기를 따른다. 대략 `gpt…mini`).
    /// yields: 새 대화 칩 줄에서는 프로필 이름을 자르기 전에 모델 이름이 `…`만 남을 때까지 비켜 준다.
    static func minimumModelWidth(lineHeight: CGFloat, yields: Bool = false) -> CGFloat { lineHeight * (yields ? 1 : 3.5) }
}

/// 칩 안의 배치: [모델 이름(줄어듦)][` · 강도` + 화살표(줄지 않음)]를 한 줄로. ModelChip.widths를 그대로 따른다.
struct ModelChipLayout: Layout {
    var yields = false

    private func widths(_ subviews: Subviews, available: CGFloat?) -> (model: CGFloat, fixed: CGFloat, height: CGFloat) {
        let model = subviews[0].sizeThatFits(.unspecified)
        let fixed = subviews[1].sizeThatFits(.unspecified)
        let w = ModelChip.widths(model: model.width, fixed: fixed.width, available: available,
                                 minimumModel: ModelChip.minimumModelWidth(lineHeight: model.height, yields: yields))
        // 줄인 이름은 글자 경계에서 끊겨 받은 너비보다 좁을 수 있다: 실제 너비로 붙여 ` · 강도` 앞에 빈틈이 생기지 않게 한다.
        let shown = w.model < model.width
            ? min(w.model, subviews[0].sizeThatFits(ProposedViewSize(width: w.model, height: model.height)).width)
            : w.model
        return (shown, w.fixed, max(model.height, fixed.height))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return .zero }
        let w = widths(subviews, available: proposal.width)
        return CGSize(width: w.model + w.fixed, height: w.height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else { return }
        let w = widths(subviews, available: bounds.width)
        subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: w.model, height: w.height))
        subviews[1].place(at: CGPoint(x: bounds.minX + w.model, y: bounds.midY), anchor: .leading,
                          proposal: ProposedViewSize(width: w.fixed, height: w.height))
    }
}

enum ModelPickerDraft {
    /// 서버 값(incoming)이 들어왔을 때의 (draft, original). 사용자가 아직 아무것도 바꾸지 않았으면(draft == original)
    /// 둘 다 서버 값으로, 바꾸던 중이면 고른 값(draft)은 두고 비교 기준(original)만 서버 값으로 바꾼다.
    static func reconcile(draft: ChatSettings, original: ChatSettings, incoming: ChatSettings) -> (ChatSettings, ChatSettings) {
        (draft == original ? incoming : draft, incoming)
    }
}

/// 새 대화 화면의 모델 칩 규칙(순수). 설정 nil은 고른 프로필의 기본 모델·강도다.
enum NewChatModel {
    /// 새 대화 칩 줄의 글씨 상한. 더 키우면 좁은 화면에서 `프로필`과 `강도`만으로 한 줄을 넘친다(칩을 눌러 여는 시트는 제한 없음).
    static let maxChipTypeSize = DynamicTypeSize.accessibility1

    /// 칩을 둘 수 있는지: 프로필을 지원하는 서버의 일반 새 대화. `자동`(nil)은 기본 프로필의 모델 목록으로 고른다
    /// (서버가 고른 프로필에 그 모델이 없으면 그 프로필의 기본을 쓴다). 시크릿은 아니다.
    static func showsChip(supported: Bool, secret: Bool) -> Bool {
        supported && !secret
    }

    /// 프로필 기본에서 바꿨는지(칩에 테두리).
    static func isChanged(_ settings: ChatSettings?) -> Bool {
        guard let settings else { return false }
        return settings.model != nil || settings.reasoning != nil
    }

    /// 프로필을 바꾸면 그 프로필의 기본으로 돌아간다(고른 모델은 앞 프로필의 목록에 있던 것이다).
    static func settings(afterProfileChange old: String?, to new: String?, current: ChatSettings?) -> ChatSettings? {
        old == new ? current : nil
    }

    /// 첫 메시지에 실어 보낼 설정: 기본에서 바꿨을 때만.
    static func requestSettings(_ settings: ChatSettings?) -> ChatSettings? {
        isChanged(settings) ? settings : nil
    }

    /// VoiceOver 이름: `모델 <모델> · <강도>`, 바꿨으면 `, 바뀜`.
    static func accessibilityLabel(settings: ChatSettings?, catalog: ModelCatalog?) -> String {
        let text = "모델 \(ModelChip.text(settings: settings, catalog: catalog))"
        return isChanged(settings) ? "\(text), 바뀜" : text
    }
}

/// 칩 모양: 늘 한 줄 `모델 · 강도`이고, 길면 모델 이름 가운데만 `…`로 줄인다(앞 계열·뒤 변형·날짜가 남는다). changed면 accent 테두리(기본에서 바꿈).
private struct ModelChipLabel: View {
    let parts: ModelChip.Parts
    var changed = false
    var yields = false

    var body: some View {
        ModelChipLayout(yields: yields) {
            Text(parts.model)
                .foregroundStyle(Theme.strong)
                .lineLimit(1)
                .truncationMode(.middle)
            HStack(spacing: 4) {
                if !parts.suffix.isEmpty { Text(parts.suffix).foregroundStyle(Theme.muted).lineLimit(1) }
                Image(systemName: "chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(Theme.muted)
            }
            .fixedSize()
        }
        .font(.footnote.weight(.medium))
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Theme.chip, in: Capsule())
        .overlay { if changed { Capsule().strokeBorder(Theme.accent, lineWidth: 1.5) } }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// 새 대화 입력창 위 줄, 프로필 칩 옆의 모델 칩. 고른 값은 화면 상태로만 두고 첫 메시지와 함께 보낸다.
struct NewChatModelChipButton: View {
    @Environment(ChatStore.self) private var store
    /// 고른 프로필("default" = 기본, nil = 자동: 기본 프로필의 모델 목록).
    let profile: String?
    @Binding var selection: ChatSettings?
    @State private var showSheet = false

    var body: some View {
        let catalog = store.catalog(forProfile: profile)
        Button { showSheet = true } label: {
            ModelChipLabel(parts: ModelChip.parts(settings: selection, catalog: catalog),
                           changed: NewChatModel.isChanged(selection), yields: true)
                .dynamicTypeSize(...NewChatModel.maxChipTypeSize)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(NewChatModel.accessibilityLabel(settings: selection, catalog: catalog))
        .accessibilityIdentifier("chat.newChatModelChip")
        .task(id: profile) { await store.loadCatalog(forProfile: profile) }
        .sheet(isPresented: $showSheet) {
            ModelPickerSheet(newChatProfile: profile, selection: $selection)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

/// 입력창 아래 줄 `+` 옆의 작은 칩. 늘 한 줄 `모델 · 강도`이고, 길면 모델 이름 가운데만 `…`로 줄인다. 누르면 선택 시트가 열린다.
struct ModelChipButton: View {
    @Environment(ChatStore.self) private var store
    let chatId: String
    @State private var showSheet = false

    var body: some View {
        let parts = ModelChip.parts(settings: store.chatSettings[chatId], catalog: store.catalog(for: chatId))
        Button { showSheet = true } label: {
            ModelChipLabel(parts: parts)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(parts.text)
        .accessibilityIdentifier("chat.modelChip")
        .task(id: chatId) {
            await store.loadCatalog(for: chatId)
            await store.settings(for: chatId)
        }
        .sheet(isPresented: $showSheet) {
            ModelPickerSheet(chatId: chatId)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
    }
}

struct ModelPickerSheet: View {
    /// 무엇의 설정인지: 있는 대화(서버에 저장) 또는 아직 없는 새 대화(고른 값만 돌려주고 첫 메시지와 함께 간다).
    enum Target {
        case chat(String)
        case newChat(profile: String?, selection: Binding<ChatSettings?>)
    }

    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    let target: Target
    @State private var draft = ChatSettings(model: nil, reasoning: nil)
    @State private var original = ChatSettings(model: nil, reasoning: nil)
    @State private var saving = false
    @State private var saveFailed = false
    @State private var path: [ModelPickerRoute] = []

    init(chatId: String) { target = .chat(chatId) }
    init(newChatProfile profile: String?, selection: Binding<ChatSettings?>) {
        target = .newChat(profile: profile, selection: selection)
    }

    private var chatId: String? {
        if case .chat(let id) = target { return id }
        return nil
    }

    private var catalog: ModelCatalog? {
        switch target {
        case .chat(let id): store.catalog(for: id)
        case .newChat(let profile, _): store.catalog(forProfile: profile)
        }
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let catalog {
                        Text("모델").font(.footnote.weight(.semibold)).foregroundStyle(Theme.label)
                        ModelDrillRow(catalog: catalog, selected: catalog.resolved(draft)?.ref, showsDefaultBadge: true, path: $path) { ref in
                            draft = catalog.selecting(ref, in: draft)
                        }
                        effortSection(catalog)
                        if saveFailed {
                            Label(store.lastMutationError ?? ChatStore.settingsFailedMessage, systemImage: "exclamationmark.triangle")
                                .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                                .accessibilityIdentifier("modelSheet.saveFailed")
                        }
                        Text(chatId == nil ? "첫 메시지부터 적용 · 이 대화에만" : "이 대화에만 적용").font(.footnote).foregroundStyle(Theme.muted).padding(.top, 4)
                        if case .newChat(nil, _) = target {
                            Text("자동 · 연결된 프로필에 없는 모델이면 그 프로필 기본")
                                .font(.footnote).foregroundStyle(Theme.muted)
                                .accessibilityIdentifier("modelSheet.autoNote")
                        }
                    } else {
                        Text("불러오기 실패").foregroundStyle(Theme.muted).frame(maxWidth: .infinity).padding(.top, 40)
                    }
                }
                .padding(.horizontal)
            }
            .background(Theme.bg)
            .navigationTitle("모델")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ConfirmToolbarItem(label: "완료", identifier: "modelSheet.done", disabled: saving) {
                    Task { await finish() }
                }
            }
        }
        .task {
            // 시트를 열 때마다 목록을 새로 받는다(5분 넘게 들고 있던 목록이면 모델이 바뀌었을 수 있다). 실패하면 있던 목록을 쓴다.
            switch target {
            case .chat(let chatId):
                await store.loadCatalog(for: chatId, refresh: true)
                var current = store.chatSettings[chatId]
                if current == nil { current = await store.settings(for: chatId) }
                if let current { (draft, original) = ModelPickerDraft.reconcile(draft: draft, original: original, incoming: current) }
            case .newChat(let profile, let selection):
                let current = selection.wrappedValue ?? ChatSettings(model: nil, reasoning: nil)
                (draft, original) = (current, current)
                await store.loadCatalog(forProfile: profile, refresh: true)
            }
        }
        // 코어가 모델 변경을 거절해 되돌렸으면 열려 있는 시트도 그 값으로 맞춘다(사용자가 고르던 중이면 고른 값은 둔다).
        .onChange(of: chatId.flatMap { store.chatSettings[$0] }) { _, new in
            if let new { (draft, original) = ModelPickerDraft.reconcile(draft: draft, original: original, incoming: new) }
        }
    }

    @ViewBuilder
    private func effortSection(_ catalog: ModelCatalog) -> some View {
        Text("추론 강도").font(.footnote.weight(.semibold)).foregroundStyle(Theme.label).padding(.top, 14)
        if catalog.resolved(draft) == nil {
            Text("모델 정보 없음").font(.subheadline).foregroundStyle(Theme.muted)
        } else if let model = catalog.resolved(draft)?.model {
            EffortChips(model: model, selection: $draft.reasoning, idPrefix: "modelSheet.effort",
                        defaultValue: draft.model == nil ? catalog.defaultModel.reasoning : model.defaultEffort)
        }
    }

    /// 바꾼 경우에만 저장한다. 저장 결과는 입력창 위 배너로 알린다. 새 대화는 고른 값만 돌려준다(보낼 때 함께 간다).
    private func finish() async {
        guard draft != original else { dismiss(); return }
        guard let chatId else {
            if case .newChat(_, let selection) = target { selection.wrappedValue = NewChatModel.isChanged(draft) ? draft : nil }
            dismiss()
            return
        }
        saving = true
        saveFailed = false
        let ok = await store.updateSettings(draft, for: chatId)
        saving = false
        if ok { dismiss() } else { saveFailed = true }
    }
}

/// 모델 선택의 단계: 공급자 목록 → 한 공급자의 모델 목록.
enum ModelPickerRoute: Hashable {
    case providers
    case models(provider: String)
}

/// 모델 선택 드릴다운의 순수 로직.
enum ModelPickerNav {
    /// 공급자가 하나뿐이면 공급자 단계를 건너뛴다.
    static func skipsProviderLevel(_ catalog: ModelCatalog) -> Bool { catalog.providers.count == 1 }

    /// 루트 모델 행을 눌렀을 때 처음 가는 곳.
    static func firstRoute(_ catalog: ModelCatalog) -> ModelPickerRoute {
        if skipsProviderLevel(catalog), let only = catalog.providers.first { return .models(provider: only.slug) }
        return .providers
    }

    /// 현재 선택의 공급자(목록에 없으면 nil).
    static func provider(of selected: ModelRef?, in catalog: ModelCatalog) -> ModelProvider? {
        guard let selected else { return nil }
        return catalog.providers.first { $0.slug == selected.provider }
    }

    /// 공급자 행 오른쪽의 모델 수(`3개`).
    static func countText(_ provider: ModelProvider) -> String { "\(provider.models.count)개" }
}

/// 시트 루트의 모델 행(현재 선택 요약)과, 그 아래로 이어지는 공급자 → 모델 화면. 대화 모델 시트와 프로필 모델 시트가 같이 쓴다.
/// 모델을 고르면 onSelect를 부르고 시트 루트까지 돌아간다. 부모 NavigationStack의 path를 바인딩으로 받는다.
struct ModelDrillRow: View {
    let catalog: ModelCatalog
    let selected: ModelRef?
    /// 기본 모델에 `기본` 표시를 붙일지(프로필은 기본이 따로 없어 붙이지 않는다).
    var showsDefaultBadge = true
    @Binding var path: [ModelPickerRoute]
    let onSelect: (ModelRef) -> Void

    var body: some View {
        let provider = ModelPickerNav.provider(of: selected, in: catalog)
        NavigationLink(value: ModelPickerNav.firstRoute(catalog)) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let provider {
                        Text(provider.name).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text(selected?.id ?? "모델 선택").foregroundStyle(Theme.strong).lineLimit(1)
                        if showsDefaultBadge, let selected, catalog.isDefault(selected) { DefaultBadge() }
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("modelSheet.modelRow")
        .navigationDestination(for: ModelPickerRoute.self) { route in
            switch route {
            case .providers:
                ModelProviderList(catalog: catalog, selected: selected)
            case .models(let slug):
                if let provider = catalog.providers.first(where: { $0.slug == slug }) {
                    ModelChoiceList(catalog: catalog, provider: provider, selected: selected, showsDefaultBadge: showsDefaultBadge) { ref in
                        onSelect(ref)
                        path.removeAll()
                    }
                }
            }
        }
    }
}

private struct DefaultBadge: View {
    var body: some View {
        Text("기본").font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
            .padding(.horizontal, 8).padding(.vertical, 2).background(Theme.chip, in: Capsule())
    }
}

/// 공급자 목록: 이름, 모델 수, 현재 선택의 공급자에 체크.
struct ModelProviderList: View {
    let catalog: ModelCatalog
    let selected: ModelRef?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(catalog.providers) { provider in
                    NavigationLink(value: ModelPickerRoute.models(provider: provider.slug)) {
                        HStack(spacing: 8) {
                            Text(provider.name).foregroundStyle(Theme.strong).lineLimit(1)
                            if selected?.provider == provider.slug {
                                Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Theme.accent)
                            }
                            Spacer(minLength: 0)
                            Text(ModelPickerNav.countText(provider)).font(.subheadline).foregroundStyle(Theme.muted)
                            Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                        }
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("modelSheet.provider.\(provider.slug)")
                    .accessibilityAddTraits(selected?.provider == provider.slug ? .isSelected : [])
                }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal)
        }
        .background(Theme.bg)
        .navigationTitle("공급자")
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// 한 공급자의 모델 목록(선택 표시 포함).
struct ModelChoiceList: View {
    let catalog: ModelCatalog
    let provider: ModelProvider
    let selected: ModelRef?
    var showsDefaultBadge = true
    let onSelect: (ModelRef) -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ForEach(provider.models) { model in row(model) }
            }
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal)
        }
        .background(Theme.bg)
        .navigationTitle(provider.name)
        .navigationBarTitleDisplayMode(.inline)
    }

    private func row(_ model: CatalogModel) -> some View {
        let ref = ModelRef(provider: provider.slug, id: model.id)
        let isSelected = selected == ref
        return Button { onSelect(ref) } label: {
            HStack(spacing: 8) {
                Text(model.id).foregroundStyle(Theme.strong).lineLimit(1)
                if showsDefaultBadge, catalog.isDefault(ref) { DefaultBadge() }
                Spacer(minLength: 0)
                if isSelected { Image(systemName: "checkmark").font(.body.weight(.bold)).foregroundStyle(Theme.accent) }
            }
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("modelSheet.row.\(model.id)")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

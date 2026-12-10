// 구현 목적: 작업 만들기·수정 폼(시트). 일정은 입력할 때마다 0.4초 뒤 서버 미리보기를 받아 보여 준다.
// 다음 실행 시각은 서버(Hermes 시간대) 값을 그대로 쓰고 기기에서 계산하지 않는다.
import SwiftUI

struct JobFormView: View {
    enum Mode: Equatable {
        case create
        case edit(String)
    }

    let mode: Mode
    @Environment(JobsStore.self) private var jobs
    @Environment(\.dismiss) private var dismiss

    @State private var form = JobFormModel()
    /// 수정 때 불러온 값. 저장은 여기서 바뀐 칸만 보낸다.
    @State private var original: JobFormModel?
    @State private var loaded = false
    @State private var loadFailed = false
    @State private var saving = false
    @State private var validationError: String?
    @State private var targets: [JobTarget] = []
    @State private var catalog: ModelCatalog?
    @State private var preview: PreviewState = .idle

    private enum PreviewState: Equatable {
        case idle, loading, ok(SchedulePreview), invalid
    }

    private var title: String { mode == .create ? "새 작업" : "작업 수정" }

    var body: some View {
        NavigationStack {
            Group {
                if loaded { formBody } else if loadFailed {
                    ContentUnavailableView("불러오기 실패", systemImage: "wifi.exclamationmark")
                } else { ProgressView() }
            }
            .background(Theme.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(identifier: "jobForm.cancel") { dismiss() }
                ConfirmToolbarItem(identifier: "jobForm.save", disabled: !loaded || saving) { Task { await save() } }
            }
        }
        .task { await load() }
    }

    private var formBody: some View {
        Form {
            if let message = validationError ?? jobs.lastMutationError {
                Section {
                    Label(message, systemImage: "exclamationmark.triangle")
                        .font(.footnote.weight(.medium)).foregroundStyle(Theme.warn)
                        .accessibilityIdentifier("jobForm.error")
                }
            }
            Section("이름") {
                TextField("이름", text: $form.name).accessibilityIdentifier("jobForm.name")
            }
            if form.editable {
                Section("할 일") {
                    TextField("할 일", text: $form.prompt, axis: .vertical)
                        .lineLimit(4...10)
                        .accessibilityIdentifier("jobForm.prompt")
                }
                scheduleSection
            } else {
                Section("할 일 · 일정") {
                    Text("앱에서 편집 불가 항목").foregroundStyle(Theme.muted)
                        .accessibilityIdentifier("jobForm.notEditable")
                }
            }
            targetSection
            modelSection
            Section {
                Toggle("사용", isOn: $form.enabled).tint(Theme.accent).accessibilityIdentifier("jobForm.enabled")
            }
        }
        .scrollContentBackground(.hidden)
        .onChange(of: form) { validationError = nil; jobs.clearNotices() }
    }

    // MARK: 일정

    private var scheduleSection: some View {
        Section("일정") {
            Picker("일정", selection: $form.scheduleKind) {
                ForEach(JobFormModel.ScheduleKind.allCases) { Text($0.title).tag($0) }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("jobForm.scheduleKind")
            switch form.scheduleKind {
            case .interval:
                HStack {
                    Text("간격")
                    Spacer()
                    TextField("분", value: $form.intervalMinutes, format: .number)
                        .keyboardType(.numberPad).multilineTextAlignment(.trailing).frame(maxWidth: 90)
                        .accessibilityIdentifier("jobForm.minutes")
                    Text("분").foregroundStyle(Theme.muted)
                }
            case .daily:
                timeRow
            case .weekly:
                weekdayChips
                timeRow
            case .cron:
                TextField("0 5 * * 1-5", text: $form.cronExpr)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never).autocorrectionDisabled()
                    .accessibilityIdentifier("jobForm.cron")
                Text("분 · 시 · 일 · 월 · 요일").font(.footnote).foregroundStyle(Theme.muted)
            }
            previewLine
        }
        .task(id: PreviewKey(form: form)) { await refreshPreview() }
    }

    private struct PreviewKey: Equatable {
        var spec: String
        init(form: JobFormModel) {
            let data = form.scheduleSpec.flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
            spec = data.flatMap { String(data: $0, encoding: .utf8) } ?? "invalid"
        }
    }

    private var timeRow: some View {
        DatePicker("실행 시각", selection: timeBinding, displayedComponents: .hourAndMinute)
            .accessibilityIdentifier("jobForm.time")
    }

    private var timeBinding: Binding<Date> {
        Binding {
            let parts = form.time.split(separator: ":").compactMap { Int($0) }
            let c = DateComponents(hour: parts.first ?? 9, minute: parts.count > 1 ? parts[1] : 0)
            return Calendar.current.date(from: c) ?? Date()
        } set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            form.time = String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        }
    }

    private var weekdayChips: some View {
        HStack(spacing: 6) {
            ForEach(0..<7, id: \.self) { day in
                let on = form.weekdays.contains(day)
                Button {
                    if on { form.weekdays.remove(day) } else { form.weekdays.insert(day) }
                } label: {
                    Text(JobFormModel.weekdayNames[day]).font(.subheadline)
                        .frame(maxWidth: .infinity, minHeight: 44)
                        .foregroundStyle(on ? Theme.onPrimary : Theme.text)
                        .background(on ? Theme.accent : Theme.chip, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("jobForm.weekday.\(day)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private var previewLine: some View {
        switch preview {
        case .idle:
            EmptyView()
        case .loading:
            ProgressView().controlSize(.small)
        case .ok(let p):
            Text(p.nextRun.map { "\(p.text) · 다음 실행 \(JobTimeFormat.short($0))" } ?? p.text)
                .font(.footnote).foregroundStyle(Theme.muted)
                .accessibilityIdentifier("jobForm.preview")
        case .invalid:
            Text("일정 형식 오류").font(.footnote).foregroundStyle(Theme.warn)
                .accessibilityIdentifier("jobForm.previewError")
        }
    }

    private func refreshPreview() async {
        // 형식이 덜 채워진 입력(cron 5칸 미만, 요일 없음 등)은 서버에 묻지 않고 줄을 비운다.
        guard let spec = form.scheduleSpec else { preview = .idle; return }
        preview = .loading
        try? await Task.sleep(for: .milliseconds(400))
        guard !Task.isCancelled else { return }
        let result = await jobs.preview(spec)
        guard !Task.isCancelled else { return }
        switch result {
        case .ok(let p): preview = .ok(p)
        case .invalid: preview = .invalid
        case .unavailable: preview = .idle
        }
    }

    // MARK: 받을 곳

    private var targetSection: some View {
        Section("받을 곳") {
            ForEach(visibleTargets) { target in
                let on = form.targets.contains(target.value)
                Button {
                    if on { form.targets.remove(target.value) } else { form.targets.insert(target.value) }
                } label: {
                    HStack {
                        Text(target.label).foregroundStyle(Theme.strong)
                        Spacer()
                        if on { Image(systemName: "checkmark").foregroundStyle(Theme.accent) }
                    }
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityIdentifier("jobForm.target.\(target.value)")
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
    }

    /// 목록에 없거나(불러오기 전) 만들 수 없는 값은 이미 골라져 있을 때만 보인다.
    private var visibleTargets: [JobTarget] {
        var list = targets.filter { $0.creatable || form.targets.contains($0.value) }
        for value in form.targets.sorted() where !list.contains(where: { $0.value == value }) {
            list.append(JobTarget(value: value, label: value == JobFormModel.inboxTarget ? "편지함(앱)" : value, creatable: false))
        }
        return list
    }

    // MARK: 모델

    private var modelSection: some View {
        Section("모델") {
            Menu {
                Button { form.selectModel(nil, catalog: catalog) } label: {
                    if form.model == nil, form.providerlessModel == nil {
                        Label("기본 모델 사용", systemImage: "checkmark")
                    } else { Text("기본 모델 사용") }
                }
                if let catalog {
                    ForEach(catalog.providers) { provider in
                        Section(provider.name) {
                            ForEach(provider.models) { model in
                                let ref = ModelRef(provider: provider.slug, id: model.id)
                                Button { form.selectModel(ref, catalog: catalog) } label: {
                                    if form.model == ref { Label(model.id, systemImage: "checkmark") } else { Text(model.id) }
                                }
                            }
                        }
                    }
                } else {
                    Text("모델 정보 없음")
                }
            } label: {
                HStack {
                    Text("모델").foregroundStyle(Theme.strong)
                    Spacer()
                    Text(form.modelTitle).foregroundStyle(Theme.muted).lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down").font(.caption).foregroundStyle(Theme.muted)
                }
                .frame(minHeight: 44).contentShape(Rectangle())
            }
            .accessibilityIdentifier("jobForm.model")
            Text("추론 강도").font(.footnote).foregroundStyle(Theme.muted)
            if form.providerlessModel == nil, let catalog, let model = catalog.resolved(form.chatSettings)?.model {
                EffortChips(model: model, selection: $form.reasoning, idPrefix: "jobForm.effort",
                            defaultValue: form.chatSettings.model == nil ? catalog.defaultModel.reasoning : model.defaultEffort)
            } else {
                // 목록에 없는 고정 모델·공급자 없는 고정 모델: 단계를 알 수 없어 저장된 값만 보여 준다(바꾸지 않으면 그대로 둔다).
                Text(catalog == nil && form.providerlessModel == nil ? "모델 정보 없음" : (form.reasoning ?? "기본"))
                    .font(.subheadline).foregroundStyle(Theme.muted)
            }
        }
    }

    // MARK: 불러오기·저장

    private func load() async {
        async let models: ModelCatalog? = jobs.models()
        async let targetList = jobs.targets()
        if case .edit(let id) = mode {
            guard let detail = await jobs.detail(id: id) else { loadFailed = true; return }
            form = JobFormModel(form: detail.form)
            original = form
        }
        catalog = await models
        targets = await targetList ?? []
        loaded = true
    }

    private func save() async {
        if let problem = form.validate() { validationError = problem; return }
        saving = true
        jobs.clearNotices()
        let done: Bool
        switch mode {
        case .create: done = await jobs.create(form)
        case .edit(let id): done = await jobs.update(id: id, form, original: original ?? form) != .failed
        }
        saving = false
        if done { dismiss() }
    }
}

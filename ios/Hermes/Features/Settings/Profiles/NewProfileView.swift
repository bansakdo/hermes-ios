// 구현 목적: 새 프로필 만들기(시안 5). 이름(영문, 고정)·표시 이름·설명과 시작 방법(빈 프로필/설정 복제)을 받아 만든다.
// 디자인 패턴: 이름 규칙과 요청 본문은 순수 함수로 두어 화면 없이 검증한다. 성공하면 호출한 쪽이 새 프로필 상세로 이동한다(D6).
// 입력이 있는 채로 `취소`하면 `버리기`/`취소`로 한 번 묻는다(편집 화면과 같은 규칙).
import Observation
import SwiftUI

enum NewProfileRules {
    /// core가 막는 이름. 서버도 거부하지만 눌러 보기 전에 `만들기`를 끈다.
    static let reserved: Set<String> = ["hermes", "default", "test", "tmp", "root", "sudo"]

    /// 영문 소문자·숫자로 시작하고 영문 소문자·숫자·-·_ 로 64자까지(서버와 같은 규칙).
    static func isValidFormat(_ name: String) -> Bool {
        guard (1...64).contains(name.utf8.count), let first = name.unicodeScalars.first, isLowerAlnum(first) else { return false }
        return name.unicodeScalars.allSatisfy { isLowerAlnum($0) || $0 == "-" || $0 == "_" }
    }

    private static func isLowerAlnum(_ c: Unicode.Scalar) -> Bool {
        (c >= "a" && c <= "z") || (c >= "0" && c <= "9")
    }

    /// 서버 한도(표시 이름·설명). 입력란을 여기서 자르고, 그래도 서버가 거부하면 아래 문구로 바꾼다.
    static let displayNameMax = 64
    static let descriptionMax = 1000

    /// 서버는 파이썬 문자(코드포인트) 수로 세므로 같은 단위로 자른다.
    static func capped(_ text: String, limit: Int) -> String {
        var count = 0
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            count += 1
            if count > limit { break }
            result.append(scalar)
        }
        return String(result)
    }

    enum NameProblem: Equatable { case format, reserved, exists }

    /// 만들 수 없는 이유. 이름이 비어 있으면 nil(아직 안내할 것이 없음).
    static func problem(_ name: String, existing: [String]) -> NameProblem? {
        if name.isEmpty { return nil }
        if !isValidFormat(name) { return .format }
        if reserved.contains(name) { return .reserved }
        if existing.contains(name) { return .exists }
        return nil
    }

    static func canCreate(_ name: String, existing: [String]) -> Bool {
        !name.isEmpty && problem(name, existing: existing) == nil
    }

    /// 실패 알림 한 줄(명사형).
    static func failureText(_ error: Error) -> String {
        "만들기 실패 · " + reason(error)
    }

    static func reason(_ error: Error) -> String {
        switch error as? APIError {
        case .conflict: "이미 있는 이름"
        case .badRequest(let message):
            if message == "clone source not found" { "복제할 프로필 없음" }
            else if message.hasPrefix("display_name must be at most") { "표시 이름 너무 김" }
            else if message.hasPrefix("description must be at most") { "설명 너무 김" }
            else { "이름 형식 확인 필요" }
        case .unreachable: "서버 연결 확인 필요"
        case .unauthorized: "토큰 확인 필요"
        default: "서버 오류"
        }
    }
}

@Observable @MainActor
final class NewProfileModel {
    enum Mode: Hashable { case blank, clone }

    var name = ""
    var displayName = ""
    var description = ""
    var mode: Mode = .blank
    var cloneFrom: String
    private(set) var creating = false
    private(set) var failure: String?

    @ObservationIgnored private let api: HermesAPI
    @ObservationIgnored let profiles: [ProfileSummary]

    init(api: HermesAPI, profiles: [ProfileSummary], cloneFrom: String = "default") {
        self.api = api
        self.profiles = profiles
        self.cloneFrom = cloneFrom
    }

    var existingNames: [String] { profiles.map(\.name) }
    var problem: NewProfileRules.NameProblem? { NewProfileRules.problem(name, existing: existingNames) }
    var canCreate: Bool { NewProfileRules.canCreate(name, existing: existingNames) && !creating }
    /// 쓴 내용이 있으면 취소할 때 묻는다(시작 방법만 바꾼 것은 내용이 아니다).
    var hasInput: Bool { !name.isEmpty || !displayName.isEmpty || !description.isEmpty }

    /// 만든 프로필의 상세. 실패하면 nil이고 `failure`에 이유가 있다.
    func create() async -> ProfileDetail? {
        guard canCreate else { return nil }
        creating = true
        failure = nil
        defer { creating = false }
        do {
            return try await api.createProfile(
                name: name,
                displayName: displayName.trimmingCharacters(in: .whitespacesAndNewlines),
                description: description.trimmingCharacters(in: .whitespacesAndNewlines),
                cloneFrom: mode == .clone ? cloneFrom : nil)
        } catch is CancellationError {
            return nil
        } catch {
            failure = NewProfileRules.failureText(error)
            return nil
        }
    }
}

struct NewProfileView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var model: NewProfileModel
    @State private var confirmLeave = false
    /// 만들기에 성공해 상세로 갈 때 불린다(시트는 이미 닫힌 뒤가 아니라 닫히는 중이다).
    let onCreated: (ProfileDetail) -> Void

    init(api: HermesAPI, profiles: [ProfileSummary], cloneFrom: String = "default", onCreated: @escaping (ProfileDetail) -> Void) {
        _model = State(initialValue: NewProfileModel(api: api, profiles: profiles, cloneFrom: cloneFrom))
        self.onCreated = onCreated
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    if let failure = model.failure {
                        Label(failure, systemImage: "exclamationmark.triangle")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Theme.warn)
                            .accessibilityIdentifier("newProfile.failure")
                    }
                    SectionLabel("이름")
                    TextField("research-lab", text: $model.name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .field()
                        .accessibilityIdentifier("newProfile.name")
                    Text(nameHint)
                        .font(.footnote)
                        .foregroundStyle(model.problem == nil ? Theme.muted : Theme.warn)
                        .accessibilityIdentifier("newProfile.nameHint")
                    SectionLabel("표시 이름").padding(.top, 12)
                    TextField("리서치", text: $model.displayName)
                        .field()
                        .onChange(of: model.displayName) { _, new in
                            let cut = NewProfileRules.capped(new, limit: NewProfileRules.displayNameMax)
                            if cut != new { model.displayName = cut }
                        }
                        .accessibilityIdentifier("newProfile.displayName")
                    SectionLabel("설명").padding(.top, 12)
                    TextField("무엇을 하는 프로필인지", text: $model.description, axis: .vertical)
                        .lineLimit(1...4)
                        .field()
                        .onChange(of: model.description) { _, new in
                            let cut = NewProfileRules.capped(new, limit: NewProfileRules.descriptionMax)
                            if cut != new { model.description = cut }
                        }
                        .accessibilityIdentifier("newProfile.description")
                    SectionLabel("시작 방법").padding(.top, 12)
                    VStack(spacing: 0) {
                        Picker("시작 방법", selection: $model.mode) {
                            Text("빈 프로필").tag(NewProfileModel.Mode.blank)
                            Text("설정 복제").tag(NewProfileModel.Mode.clone)
                        }
                        .pickerStyle(.segmented)
                        .padding(10)
                        .accessibilityIdentifier("newProfile.mode")
                        if model.mode == .clone {
                            Divider().overlay(Theme.hairline)
                            cloneRow
                        }
                    }
                    .themeCard()
                    if model.mode == .clone {
                        Text("설정·성격·스킬·기억을 복사. Discord 같은 채널 연결과 예약 작업은 복사하지 않음. 만들면 기본 게이트웨이에서 바로 실행.")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("newProfile.cloneNote")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.bg)
            .navigationTitle("새 프로필")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(identifier: "newProfile.cancel", disabled: model.creating) {
                    if model.hasInput { confirmLeave = true } else { dismiss() }
                }
                ConfirmToolbarItem(label: "만들기", identifier: "newProfile.create", disabled: !model.canCreate) {
                    Task { if let detail = await model.create() { onCreated(detail); dismiss() } }
                }
            }
            .confirmationDialog("저장하지 않은 변경", isPresented: $confirmLeave, titleVisibility: .visible) {
                Button("버리기") { dismiss() }
                Button("취소", role: .cancel) {}
            }
        }
        .interactiveDismissDisabled(model.hasInput || model.creating)
    }

    private var nameHint: String {
        switch model.problem {
        case .reserved: "쓸 수 없는 이름"
        case .exists: "이미 있는 이름"
        case .format, nil: "영문 소문자·숫자·-·_ (나중에 못 바꿈)"
        }
    }

    private var cloneRow: some View {
        Menu {
            Picker("복제할 프로필", selection: $model.cloneFrom) {
                ForEach(model.profiles) { Text(ProfilePresentation.title($0)).tag($0.name) }
            }
        } label: {
            HStack {
                Text("복제할 프로필").foregroundStyle(Theme.strong)
                Spacer(minLength: 8)
                Text(cloneTitle).foregroundStyle(Theme.muted).lineLimit(1)
                Image(systemName: "chevron.up.chevron.down").font(.footnote).foregroundStyle(Theme.muted)
            }
            .font(.system(size: 16))
            .padding(.horizontal, 14)
            .frame(minHeight: 48)
            .contentShape(Rectangle())
        }
        .accessibilityIdentifier("newProfile.cloneFrom")
    }

    private var cloneTitle: String {
        model.profiles.first(where: { $0.name == model.cloneFrom }).map(ProfilePresentation.title) ?? model.cloneFrom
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

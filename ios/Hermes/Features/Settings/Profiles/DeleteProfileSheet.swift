// 구현 목적: 프로필 삭제 확인 시트(시안 7·8). 지워질 내용(예약 작업·대화 기록·연결된 Discord 채널)을 보이고, 이름을 정확히 입력해야
// `삭제`가 켜진다. 채널 경로가 이 프로필을 가리키거나 기본 프로필이면 거부 문구와 함께 버튼이 꺼진다(경로 정리는 앱에서 하지 않는다).
// 설계: 규칙(입력 일치·거부 문구·실패 문구)은 DeleteProfileModel에 둬 화면 없이 테스트한다. 삭제 색은 Theme.destructive(D9).
import SwiftUI
import Observation

@Observable @MainActor
final class DeleteProfileModel {
    enum Outcome: Equatable { case deleted(settling: Bool) }

    let profile: ProfileSummary
    var typedName = ""
    private(set) var check: ProfileDeleteCheck?
    private(set) var loadFailed = false
    private(set) var deleting = false
    private(set) var failure: ProfileNotice?

    @ObservationIgnored private let api: HermesAPI

    /// 끄려다 자체 게이트웨이 실행 중으로 거절당한 프로필이면 true(끄기 안내를 숨긴다).
    let ownGatewayRunning: Bool

    init(api: HermesAPI, profile: ProfileSummary, ownGatewayRunning: Bool = false) {
        self.api = api
        self.profile = profile
        self.ownGatewayRunning = ownGatewayRunning
    }

    /// 시트 제목: `<표시 이름> 삭제`.
    var title: String { "\(ProfilePresentation.title(profile)) 삭제" }
    /// 입력 안내: `확인하려면 <name> 입력`.
    var prompt: String { "확인하려면 \(profile.name) 입력" }

    /// 막는 이유가 있으면 거부 문구. 서버 점검 결과가 없으면 default만 미리 거른다.
    var blockedText: String? {
        if profile.isDefault { return "삭제 불가 · 기본 프로필" }
        switch check?.blockedReason {
        case "default": return "삭제 불가 · 기본 프로필"
        case "routed": return "삭제 불가 · Discord 채널 \(check?.routedChannels ?? 0)개가 이 프로필로 연결됨"
        default: return nil
        }
    }

    /// 이름이 정확히(공백·대소문자까지) 같고 점검을 마쳤으며 막는 이유가 없을 때만.
    var canDelete: Bool {
        check != nil && blockedText == nil && typedName == profile.name && !deleting
    }

    /// 지우는 대신 끌 수 있는 프로필에만 보이는 안내(D8).
    var showsParkHint: Bool { ProfilePresentation.parkGuidance(profile, ownGatewayRunning: ownGatewayRunning) == nil }

    func load() async {
        loadFailed = false
        do {
            check = try await api.profileDeleteCheck(name: profile.name)
        } catch is CancellationError {
            return
        } catch {
            if check == nil { loadFailed = true }
        }
    }

    /// 서버에 지우기를 요청한다. 성공하면 결과를, 실패하면 nil(문구는 failure).
    func delete() async -> Outcome? {
        guard canDelete else { return nil }
        deleting = true
        failure = nil
        defer { deleting = false }
        do {
            let result = try await api.deleteProfile(name: profile.name, confirmName: typedName)
            return .deleted(settling: result.settlementPending)
        } catch is CancellationError {
            return nil
        } catch APIError.conflict {
            await load()  // 그 사이 채널 경로가 생겼다: 거부 상태로 바꾼다.
            return nil
        } catch APIError.profileConflict("conversations running") {
            failure = .liveSessions
            return nil
        } catch {
            failure = .deleteFailed(Self.reason(error))
            return nil
        }
    }

    static func reason(_ error: Error) -> String {
        if case .badRequest(let message) = error as? APIError {
            switch message {
            case "confirm_name does not match": return "이름 불일치"
            case "default profile": return "기본 프로필"
            default: return "삭제 불가"
            }
        }
        return ProfileEditor.reason(error)
    }

    /// 지워질 내용 줄(시안 7). 별도 게이트웨이면 한 줄을 더한다.
    var rows: [(title: String, value: String)] {
        guard let check else { return [] }
        var rows = [
            (title: "예약 작업", value: "\(check.cronCount)개"),
            (title: "대화 기록", value: ProfilePresentation.byteText(check.stateDbBytes)),
            (title: "연결된 Discord 채널", value: check.routedChannels > 0 ? "\(check.routedChannels)개" : "없음"),
        ]
        if check.standalone { rows.append((title: "실행 방식", value: "별도 게이트웨이")) }
        return rows
    }
}

struct DeleteProfileSheet: View {
    @State private var model: DeleteProfileModel
    let onDeleted: (DeleteProfileModel.Outcome) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool

    init(api: HermesAPI, profile: ProfileSummary, ownGatewayRunning: Bool = false,
         onDeleted: @escaping (DeleteProfileModel.Outcome) -> Void) {
        _model = State(initialValue: DeleteProfileModel(api: api, profile: profile, ownGatewayRunning: ownGatewayRunning))
        self.onDeleted = onDeleted
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 14) {
                Text(model.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(Theme.strong)
                    .padding(.top, 22)
                    .accessibilityIdentifier("deleteProfile.title")
                if let blocked = model.blockedText {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                        Text(blocked).accessibilityIdentifier("deleteProfile.blocked")
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.warn)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    Text("되돌릴 수 없음. 설정·성격·기억·스킬·대화 기록·예약 작업이 모두 지워짐.")
                        .font(.system(size: 14))
                        .foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("deleteProfile.warning")
                }
                stats
                if model.showsParkHint && model.blockedText == nil {
                    Text("지우는 대신 끄기 · 봇과 예약 작업만 멈추고 파일은 그대로 (취소 후 프로필 끄기)")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .multilineTextAlignment(.center)
                        .accessibilityIdentifier("deleteProfile.parkHint")
                }
                if model.blockedText == nil {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(model.prompt).font(.footnote).foregroundStyle(Theme.muted)
                            .accessibilityIdentifier("deleteProfile.prompt")
                        TextField(model.profile.name, text: $model.typedName)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focused)
                            .font(.system(size: 16))
                            .foregroundStyle(Theme.strong)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 48)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.surfaceBorder))
                            .accessibilityIdentifier("deleteProfile.name")
                    }
                }
                if let failure = model.failure {
                    Text(failure.text)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.warn)
                        .accessibilityIdentifier("deleteProfile.failure")
                }
                Button {
                    Task {
                        if let outcome = await model.delete() {
                            dismiss()
                            onDeleted(outcome)
                        }
                    }
                } label: {
                    Text("삭제").frame(maxWidth: .infinity)
                }
                .buttonStyle(DestructiveCapsuleButtonStyle())
                .disabled(!model.canDelete)
                .accessibilityIdentifier("deleteProfile.delete")
                Button { dismiss() } label: { Text("취소").frame(maxWidth: .infinity) }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .accessibilityIdentifier("deleteProfile.cancel")
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.bg)
        .presentationDetents([.large])
        .interactiveDismissDisabled(model.deleting)
        .task { await model.load() }
    }

    @ViewBuilder
    private var stats: some View {
        if model.loadFailed {
            Text("불러오기 실패 · 서버 연결 확인 필요")
                .font(.footnote).foregroundStyle(Theme.warn)
        } else if model.check == nil {
            ProgressView().frame(minHeight: 48)
        } else {
            VStack(spacing: 0) {
                ForEach(Array(model.rows.enumerated()), id: \.offset) { index, row in
                    if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 16) }
                    HStack {
                        Text(row.title).foregroundStyle(Theme.strong)
                        Spacer(minLength: 12)
                        Text(row.value).foregroundStyle(Theme.muted)
                    }
                    .font(.system(size: 16))
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .accessibilityElement(children: .combine)
                }
            }
            .themeCard()
        }
    }
}

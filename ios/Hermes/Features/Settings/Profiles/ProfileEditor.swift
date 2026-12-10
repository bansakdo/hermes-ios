// 구현 목적: 프로필 편집(표시 이름·설명·성격·모델) 모델. 상세와 etag를 들고, 저장 결과를 알림 한 줄로 낸다.
// 디자인 패턴: 저장은 항상 마지막으로 받은 etag와 함께 보낸다. 서버가 409를 내면 덮어쓰지 않고 `다른 곳에서 바뀜`을 알리고,
// `다시 불러오기`로 새 상세를 받는다(D4). 반영 시점은 모델·추론이 다음 턴부터, 성격은 새 대화부터(D3).
// M13: 앱 대화 허용·자동 연결 후보(D4), 설명 자동 생성(D7), 아이콘(이모지·배경색·사진, D8)도 여기서 저장한다.
// 설명 생성이 도는 동안 서버는 정보·아이콘 저장을 409 `describe running`으로 거절한다. 그때는 `설명 생성 중`을 보이고
// 화면의 입력은 그대로 둔 채 다시 저장할 수 있게 한다.
import Foundation
import Observation

/// 저장 알림 한 줄(시안 6).
enum ProfileNotice: Equatable {
    /// afterRestart: 앱 대화 허용을 바꿨지만 게이트웨이가 플러그인을 다시 읽지 못했다(재시작해야 적용).
    enum Timing: Equatable { case nextTurn, newConversation, immediate, afterRestart }
    case saved(Timing)
    case conflict
    case failed(String)
    /// 끄기·켜기 결과(M12 4c).
    case parked, unparked
    case parkFailed(String), unparkFailed(String)
    /// 끄기·삭제가 진행 중인 대화 때문에 거부됨(서버 409 `conversations running`). 프로필은 그대로다.
    case liveSessions
    /// 삭제 결과(M12 4b). settling이면 core가 정체성 정리를 나중에 끝낸다.
    case deleted(settling: Bool)
    case deleteFailed(String)
    /// 설명 자동 생성 결과(M13 D7).
    case described, describeTimeout
    case describeFailed(String?)
    /// 설명 생성이 도는 중이라 정보·아이콘 저장이 거절됐다(입력은 그대로 남는다).
    case describeRunning
    /// 기억 화면 알림(M15). 문구는 ProfileMemoryStore가 정한 한 줄이고, ok가 아니면 warn.
    case memory(String, ok: Bool)

    /// 성공 알림(accent)이면 true. 나머지는 warn.
    var isSuccess: Bool {
        switch self {
        case .memory(_, let ok): ok
        case .saved, .parked, .unparked, .deleted, .described: true
        case .conflict, .failed, .parkFailed, .unparkFailed, .liveSessions, .deleteFailed, .describeTimeout, .describeFailed,
             .describeRunning: false
        }
    }

    var text: String {
        switch self {
        case .memory(let text, _): text
        case .deleted(let settling): settling ? "삭제됨 · 정리 진행 중" : "삭제됨"
        case .deleteFailed(let reason): "삭제 실패 · \(reason)"
        case .liveSessions: "진행 중인 대화 있음 · 끝난 뒤 다시"
        case .parked: "꺼짐"
        case .unparked: "켜짐"
        case .parkFailed(let reason): "끄기 실패 · \(reason)"
        case .unparkFailed(let reason): "켜기 실패 · \(reason)"
        case .saved(.nextTurn): "저장됨 · 다음 턴부터 반영"
        case .saved(.newConversation): "저장됨 · 새 대화부터 반영"
        case .saved(.immediate): "저장됨"
        case .saved(.afterRestart): "저장됨 · \(ProfileEditor.restartText)"
        case .described: "설명 생성됨"
        case .describeTimeout: "설명 생성 시간 초과"
        case .describeFailed(let reason): reason.map { "설명 생성 실패 · \($0)" } ?? "설명 생성 실패"
        case .describeRunning: "설명 생성 중 · 저장 안 됨"
        case .conflict: "다른 곳에서 바뀜 · 저장 안 됨"
        case .failed(let reason): "저장 실패 · \(reason)"
        }
    }
}

/// 아이콘 저장 때 사진을 어떻게 할지. replace는 앱이 정사각형 256px로 만든 JPEG.
enum ProfilePhotoChange: Equatable {
    case keep
    case replace(Data)
    case remove
}

/// 모델 시트에서 고른 값. 프로필은 항상 모델이 정해져 있어 `기본`(nil) 선택이 없다.
struct ProfileModelDraft: Equatable {
    var model: ModelRef?
    /// nil이면 보내지 않는다(서버가 기존 값을 두거나, 새 모델이 지원하지 않으면 지운다).
    var reasoning: String?

    init(model: ModelRef?, reasoning: String?) {
        self.model = model
        self.reasoning = reasoning
    }

    init(detail: ProfileDetail) {
        let s = detail.summary
        model = s.model.flatMap { id in s.provider.map { ModelRef(provider: $0, id: id) } }
        reasoning = detail.reasoningEffort
    }

    /// 모델을 바꾼 값. 새 모델이 지원하지 않는 추론 단계는 비운다.
    func selecting(_ ref: ModelRef, in catalog: ModelCatalog) -> ProfileModelDraft {
        var next = self
        next.model = ref
        if let reasoning = next.reasoning {
            let found = catalog.providers.first(where: { $0.slug == ref.provider })?.models.first(where: { $0.id == ref.id })
            if found?.supportsReasoning != true || found?.efforts.contains(where: { $0.value == reasoning }) != true {
                next.reasoning = nil
            }
        }
        return next
    }

    /// 서버에 보낼 변경(바뀐 것만). 바뀐 게 없으면 nil.
    func changes(from original: ProfileModelDraft) -> (model: ModelRef?, reasoning: String?)? {
        let newModel = model != original.model ? model : nil
        let newReasoning = reasoning != original.reasoning ? reasoning : nil
        if newModel == nil && newReasoning == nil { return nil }
        return (newModel, newReasoning)
    }
}

@Observable @MainActor
final class ProfileEditor {
    /// 성격 최대 크기(서버와 같은 64KB).
    static let soulLimitBytes = 64 * 1024

    private(set) var detail: ProfileDetail?
    private(set) var loadFailed = false
    private(set) var notice: ProfileNotice?
    private(set) var saving = false
    /// 끄기·켜기 요청 중.
    private(set) var parking = false
    /// 끄려다 자체 게이트웨이가 실행 중이라 거절당했다(앱에서 끌 수 없음 안내를 낸다).
    private(set) var ownGatewayRunning = false
    /// 성격을 받은 시점의 etag(서버는 config·profile·SOUL 전체 서명을 준다). 성격 저장은 편집 화면을 열 때 받은 이 값으로 보내
    /// 열기 전에 CLI가 바꾼 것도 409로 잡는다. 열 때마다 새로 받으므로 다른 저장 뒤에 낡을 일이 없다.
    private(set) var soulEtag = ""

    // M13
    /// 이 앱이 보낸 설명 생성 요청이 도는 중.
    private(set) var describing = false
    /// 서버가 `describe running`이라고 알려 왔다(다른 요청이나 시간 초과 뒤에도 남은 생성). 잠시 뒤 상세를 다시 받고 푼다.
    private(set) var describeBusy = false
    /// 직접 쓴 설명이 있어 서버가 생성을 거절했다: 화면이 `자동 생성으로 바꾸기` 확인을 띄운다.
    var overwritePrompt = false
    /// 앱 대화 토글 저장 중. 그동안 토글은 보낸 값(appChatPending)을 보인다.
    private(set) var appChatSaving = false
    private(set) var appChatPending: ProfileAppChat?
    /// 앱 대화 변경이 게이트웨이 재시작 뒤에야 적용된다(이 화면이 떠 있는 동안 안내를 남긴다).
    private(set) var restartPending = false

    nonisolated static let restartText = "게이트웨이 재시작 후 적용"

    @ObservationIgnored private let api: HermesAPI
    @ObservationIgnored let name: String
    /// 저장·다시 불러오기로 상세가 바뀔 때마다 불린다(목록이 같은 값을 보이게).
    @ObservationIgnored var onChange: ((ProfileDetail) -> Void)?

    /// 저장됨 알림을 거두기까지 시간(충돌·실패는 사용자가 처리할 때까지 둔다).
    @ObservationIgnored private let savedNoticeLifetime: Duration
    @ObservationIgnored private var clearTask: Task<Void, Never>?
    /// `describe running`을 받은 뒤 상세를 다시 받기까지 시간. 시간 초과 뒤 늦게 끝난 생성도 이때 반영된다.
    @ObservationIgnored private let busyRecheck: Duration
    @ObservationIgnored private var recheckTask: Task<Void, Never>?

    init(api: HermesAPI, name: String, detail: ProfileDetail? = nil, savedNoticeLifetime: Duration = .seconds(5),
         busyRecheck: Duration = .seconds(10)) {
        self.api = api
        self.name = name
        self.detail = detail
        self.savedNoticeLifetime = savedNoticeLifetime
        self.busyRecheck = busyRecheck
    }

    /// 설명 행에 `설명 생성 중`을 보이고 `설명 자동 생성`을 막는다.
    var describeInProgress: Bool { describing || describeBusy }

    static func soulTooLarge(_ text: String) -> Bool { text.utf8.count > soulLimitBytes }

    // MARK: 읽기

    func load() async {
        loadFailed = false
        do {
            adopt(try await api.profileDetail(name: name))
        } catch is CancellationError {
            return
        } catch {
            if detail == nil { loadFailed = true }
        }
    }

    /// 성격 전문. 실패하면 nil(알림은 건드리지 않는다).
    func loadSoul() async -> String? {
        do {
            let soul = try await api.profileSoul(name: name)
            soulEtag = soul.etag
            return soul.text
        } catch {
            return nil
        }
    }

    func loadCatalog() async -> ModelCatalog? {
        try? await api.profileModels(name: name)
    }

    /// `다시 불러오기`: 알림을 지우고 새 상세를 받는다. 성공하면 true.
    @discardableResult
    func reload() async -> Bool {
        do {
            adopt(try await api.profileDetail(name: name))
            clearNotice()
            return true
        } catch {
            return false
        }
    }

    func clearNotice() {
        clearTask?.cancel()
        notice = nil
    }

    // MARK: 쓰기

    /// 바뀐 필드만 보낸다. 둘 다 그대로면 서버를 부르지 않고 true.
    func saveMeta(displayName: String, description: String) async -> Bool {
        guard let detail else { return false }
        let name = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let desc = description.trimmingCharacters(in: .whitespacesAndNewlines)
        let sendName = name != detail.summary.displayName ? name : nil
        let sendDesc = desc != detail.summary.description ? desc : nil
        if sendName == nil && sendDesc == nil { return true }
        return await write(timing: .immediate) {
            self.adopt(try await self.api.saveProfileMeta(name: self.name, displayName: sendName, description: sendDesc,
                                                          etag: detail.etag))
        }
    }

    func saveSoul(_ text: String) async -> Bool {
        if Self.soulTooLarge(text) {
            show(.failed("64KB 초과"))
            return false
        }
        return await write(timing: .newConversation) {
            let saved = try await self.api.saveProfileSoul(name: self.name, text: text, etag: self.soulEtag)
            self.soulEtag = saved.etag
            if var d = self.detail {
                d.soulBytes = saved.text.utf8.count
                d.etag = saved.etag
                self.adopt(d)
            }
        }
    }

    func saveModel(_ draft: ProfileModelDraft) async -> Bool {
        guard let detail else { return false }
        guard let change = draft.changes(from: ProfileModelDraft(detail: detail)) else { return true }
        return await write(timing: .nextTurn) {
            self.adopt(try await self.api.saveProfileConfig(name: self.name, model: change.model,
                                                            reasoning: change.reasoning, etag: detail.etag))
        }
    }

    // MARK: 앱 대화(M13 D4)

    /// 토글이 보일 값: 저장 중이면 보낸 값, 아니면 서버 값.
    var appChat: ProfileAppChat? { appChatPending ?? detail?.summary.appChat }

    /// 켜고 끄기. 끌 때는 자동 연결 후보도 함께 꺼진다(서버가 지운다). 실패하면 토글은 서버 값으로 돌아간다.
    func setAppChat(enabled: Bool, autoRoute: Bool) async {
        guard !appChatSaving, detail != nil else { return }
        appChatSaving = true
        appChatPending = ProfileAppChat(enabled: enabled, autoRoute: enabled && autoRoute)
        defer {
            appChatSaving = false
            appChatPending = nil
        }
        do {
            let result = try await api.setProfileAppChat(name: name, enabled: enabled, autoRoute: enabled ? autoRoute : nil)
            adopt(result.detail)
            if result.restartRequired { restartPending = true }
            show(.saved(result.restartRequired ? .afterRestart : .immediate))
        } catch is CancellationError {
            return
        } catch {
            show(.failed(Self.appChatReason(error)))
        }
    }

    static func appChatReason(_ error: Error) -> String {
        switch error as? APIError {
        case .badRequest("default profile"): "기본 프로필"
        case .badRequest("standalone profile"): "별도 게이트웨이"
        case .badRequest("parked profile"): "꺼진 프로필"
        case .profileConflict("app plugin disabled"): "앱 플러그인 꺼짐"
        case .profileConflict("app plugin not installed"): "앱 플러그인 없음"
        case .profileConflict("app plugin path in use"): "플러그인 경로 사용 중"
        default: reason(error)
        }
    }

    // MARK: 설명 자동 생성(M13 D7)

    /// 서버가 최대 60초 생성한다. 직접 쓴 설명이 있으면 overwritePrompt를 켜고(확인 뒤 overwrite: true로 다시),
    /// 이미 생성 중이면 `설명 생성 중`으로 둔다. 시간 초과·실패 뒤에도 상세를 다시 받는다(늦게 끝난 생성이 들어올 수 있다).
    func describe(overwrite: Bool = false) async {
        guard !describeInProgress, detail != nil else { return }
        describing = true
        do {
            let fresh = try await api.describeProfile(name: name, overwrite: overwrite)
            describing = false
            adopt(fresh)
            show(.described)
        } catch is CancellationError {
            describing = false
        } catch {
            describing = false
            switch error as? APIError {
            case .profileConflict("user description"):
                overwritePrompt = true
            case .profileConflict("describe running"):
                markDescribeBusy()
            case .server(504):
                show(.describeTimeout)
                await load()
                scheduleRecheck()
            case .server(502):
                show(.describeFailed(nil))
                await load()
            default:
                show(.describeFailed(Self.reason(error)))
                await load()
            }
        }
    }

    /// 서버에서 설명 생성이 도는 중: 표시를 켜고, 잠시 뒤 상세를 다시 받으며 푼다(아직 돌면 다음 저장이 다시 알려 준다).
    private func markDescribeBusy() {
        describeBusy = true
        scheduleRecheck()
    }

    private func scheduleRecheck() {
        recheckTask?.cancel()
        recheckTask = Task { [weak self, busyRecheck] in
            try? await Task.sleep(for: busyRecheck)
            guard !Task.isCancelled, let self else { return }
            await self.load()
            self.describeBusy = false
        }
    }

    // MARK: 아이콘(M13 D8)

    /// 이모지·배경색이 바뀌었으면 PUT /icon(etag 포함), 사진은 올리거나 지운다. 바뀐 게 없으면 서버를 부르지 않고 true.
    /// 아이콘은 저장됐는데 사진이 실패하면 상세는 저장된 아이콘을 들고, 다시 저장하면 사진만 다시 보낸다.
    func saveIcon(emoji: String?, color: String?, photo: ProfilePhotoChange) async -> Bool {
        guard let detail else { return false }
        let emoji = emoji.flatMap { $0.isEmpty ? nil : $0 }
        let current = detail.summary.icon ?? ProfileIcon()
        let iconChanged = emoji != current.emoji || color != current.color
        if !iconChanged && photo == .keep { return true }
        return await write(timing: .immediate) {
            if iconChanged {
                self.adopt(try await self.api.saveProfileIcon(name: self.name, emoji: emoji, color: color, etag: detail.etag))
            }
            switch photo {
            case .keep: break
            case .replace(let data): self.adopt(try await self.api.uploadProfileAvatar(name: self.name, data: data, mime: "image/jpeg"))
            case .remove: self.adopt(try await self.api.deleteProfileAvatar(name: self.name))
            }
        }
    }

    // MARK: 끄기·켜기

    /// 끌 수 있는 프로필인가: default·standalone·자체 게이트웨이 실행 중이 아니어야 한다.
    var canPark: Bool {
        guard let s = detail?.summary else { return false }
        return !s.isDefault && !s.standalone && !ownGatewayRunning
    }

    func park() async { await setParked(true) }
    func unpark() async { await setParked(false) }

    private func setParked(_ park: Bool) async {
        guard !parking, var d = detail else { return }
        parking = true
        defer { parking = false }
        do {
            let result = park ? try await api.parkProfile(name: name) : try await api.unparkProfile(name: name)
            guard result.confirmed else {
                // 서버가 표식은 바꿨지만 게이트웨이 응답을 확인 못 했다: 성공으로 알리지 않고 실제 상태를 다시 받는다.
                if let fresh = try? await api.profileDetail(name: name) { adopt(fresh) }
                show(park ? .parkFailed("확인 안 됨") : .unparkFailed("확인 안 됨"))
                return
            }
            d.summary.parked = result.parked
            d.summary.served = result.served
            adopt(d)
            show(park ? .parked : .unparked)
        } catch is CancellationError {
            return
        } catch {
            if case .badRequest("profile gateway running") = error as? APIError { ownGatewayRunning = true }
            if case .profileConflict("conversations running") = error as? APIError {
                show(.liveSessions)
                return
            }
            let reason = Self.parkReason(error)
            show(park ? .parkFailed(reason) : .unparkFailed(reason))
        }
    }

    static func parkReason(_ error: Error) -> String {
        if case .badRequest(let message) = error as? APIError {
            switch message {
            case "default profile": return "기본 프로필"
            case "standalone profile": return "별도 게이트웨이"
            case "profile gateway running": return "게이트웨이 실행 중"
            default: return "요청 거절"
            }
        }
        return reason(error)
    }

    private func write(timing: ProfileNotice.Timing, _ body: () async throws -> Void) async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        do {
            try await body()
            show(.saved(timing))
            return true
        } catch is CancellationError {
            return false
        } catch APIError.conflict {
            show(.conflict)
            return false
        } catch APIError.profileConflict("describe running") {
            markDescribeBusy()
            show(.describeRunning)
            return false
        } catch {
            show(.failed(Self.reason(error)))
            return false
        }
    }

    /// 알림을 띄운다. 저장됨이면 잠시 뒤 스스로 거둔다(어느 화면에 떠 있든).
    private func show(_ new: ProfileNotice) {
        clearTask?.cancel()
        notice = new
        guard new.isSuccess else { return }
        clearTask = Task { [weak self, savedNoticeLifetime] in
            try? await Task.sleep(for: savedNoticeLifetime)
            guard !Task.isCancelled, let self, self.notice == new else { return }
            self.notice = nil
        }
    }

    private func adopt(_ new: ProfileDetail) {
        detail = new
        onChange?(new)
    }

    /// 실패 이유 한 토막(명사형).
    static func reason(_ error: Error) -> String {
        switch error as? APIError {
        case .badRequest(let message): badRequestReason(message)
        case .unreachable: "서버 연결 확인 필요"
        case .unauthorized: "토큰 확인 필요"
        case .notFound: "프로필 없음"
        case .server(413): "64KB 초과"
        case .profileConflict("describe running"): "설명 생성 중"
        case .profileConflict: "요청 거절"
        default: "서버 오류"
        }
    }

    private static func badRequestReason(_ message: String) -> String {
        switch message {
        case "model switch rejected": "모델 변경 거절"
        case "unknown model": "알 수 없는 모델"
        case "reasoning not offered by this model": "추론 강도 미지원"
        case "invalid emoji": "이모지 확인 필요"
        case "invalid color": "색상 코드 확인 필요"
        case "file too large": "2MB 초과"
        case "unsupported image", "image too large": "사진 형식 확인 필요"
        default: "요청 거절"
        }
    }
}

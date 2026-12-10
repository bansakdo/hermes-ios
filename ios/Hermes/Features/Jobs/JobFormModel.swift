// 구현 목적: 작업 폼의 순수 상태. 검증·서버 본문 변환·수정 때 채우기·복제를 화면과 떼어 테스트한다.
import Foundation

struct JobFormModel: Equatable {
    enum ScheduleKind: String, CaseIterable, Identifiable {
        case interval, daily, weekly, cron
        var id: String { rawValue }
        var title: String {
            switch self {
            case .interval: "간격"
            case .daily: "매일"
            case .weekly: "매주"
            case .cron: "직접(cron)"
            }
        }
    }

    static let inboxTarget = "hermes-app"
    static let nameMax = 80
    static let promptMax = 4000
    static let copySuffix = " 복사본"
    /// 일요일(0)부터 토요일(6).
    static let weekdayNames = ["일", "월", "화", "수", "목", "금", "토"]

    var name = ""
    var prompt = ""
    var scheduleKind: ScheduleKind = .daily
    var intervalMinutes = 60
    /// 24시간제 `HH:MM`.
    var time = "09:00"
    var weekdays: Set<Int> = []
    var cronExpr = ""
    var targets: Set<String> = [JobFormModel.inboxTarget]
    /// nil = 기본 모델 사용(providerlessModel이 없을 때).
    var model: ModelRef?
    /// 공급자 없이 고정된 모델 id(코어가 허용, 기본 공급자로 실행). 앱에서는 고를 수 없어 보여 주기만 하고,
    /// 다른 모델을 고르기 전까지 그대로 둔다.
    var providerlessModel: String?
    /// nil = 기본. 고른 모델의 efforts 중 하나여야 한다(D2).
    var reasoning: String?
    var enabled = true
    /// false면 할 일·일정은 앱에서 고칠 수 없다(스크립트·no_agent·일회성). 본문에도 싣지 않는다.
    var editable = true

    init() {}

    /// 서버가 준 form으로 채운다.
    init(form: JobFormData) {
        name = form.name
        prompt = form.prompt
        targets = Set(form.deliver)
        if let pin = form.model {
            if let provider = pin.provider { model = ModelRef(provider: provider, id: pin.id) } else { providerlessModel = pin.id }
        }
        reasoning = form.reasoning
        enabled = form.enabled
        editable = form.editable
        guard let spec = form.schedule else { return }
        switch spec.kind {
        case "interval":
            scheduleKind = .interval
            intervalMinutes = spec.minutes ?? 60
        case "daily":
            scheduleKind = .daily
            time = spec.time ?? time
        case "weekly":
            scheduleKind = .weekly
            time = spec.time ?? time
            weekdays = Set(spec.days ?? [])
        default:
            scheduleKind = .cron
            cronExpr = spec.expr ?? ""
        }
    }

    var chatSettings: ChatSettings {
        get { ChatSettings(model: model, reasoning: reasoning) }
        set { model = newValue.model; reasoning = newValue.reasoning }
    }

    /// 모델을 바꾼다(nil = 기본 모델 사용). 새 모델이 지원하지 않는 추론 강도는 기본으로 되돌린다(D2).
    mutating func selectModel(_ ref: ModelRef?, catalog: ModelCatalog?) {
        providerlessModel = nil
        guard let catalog else { model = ref; return }
        guard let target = ref ?? catalog.defaultRef else { model = nil; return }
        chatSettings = catalog.selecting(target, in: chatSettings)
    }

    /// 모델 칸에 보일 이름.
    var modelTitle: String { model?.id ?? providerlessModel ?? "기본 모델 사용" }

    /// 복제본: 같은 값에 이름 뒤 ` 복사본`(80자를 넘지 않게 앞 이름을 줄인다).
    func duplicated() -> JobFormModel {
        var copy = self
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        copy.name = String(trimmed.prefix(Self.nameMax - Self.copySuffix.count)) + Self.copySuffix
        return copy
    }

    /// 일정 입력을 서버 형식으로. 형식이 안 맞으면 nil.
    var scheduleSpec: [String: Any]? {
        switch scheduleKind {
        case .interval:
            guard (1...525_600).contains(intervalMinutes) else { return nil }
            return ["kind": "interval", "minutes": intervalMinutes]
        case .daily:
            guard Self.isClock(time) else { return nil }
            return ["kind": "daily", "time": time]
        case .weekly:
            guard Self.isClock(time), !weekdays.isEmpty else { return nil }
            return ["kind": "weekly", "days": weekdays.sorted(), "time": time]
        case .cron:
            let fields = cronExpr.split(whereSeparator: \.isWhitespace)
            guard fields.count == 5 else { return nil }
            return ["kind": "cron", "expr": fields.joined(separator: " ")]
        }
    }

    /// 문제가 있으면 명사형 안내 문구, 없으면 nil.
    func validate() -> String? {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedName.isEmpty { return "이름 필요" }
        if trimmedName.count > Self.nameMax { return "이름 \(Self.nameMax)자 초과" }
        if editable {
            let trimmedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedPrompt.isEmpty { return "할 일 필요" }
            if trimmedPrompt.count > Self.promptMax { return "할 일 \(Self.promptMax)자 초과" }
            if scheduleKind == .weekly, weekdays.isEmpty { return "요일 필요" }
            if scheduleSpec == nil { return "일정 형식 오류" }
        }
        if targets.isEmpty { return "받을 곳 필요" }
        return nil
    }

    /// POST 본문(전체 값). 수정(PATCH)은 changes(from:)로 바뀐 칸만 보낸다.
    func payload() -> [String: Any] {
        let modelValue: Any
        if let model {
            modelValue = ["provider": model.provider, "id": model.id]
        } else if let providerlessModel {
            modelValue = ["provider": NSNull(), "id": providerlessModel] as [String: Any]
        } else {
            modelValue = NSNull()
        }
        let reasoningValue: Any = reasoning ?? NSNull()
        var body: [String: Any] = [
            "name": name.trimmingCharacters(in: .whitespacesAndNewlines),
            "deliver": targets.sorted(),
            "model": modelValue,
            "reasoning": reasoningValue,
            "enabled": enabled,
        ]
        if editable {
            body["prompt"] = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if let spec = scheduleSpec { body["schedule"] = spec }
        }
        return body
    }

    /// PATCH 본문: 불러온 폼(original)에서 바뀐 칸만. 안 바뀐 일정을 다시 보내면 코어가 다음 실행 시각을 지금 기준으로
    /// 다시 잡고 대기 중인 지금 실행을 지우며, 안 바꾼 사용 여부를 보내면 그 사이 목록에서 한 일시정지를 되돌린다.
    func changes(from original: JobFormModel) -> [String: Any] {
        let old = original.payload()
        return payload().filter { key, value in !Self.sameJSON(value, old[key]) }
    }

    private static func sameJSON(_ a: Any, _ b: Any?) -> Bool {
        guard let b else { return false }
        func text(_ v: Any) -> Data? { try? JSONSerialization.data(withJSONObject: ["v": v], options: [.sortedKeys]) }
        guard let x = text(a), let y = text(b) else { return false }
        return x == y
    }

    private static func isClock(_ text: String) -> Bool {
        let parts = text.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 2, parts[1].count == 2,
              let h = Int(parts[0]), let m = Int(parts[1]) else { return false }
        return (0..<24).contains(h) && (0..<60).contains(m)
    }
}

// 구현 목적: 그룹 대화의 표시 규칙(구성 줄, 요청 상태, @멤버 지정, 만들기 검증, 문구)을 화면에서 떼어 낸 순수 함수.
import Foundation

enum GroupPresentation {
    static let composerPlaceholder = "진행자에게 · @로 멤버 지정"
    static let minMembers = 1
    static let maxMembers = 5

    /// `기본·dev·ops`: 진행자 먼저, 이름을 모르면 프로필 id.
    static func memberLine(_ g: GroupInfo, names: [String: String]) -> String {
        ([g.facilitator] + g.members).map { names[$0] ?? $0 }.joined(separator: "·")
    }

    /// 요청이 도는 동안의 상태 문구. 쉬는 중(idle)이나 모르는 값은 nil.
    static func stateText(_ s: String) -> String? {
        switch s {
        case "running", "executing": "진행 중"
        case "awaiting_plan": "계획 확인 대기"
        default: nil
        }
    }

    /// 맨 앞 `@<프로필 id 또는 표시 이름>`이 멤버를 가리키면 그 프로필 id. 뒤에는 공백이나 끝이 와야 한다.
    static func mention(in text: String, members: [String], names: [String: String] = [:]) -> String? {
        guard text.hasPrefix("@") else { return nil }
        let rest = String(text.dropFirst()).lowercased()
        var best: (id: String, len: Int)?
        for id in members {
            for candidate in [id, names[id]].compactMap({ $0 }) where !candidate.isEmpty {
                let name = candidate.lowercased()
                guard rest.hasPrefix(name) else { continue }
                let after = rest.dropFirst(name.count)
                guard after.isEmpty || after.first!.isWhitespace || ",:，".contains(after.first!) else { continue }
                if best == nil || name.count > best!.len { best = (id, name.count) }
            }
        }
        return best?.id
    }

    /// 만들기·고치기 입력 검증. 통과하면 nil.
    static func validate(facilitator: String?, members: [String]) -> String? {
        guard let facilitator, !facilitator.isEmpty else { return "진행자 선택 필요" }
        guard (minMembers...maxMembers).contains(members.count) else { return "멤버 1~5명" }
        if members.contains(facilitator) { return "진행자는 멤버와 달라야 함" }
        if Set(members).count != members.count { return "멤버 중복" }
        return nil
    }

    /// 진행자가 멤버에게 일을 넘긴 줄.
    static func askLine(member: String) -> String { "→ \(member)" }

    // MARK: - 화면용 도우미

    static let lockedText = "진행 중에는 바꿀 수 없음"
    static let planConfirmNote = "켜면 진행자가 계획을 올리고, 승인 전에는 의견만 내고 바꾸지 않음"
    static let createFailedText = "만들기 실패 · 연결 확인 필요"
    static let saveFailedText = "저장 실패 · 연결 확인 필요"
    static let planRevise = "고치기"
    static let planApprove = "이대로 진행"
    static let revisePlaceholder = "수정 의견"
    static let reviseTitle = "계획 고치기"
    static let reviseSendFailed = "전송 실패 · 연결 확인 필요"

    /// 프로필 id → 표시 이름. 기본 프로필은 `default` 키.
    static func names(_ profiles: [ProfileSummary]) -> [String: String] {
        var map: [String: String] = [:]
        for p in profiles { map[ProfileChat.requestName(p)] = ProfilePresentation.title(p) }
        return map
    }

    /// 고를 수 있는 프로필 id(요청에 보낼 이름)와 표시 이름. 앱 대화 허용·서빙 중·꺼짐 아님·자체 게이트웨이 아님.
    /// 이미 구성에 들어 있는 id는 지금은 못 쓰더라도 목록에 남긴다(보여 주고 바꾸게).
    static func candidates(_ profiles: [ProfileSummary], keeping current: [String] = []) -> [(id: String, title: String)] {
        let names = names(profiles)
        var ids = ProfileChat.selectable(profiles).map(ProfileChat.requestName)
        for id in current where !ids.contains(id) { ids.append(id) }
        return ids.map { ($0, names[$0] ?? ($0 == "default" ? "기본" : $0)) }
    }

    /// 요청이 도는 중인지(구성 변경 불가·멈추기 가능).
    static func isActive(_ g: GroupInfo?) -> Bool { g.flatMap { stateText($0.requestState) } != nil }

    /// 목록 둘째 줄: `기본·dev·ops`, 요청이 돌면 뒤에 상태.
    static func rowLine(_ g: GroupInfo, names: [String: String]) -> String {
        [memberLine(g, names: names), stateText(g.requestState)].compactMap { $0 }.joined(separator: " · ")
    }

    /// `group_ask` 도구 인자(JSON)의 member. 읽을 수 없으면 nil.
    static func askMember(args: String?) -> String? {
        guard let data = args?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let member = obj["member"] as? String, !member.isEmpty else { return nil }
        return member
    }

    /// 그룹 대화에서 `→ 멤버` 줄로 보일 `group_ask` 카드의 멤버. 도구가 실패했거나 결과에 `error`가 있으면(멤버 아님 등)
    /// nil: 일반 도구 카드로 보인다.
    static func askMember(_ call: ToolCall) -> String? {
        guard call.name == "group_ask", call.status != "failed", !resultHasError(call.result) else { return nil }
        return askMember(args: call.args)
    }

    private static func resultHasError(_ result: String?) -> Bool {
        guard let data = result?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
        return obj["error"] != nil
    }

    /// 요청이 도는 동안 막히는 변경인지: 진행자·멤버나 계획 확인을 바꾸면 서버가 409로 거절한다.
    static func changeLocked(lineupChanged: Bool, planConfirmChanged: Bool, active: Bool) -> Bool {
        active && (lineupChanged || planConfirmChanged)
    }

    /// 서버 실패를 화면 문구로. 구성 변경 중 409는 잠금 문구, 400은 서버가 준 사유.
    static func failureText(_ error: Error, creating: Bool) -> String {
        switch error {
        case APIError.conflict: return lockedText
        case APIError.badRequest(let reason):
            return reason.hasPrefix("profile not eligible") ? "멤버 프로필 사용 불가 · 앱 대화 확인 필요" : "입력 확인 필요"
        default: return creating ? createFailedText : saveFailedText
        }
    }

    /// 한 멤버를 켜고 끈 새 멤버 목록(최대 5명, 진행자는 들어가지 않는다).
    static func toggled(_ members: [String], _ id: String, facilitator: String?) -> [String] {
        if let i = members.firstIndex(of: id) { var m = members; m.remove(at: i); return m }
        guard id != facilitator, members.count < maxMembers else { return members }
        return members + [id]
    }

    /// 대화 줄을 어떤 카드로 그릴지. 계획 카드(group_plan)는 플러그인이 system 메시지로 저장하므로 role과 무관하게 먼저 가른다.
    enum Card: Equatable { case plan, waitLine, prompt, message }

    static func card(isGroup: Bool, role: Role, promptId: String?, promptKind: String?) -> Card {
        guard let promptId, !promptId.isEmpty else { return .message }
        if promptKind == "group_plan" { return .plan }
        // 제안 카드는 일반 대화에 달린다. 알려진 카드라 대기 줄이 아니라 카드로 그린다.
        if promptKind == "group_proposal" { return .prompt }
        if isGroup, role == .system { return .waitLine }
        return promptKind == nil ? .message : .prompt
    }

    enum ReviseFailure: Equatable { case closed, retry }

    /// 고치기 전송이 실패했을 때: 카드가 이미 닫혔으면 안내만, 아직 열려 있으면 다시 시도.
    static func reviseFailure(promptStillOpen: Bool) -> ReviseFailure { promptStillOpen ? .retry : .closed }

    static let planClosedText = "이미 처리된 계획"
}

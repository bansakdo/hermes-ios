// 구현 목적: 프로필 목록·상세에 보일 문구와 배지를 모델에서 계산한다(화면은 이 값을 그대로 그린다).
import Foundation

struct ProfileBadge: Equatable, Sendable {
    enum Tone: Equatable, Sendable { case accent, warn, plain }
    var text: String
    var tone: Tone
}

enum ProfileBadges {
    /// 기본, 별도 게이트웨이, 꺼짐, 작업 N(0이면 없음) 순서.
    static func `for`(_ profile: ProfileSummary) -> [ProfileBadge] {
        var badges: [ProfileBadge] = []
        if profile.isDefault { badges.append(.init(text: "기본", tone: .accent)) }
        if profile.standalone { badges.append(.init(text: "별도 게이트웨이", tone: .warn)) }
        if profile.parked { badges.append(.init(text: "꺼짐", tone: .warn)) }
        if profile.cronCount > 0 { badges.append(.init(text: "작업 \(profile.cronCount)", tone: .plain)) }
        return badges
    }
}

struct ProfileStateCell: Equatable, Sendable {
    var title: String
    var caption: String
    /// 꺼진 프로필의 상태 칸은 경고색이다.
    var isWarn = false
}

enum ProfilePresentation {
    /// 목록 줄의 큰 이름: 표시 이름, 없으면 영문 이름(기본은 `기본`).
    static func title(_ p: ProfileSummary) -> String {
        if !p.displayName.isEmpty { return p.displayName }
        return p.isDefault ? "기본" : p.name
    }

    /// 큰 이름 옆의 영문 이름. 큰 이름과 같으면 없다.
    static func slug(_ p: ProfileSummary) -> String? {
        title(p) == p.name ? nil : p.name
    }

    /// `gpt-6.2-sol · medium`. 모델이 없으면 `모델 미설정`.
    static func modelLine(model: String?, effort: String?) -> String {
        guard let model, !model.isEmpty else { return "모델 미설정" }
        if let effort, !effort.isEmpty { return "\(model) · \(effort)" }
        return model
    }

    /// 목록 머리말: `13개 · 기본 게이트웨이에서 11개 실행`.
    static func listHeader(_ profiles: [ProfileSummary]) -> String {
        let running = profiles.filter { !$0.standalone && $0.served }.count
        return "\(profiles.count)개 · 기본 게이트웨이에서 \(running)개 실행"
    }

    /// 0B · 512B · 2.1KB · 12KB · 1.5MB. 10 미만은 소수 한 자리(.0은 뺀다).
    static func byteText(_ bytes: Int) -> String {
        func scaled(_ value: Double, _ unit: String) -> String {
            if value >= 10 { return "\(Int(value.rounded()))\(unit)" }
            let text = String(format: "%.1f", value)
            return (text.hasSuffix(".0") ? String(text.dropLast(2)) : text) + unit
        }
        if bytes < 1024 { return "\(bytes)B" }
        if bytes < 1024 * 1024 { return scaled(Double(bytes) / 1024, "KB") }
        return scaled(Double(bytes) / (1024 * 1024), "MB")
    }

    /// 연결된 채널: 기본 설정의 Discord 채널 경로 중 이 프로필로 연결된 수(`Discord 1`). 없으면 `없음`.
    static func channelsText(routed: Int) -> String {
        routed > 0 ? "Discord \(routed)" : "없음"
    }

    /// 상세 상태 칸 4개(시안 2·9): 실행 방식(꺼지면 `꺼짐`), 채널, 예약 작업, 스킬·기억.
    static func stateCells(_ d: ProfileDetail) -> [ProfileStateCell] {
        let p = d.summary
        let first: ProfileStateCell = p.parked
            ? .init(title: "꺼짐", caption: "봇·예약 작업 멈춤", isWarn: true)
            : .init(title: p.standalone ? "별도" : "기본", caption: "게이트웨이에서 실행")
        return [
            first,
            .init(title: channelsText(routed: d.routedChannels), caption: "연결된 채널"),
            .init(title: "\(p.cronCount)개", caption: "예약 작업"),
            .init(title: "\(p.skillCount)개 · \(byteText(d.memoryBytes))", caption: "스킬 · 기억"),
        ]
    }

    /// 끄기 버튼 대신 보이는 안내. 끌 수 있으면 nil.
    static func parkGuidance(_ p: ProfileSummary, ownGatewayRunning: Bool = false) -> String? {
        if p.isDefault { return "기본 프로필은 끌 수 없음" }
        if p.standalone { return "별도 게이트웨이 프로필은 앱에서 끌 수 없음" }
        if ownGatewayRunning { return "자체 게이트웨이가 실행 중인 프로필은 앱에서 끌 수 없음" }
        return nil
    }

    // MARK: M13 앱 대화·설명 자동 생성

    static let appChatNote = "허용하면 새 대화에서 고를 수 있음. 자동 연결 후보면 첫 메시지 주제로 이 프로필을 고를 수 있음."
    static let describeNote = "설명은 자동 연결 판단에 쓰임."

    /// 앱 대화 섹션을 보일지: 서버가 지원하고(app_chat이 옴) default가 아닐 때(default는 늘 허용, 자동 연결 대상 아님).
    static func showsAppChat(_ p: ProfileSummary) -> Bool { p.appChat != nil && !p.isDefault }

    /// 앱 대화 토글을 못 바꾸는 이유(토글은 꺼진 채 보인다). 바꿀 수 있으면 nil.
    static func appChatGuidance(_ p: ProfileSummary) -> String? {
        if p.standalone { return "별도 게이트웨이 프로필은 앱 대화를 쓸 수 없음" }
        if p.parked { return "꺼진 프로필은 켠 뒤 바꿀 수 있음" }
        return nil
    }

    /// `설명 자동 생성`을 보일지: 서버가 지원하고(description_auto가 옴) default가 아닐 때(자동 연결 판단에 안 쓰임).
    static func showsDescribe(_ p: ProfileSummary) -> Bool { p.descriptionAuto != nil && !p.isDefault }

    /// `아이콘 바꾸기`를 보일지: 서버가 아이콘을 지원할 때(목록·상세에 icon이 옴).
    static func showsIconEditing(_ p: ProfileSummary) -> Bool { p.icon != nil }

    static let parkConfirmText = "끄면 이 프로필의 Discord 봇과 예약 작업이 멈춤. 설정·기억·대화 기록은 그대로이고 다시 켜면 바로 돌아옴."

    /// 도구 시트 꼬리말: 어느 플랫폼 기준 목록인지.
    static func toolsetsBasis(_ platform: String) -> String {
        platform == "cli" ? "CLI 기준 목록" : "\(platform) 기준 목록"
    }
}

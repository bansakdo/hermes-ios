// 구현 목적: 라이트 L4 / 다크 D3 테마. 색 토큰(동적 UIColor), 글자, 공용 스타일을 한곳에 둔다.
// 설계: 색은 코드로 정의하고(애셋 카탈로그 없음) 화면은 Theme 토큰만 쓴다. 다크·라이트는 시스템 설정을 따른다.
import SwiftUI
import UIKit

enum Theme {
    enum Token: CaseIterable {
        case bg, surface, surfaceBorder, composerBorder, hairline, chip
        /// 사용량 막대의 빈 트랙.
        case track
        case text, strong, muted, label, placeholder
        case primary, onPrimary, accent, warn, live
        case tabBar, tabIdle
        /// 안 읽음 배지·점 전용 빨강(사용자 결정 2026-11-17). 삭제 동작의 빨강은 destructive.
        case badge, onBadge
        /// 되돌릴 수 없는 삭제 동작 전용 빨강(사용자 결정 2026-11-19). 배지보다 라이트는 덜 쨍하고 다크는 같다. 경고·실패 문구는 warn.
        case destructive
        /// 질문 말풍선(사용자 결정 2026-11-20): surface 위에 accent를 섞은 바탕(라이트 12%, 다크 14%)과 accent 45% 테두리.
        case questionFill, questionBorder
        /// 넓은 화면 두 칸에서 왼쪽 목록의 고른 대화 바탕(시안 2026-12-04, 다크 #272841). 질문 바탕과 같은 accent 섞은 값.
        case selectedRow
        /// 떠 있는 패널(Duo 안쪽 화면의 채팅 목록) 뒤를 어둡게 덮는 막. 라이트 strong 30%, 다크 검정 55%.
        case scrim
        /// 시크릿 대화 바탕(시안 2026-12-08, 다크 #08080F): bg보다 한 단계 어둡다. 빨강 없이 바탕 명도로만 구별한다.
        case secretBg
        /// 시크릿 대화 화면 위 점선 안내 테두리(다크 #3A3A55).
        case secretRule
        /// 화면 아래 떠 있는 결과 알림(시크릿 대화 삭제됨) 바탕. 고른 행과 같은 accent 섞은 값(다크 #272841).
        case toast
        /// 도구 연결의 연결됨 점(시안 2026-12-12, 다크 #5FBF8A). 라이트는 흰 바탕 위 3:1 이상이 되게 어둡게.
        case connected
    }

    /// 0xRRGGBB와 알파. 알파는 탭 바·질문 테두리·막(scrim)만 1이 아니다.
    private struct RGBA {
        let hex: UInt32
        let alpha: CGFloat
        init(_ hex: UInt32, alpha: CGFloat = 1) { self.hex = hex; self.alpha = alpha }
        var ui: UIColor {
            UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                    blue: CGFloat(hex & 255) / 255, alpha: alpha)
        }
    }

    private static func values(_ token: Token) -> (light: RGBA, dark: RGBA) {
        switch token {
        case .bg: (RGBA(0xF8F6F1), RGBA(0x0D0D19))
        case .surface: (RGBA(0xFFFFFF), RGBA(0x171622))
        case .surfaceBorder: (RGBA(0xEFEBE3), RGBA(0x22223A))
        case .composerBorder: (RGBA(0xECE8DF), RGBA(0x26263C))
        case .track: (RGBA(0xECE8DF), RGBA(0x26263C))
        case .hairline: (RGBA(0xE7E3DA), RGBA(0x24243A))
        case .chip: (RGBA(0xECEBE4), RGBA(0x1E1F2F))
        case .text: (RGBA(0x2B2A27), RGBA(0xD5D1BF))
        case .strong: (RGBA(0x111010), RGBA(0xF2EEE0))
        case .muted: (RGBA(0x6B6860), RGBA(0x9C99A8))
        case .label: (RGBA(0x6B6860), RGBA(0x8A879A))
        case .placeholder: (RGBA(0x8C897F), RGBA(0x8A879A))
        case .primary: (RGBA(0xCF4A30), RGBA(0xF2EEE0))
        case .onPrimary: (RGBA(0xFFFFFF), RGBA(0x0D0D19))
        case .accent: (RGBA(0x0E7C86), RGBA(0x8C93FF))
        case .warn: (RGBA(0x9A5B00), RGBA(0xF5B357))
        case .live: (RGBA(0x34C759), RGBA(0x30D158))
        case .tabBar: (RGBA(0xF8F6F1, alpha: 0.96), RGBA(0x0D0D19, alpha: 0.95))
        case .tabIdle: (RGBA(0x6B6860), RGBA(0x8A879A))
        case .badge: (RGBA(0xE5383B), RGBA(0xFF5C5C))
        case .onBadge: (RGBA(0xFFFFFF), RGBA(0xFFFFFF))
        case .destructive: (RGBA(0xD64B4B), RGBA(0xFF5C5C))
        // surface(FFFFFF / 171622)에 accent(0E7C86 / 8C93FF)를 12% / 14% 섞은 값.
        case .questionFill: (RGBA(0xE2EFF0), RGBA(0x272841))
        case .questionBorder: (RGBA(0x0E7C86, alpha: 0.45), RGBA(0x8C93FF, alpha: 0.45))
        case .selectedRow: (RGBA(0xE2EFF0), RGBA(0x272841))
        case .scrim: (RGBA(0x111010, alpha: 0.3), RGBA(0x000000, alpha: 0.55))
        case .secretBg: (RGBA(0xEDEAE2), RGBA(0x08080F))
        case .secretRule: (RGBA(0xC9C4B8), RGBA(0x3A3A55))
        case .toast: (RGBA(0xE2EFF0), RGBA(0x272841))
        case .connected: (RGBA(0x2E8A57), RGBA(0x5FBF8A))
        }
    }

    /// 특정 모드의 고정 UIColor(테스트·UIKit 외형용).
    static func uiColor(_ token: Token, dark: Bool) -> UIColor {
        let v = values(token)
        return (dark ? v.dark : v.light).ui
    }

    /// 시스템 모드를 따라가는 동적 UIColor.
    static func dynamicUIColor(_ token: Token) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? uiColor(token, dark: true) : uiColor(token, dark: false) }
    }

    private static func color(_ token: Token) -> Color { Color(uiColor: dynamicUIColor(token)) }

    static let bg = color(.bg)
    static let surface = color(.surface)
    static let surfaceBorder = color(.surfaceBorder)
    static let composerBorder = color(.composerBorder)
    static let track = color(.track)
    static let hairline = color(.hairline)
    static let chip = color(.chip)
    static let text = color(.text)
    static let strong = color(.strong)
    static let muted = color(.muted)
    static let label = color(.label)
    static let placeholder = color(.placeholder)
    static let primary = color(.primary)
    static let onPrimary = color(.onPrimary)
    static let accent = color(.accent)
    static let warn = color(.warn)
    static let live = color(.live)
    static let tabBar = color(.tabBar)
    static let tabIdle = color(.tabIdle)
    /// 안 읽음 배지·점 전용 빨강.
    static let badge = color(.badge)
    static let onBadge = color(.onBadge)
    /// 삭제 동작(행·버튼·스와이프)의 빨강. 시스템 destructive 역할 대신 이 토큰을 명시한다.
    static let destructive = color(.destructive)
    /// 질문 말풍선 바탕과 테두리: 답변·흐린 도구 줄과 구별되게 accent를 살짝 띤다.
    static let questionFill = color(.questionFill)
    static let questionBorder = color(.questionBorder)
    /// 두 칸 화면 왼쪽 목록에서 고른 대화 행의 바탕.
    static let selectedRow = color(.selectedRow)
    /// 떠 있는 패널 뒤 어둡게 덮는 막.
    static let scrim = color(.scrim)
    /// 시크릿 대화 화면 바탕(목록·입력창 뒤).
    static let secretBg = color(.secretBg)
    /// 시크릿 안내 점선 테두리.
    static let secretRule = color(.secretRule)
    /// 떠 있는 결과 알림 바탕.
    static let toast = color(.toast)
    /// 도구 연결 목록의 연결됨·사용할 때 연결 점.
    static let connected = color(.connected)

    /// 확인(✓) 버튼 반전색(사용자 결정 2026-11-25): 맞춤 브랜드색이 아니라 시스템 label을 바탕, systemBackground를 글리프로.
    /// 다크는 흰 바탕+어두운 ✓, 라이트는 검정 바탕+흰 ✓.
    static let inverseFill = Color(uiColor: .label)
    static let inverseGlyph = Color(uiColor: .systemBackground)

    // MARK: 글자

    /// 홈 인사말: 라이트는 세리프, 다크는 산세리프 굵게. 홈 개편(2026-11-20)에서 40/34 → 30/28로 줄였다
    /// (같은 굵기의 세리프가 산세리프보다 작아 보여 라이트를 조금 크게 둔다).
    static func greetingFont(dark: Bool) -> Font {
        dark ? .system(size: 28, weight: .bold) : .system(size: 30, weight: .medium, design: .serif)
    }

    /// 앱 시작 때 한 번: 탭 바와 내비게이션 바 제목 색을 토큰으로 맞춘다.
    @MainActor static func configureAppearance() {
        let tab = UITabBarAppearance()
        tab.configureWithOpaqueBackground()
        tab.backgroundColor = dynamicUIColor(.tabBar)
        tab.shadowColor = dynamicUIColor(.hairline)
        for item in [tab.stackedLayoutAppearance, tab.inlineLayoutAppearance, tab.compactInlineLayoutAppearance] {
            item.normal.iconColor = dynamicUIColor(.tabIdle)
            item.normal.titleTextAttributes = [.foregroundColor: dynamicUIColor(.tabIdle)]
            item.selected.iconColor = dynamicUIColor(.primary)
            item.selected.titleTextAttributes = [.foregroundColor: dynamicUIColor(.primary)]
            item.normal.badgeBackgroundColor = dynamicUIColor(.badge)
            item.normal.badgeTextAttributes = [.foregroundColor: dynamicUIColor(.onBadge)]
        }
        UITabBar.appearance().standardAppearance = tab
        UITabBar.appearance().scrollEdgeAppearance = tab

        let title: [NSAttributedString.Key: Any] = [.foregroundColor: dynamicUIColor(.strong)]
        let nav = UINavigationBarAppearance()
        nav.configureWithDefaultBackground()
        nav.titleTextAttributes = title
        nav.largeTitleTextAttributes = title
        let edge = UINavigationBarAppearance()
        edge.configureWithTransparentBackground()
        edge.titleTextAttributes = title
        edge.largeTitleTextAttributes = title
        UINavigationBar.appearance().standardAppearance = nav
        UINavigationBar.appearance().compactAppearance = nav
        UINavigationBar.appearance().scrollEdgeAppearance = edge
    }
}

// MARK: - 공용 스타일

/// 섹션·날짜 라벨: 11pt, 자간 2(시안 0.18em 근사), label 색.
struct SectionLabel: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .tracking(2)
            .foregroundStyle(Theme.label)
    }
}

private struct ThemeCardModifier: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.surfaceBorder, lineWidth: 1))
    }
}

private struct ComposerContainerModifier: ViewModifier {
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 26, style: .continuous).strokeBorder(Theme.composerBorder, lineWidth: 1))
            .shadow(color: scheme == .dark ? .clear : Color(red: 17 / 255, green: 16 / 255, blue: 16 / 255).opacity(0.06),
                    radius: 12, x: 0, y: 6)
    }
}

extension View {
    /// 카드: surface 바탕, surfaceBorder 1pt, 모서리 20.
    func themeCard() -> some View { modifier(ThemeCardModifier()) }
    /// 입력창 컨테이너: surface, composerBorder, 모서리 26, 라이트에서만 그림자. 모드는 환경에서 읽는다.
    func composerContainer() -> some View { modifier(ComposerContainerModifier()) }
}

/// 주 버튼: primary 바탕, onPrimary 글자, 높이 44 이상 캡슐.
struct PrimaryCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.onPrimary)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .background(Theme.primary, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

/// 삭제 버튼: destructive 바탕, onPrimary 글자(다크에서도 흰 글자가 읽히도록 onBadge), 높이 44 이상 캡슐.
struct DestructiveCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(Theme.onBadge)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .background(Theme.destructive, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.8 : 1) : 0.4)
    }
}

/// 보조 버튼: 투명 바탕, hairline 테두리, strong 글자, 높이 44 이상 캡슐.
struct SecondaryCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.body.weight(.medium))
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 20)
            .frame(minHeight: 44)
            .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
            .contentShape(Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.6 : 1) : 0.4)
    }
}

/// 알약 칩: chip 바탕, 캡슐, 13pt.
struct Pill: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(Theme.text)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Theme.chip, in: Capsule())
    }
}

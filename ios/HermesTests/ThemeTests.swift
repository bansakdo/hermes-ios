// 구현 목적: L4(라이트)/D3(다크) 테마 토큰이 설계 표와 일치하는지, 홈 인사말 글꼴이 모드별로 다른지 검증한다.
import SwiftUI
import UIKit
import XCTest
@testable import Hermes

final class ThemeTests: XCTestCase {
    /// (토큰, 라이트 RGBA, 다크 RGBA). 설계 표를 그대로 옮긴 독립 기대값.
    private let spec: [(Theme.Token, String, String)] = [
        (.bg, "F8F6F1", "0D0D19"),
        (.surface, "FFFFFF", "171622"),
        (.surfaceBorder, "EFEBE3", "22223A"),
        (.composerBorder, "ECE8DF", "26263C"),
        (.track, "ECE8DF", "26263C"),
        (.hairline, "E7E3DA", "24243A"),
        (.chip, "ECEBE4", "1E1F2F"),
        (.text, "2B2A27", "D5D1BF"),
        (.strong, "111010", "F2EEE0"),
        (.muted, "6B6860", "9C99A8"),
        (.label, "6B6860", "8A879A"),
        (.placeholder, "8C897F", "8A879A"),
        (.primary, "CF4A30", "F2EEE0"),
        (.onPrimary, "FFFFFF", "0D0D19"),
        (.accent, "0E7C86", "8C93FF"),
        (.warn, "9A5B00", "F5B357"),
        (.live, "34C759", "30D158"),
        (.tabBar, "F8F6F1F5", "0D0D19F2"),   // 알파 0.96 → F5, 0.95 → F2
        (.tabIdle, "6B6860", "8A879A"),
        (.badge, "E5383B", "FF5C5C"),
        (.onBadge, "FFFFFF", "FFFFFF"),
        (.destructive, "D64B4B", "FF5C5C"),
        (.questionFill, "E2EFF0", "272841"),
        (.questionBorder, "0E7C8673", "8C93FF73"), // 알파 0.45 → 73
        (.selectedRow, "E2EFF0", "272841"),
        (.scrim, "1110104D", "0000008C"),  // 알파 0.3 → 4D, 0.55 → 8C
        (.secretBg, "EDEAE2", "08080F"),
        (.secretRule, "C9C4B8", "3A3A55"),
        (.toast, "E2EFF0", "272841"),
        (.connected, "2E8A57", "5FBF8A"),
    ]

    private func rgba(_ color: UIColor) -> [CGFloat] {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        return [r, g, b, a].map { $0 * 255 }
    }

    private func expected(_ hex: String) -> [CGFloat] {
        let v = UInt64(hex, radix: 16)!
        if hex.count == 8 {
            return [CGFloat((v >> 24) & 255), CGFloat((v >> 16) & 255), CGFloat((v >> 8) & 255), CGFloat(v & 255)]
        }
        return [CGFloat((v >> 16) & 255), CGFloat((v >> 8) & 255), CGFloat(v & 255), 255]
    }

    func testTokensMatchSpec() {
        XCTAssertEqual(spec.count, 30)
        XCTAssertEqual(Set(Theme.Token.allCases).count, 30)
        for (token, light, dark) in spec {
            for (isDark, hex) in [(false, light), (true, dark)] {
                let actual = rgba(Theme.uiColor(token, dark: isDark))
                let want = expected(hex)
                for i in 0..<4 {
                    XCTAssertEqual(actual[i], want[i], accuracy: 1.0, "\(token) dark=\(isDark) channel \(i)")
                }
            }
        }
    }

    /// 질문 바탕은 surface 위에 accent를 라이트 12%, 다크 14% 섞은 값이다.
    func testQuestionFillIsAccentOverSurface() {
        for (dark, amount) in [(false, 0.12), (true, 0.14)] {
            let surface = rgba(Theme.uiColor(.surface, dark: dark))
            let accent = rgba(Theme.uiColor(.accent, dark: dark))
            let fill = rgba(Theme.uiColor(.questionFill, dark: dark))
            for i in 0..<3 {
                XCTAssertEqual(fill[i], surface[i] * (1 - amount) + accent[i] * amount, accuracy: 1.0, "dark=\(dark) channel \(i)")
            }
        }
    }

    func testDynamicColorResolvesPerTrait() {
        let ui = UIColor(Theme.bg)
        let light = ui.resolvedColor(with: UITraitCollection(userInterfaceStyle: .light))
        let dark = ui.resolvedColor(with: UITraitCollection(userInterfaceStyle: .dark))
        XCTAssertEqual(rgba(light)[0], 0xF8, accuracy: 1)
        XCTAssertEqual(rgba(dark)[0], 0x0D, accuracy: 1)
    }

    func testGreetingFontDiffersByScheme() {
        XCTAssertEqual(Theme.greetingFont(dark: false), .system(size: 30, weight: .medium, design: .serif))
        XCTAssertEqual(Theme.greetingFont(dark: true), .system(size: 28, weight: .bold))
        XCTAssertNotEqual(Theme.greetingFont(dark: false), Theme.greetingFont(dark: true))
    }

    @MainActor func testConfigureAppearanceTabBadgeAndNavBackground() {
        Theme.configureAppearance()
        let badge = UITabBar.appearance().standardAppearance.stackedLayoutAppearance.normal.badgeBackgroundColor
        XCTAssertNotNil(badge)
        for (style, dark) in [(UIUserInterfaceStyle.light, false), (.dark, true)] {
            let resolved = badge!.resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
            let want = rgba(Theme.uiColor(.badge, dark: dark))
            let got = rgba(resolved)
            for i in 0..<4 { XCTAssertEqual(got[i], want[i], accuracy: 1.0) }
        }
        // iOS 26의 기본 배경은 backgroundEffect가 nil일 수 있어, 투명 구성이 아니라 기본 구성과 같은지 비교한다.
        let def = UINavigationBarAppearance()
        def.configureWithDefaultBackground()
        let transparent = UINavigationBarAppearance()
        transparent.configureWithTransparentBackground()
        for nav in [UINavigationBar.appearance().standardAppearance, UINavigationBar.appearance().compactAppearance!] {
            XCTAssertEqual(nav.backgroundEffect, def.backgroundEffect)
            XCTAssertEqual(nav.backgroundColor, def.backgroundColor)
            XCTAssertEqual(nav.shadowColor, def.shadowColor)
        }
        let edge = UINavigationBar.appearance().scrollEdgeAppearance!
        XCTAssertEqual(edge.backgroundEffect, transparent.backgroundEffect)
        XCTAssertEqual(edge.backgroundColor, transparent.backgroundColor)
    }
}

import CoreText
import SwiftTerm
import UIKit
import XCTest
@testable import Hermes

final class TerminalThemeTests: XCTestCase {
    func testThemePalettesHave16Colors() {
        for dark in [false, true] {
            XCTAssertEqual(TerminalTheme.ansi(dark: dark).count, 16)
            XCTAssertEqual(TerminalTheme.palette(dark: dark).count, 16)
        }
    }

    func testNoRedInPalette() {
        // 빨강 자리(1, 9)는 안 읽음 배지 빨강과 다른 값이다(시안 --tr 값을 쓴다).
        let badge = [false: 0xE5383B as UInt32, true: 0xFF5C5C]
        for dark in [false, true] {
            let ansi = TerminalTheme.ansi(dark: dark)
            XCTAssertEqual(ansi[1], dark ? 0xFF8A7A : 0xB5422B)
            XCTAssertNotEqual(ansi[1], badge[dark])
            XCTAssertNotEqual(ansi[9], badge[dark])
            // 팔레트 어디에도 배지 빨강이 없다.
            XCTAssertFalse(ansi.contains(badge[dark]!))
        }
    }

    func testBackgroundAndForegroundMatchMockup() {
        XCTAssertEqual(TerminalTheme.background(dark: false), 0xFBFAF6)
        XCTAssertEqual(TerminalTheme.background(dark: true), 0x0A0A14)
        XCTAssertEqual(TerminalTheme.foreground(dark: false), 0x2B2A27)
        XCTAssertEqual(TerminalTheme.foreground(dark: true), 0xD5D1BF)
    }

    func testDemoBytesContainKorean() throws {
        let text = try XCTUnwrap(String(bytes: TerminalDemo.bytes, encoding: .utf8))
        XCTAssertTrue(text.contains("한글"))
        XCTAssertTrue(text.contains("\u{1B}["))
        XCTAssertTrue(text.contains("% hermes gateway status"))
    }

    func testSymbolsFontIsBundledAndRegistered() throws {
        // UIAppFonts로 등록돼 PostScript 이름으로 찾혀야 한다.
        let font = try XCTUnwrap(UIFont(name: NerdSymbolsFallback.fontName, size: 13))
        XCTAssertEqual(font.fontName, NerdSymbolsFallback.fontName)
    }

    func testNerdIconsFallBackToSymbolsFont() throws {
        let provider = NerdSymbolsFallback.shared
        let mono = UIFont.monospacedSystemFont(ofSize: 13, weight: .regular) as CTFont
        let fallback = try XCTUnwrap(provider.fallbackFont(forPointSize: 13))
        XCTAssertEqual(CTFontCopyPostScriptName(fallback) as String, NerdSymbolsFallback.fontName)
        XCTAssertTrue(provider.fallbackFont(forPointSize: 13) === fallback)  // 크기마다 같은 객체
        // Apple 로고·폴더·브랜치·git·폴더 아이콘: SF Mono에는 없고 대체 글꼴에는 있다.
        for scalar: Unicode.Scalar in ["\u{F179}", "\u{F07B}", "\u{E0A0}", "\u{F418}", "\u{E5FF}"] {
            XCTAssertNotNil(provider.placementPolicy(for: scalar), "\(scalar.value)")
            XCTAssertFalse(Self.hasGlyph(mono, scalar), "\(scalar.value)")
            XCTAssertTrue(Self.hasGlyph(fallback, scalar), "\(scalar.value)")
        }
        // 일반 글자·한글은 맡지 않는다(SF Mono·시스템 대체가 그린다).
        for scalar: Unicode.Scalar in ["a", "%", "한", "\u{2500}"] {
            XCTAssertNil(provider.placementPolicy(for: scalar), "\(scalar.value)")
        }
    }

    @MainActor
    func testApplyKeepsSFMonoAndInstallsFallback() {
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 320, height: 200))
        TerminalTheme.apply(to: view, dark: true, fontSize: 14)
        XCTAssertEqual(view.font.fontName, UIFont.monospacedSystemFont(ofSize: 14, weight: .regular).fontName)
        XCTAssertEqual(view.font.pointSize, 14)
        XCTAssertTrue(view.glyphFallbackProvider === NerdSymbolsFallback.shared)
    }

    private static func hasGlyph(_ font: CTFont, _ scalar: Unicode.Scalar) -> Bool {
        var units = Array(String(scalar).utf16)
        var glyphs = [CGGlyph](repeating: 0, count: units.count)
        return CTFontGetGlyphsForCharacters(font, &units, &glyphs, units.count) && glyphs[0] != 0
    }

    func testDemoOnlyWithLaunchArgument() {
        XCTAssertFalse(TerminalDemo.isEnabled(arguments: ["Hermes"]))
        XCTAssertTrue(TerminalDemo.isEnabled(arguments: ["Hermes", "-terminalDemo"]))
        XCTAssertEqual(TerminalDemo.state(arguments: ["-terminalDemo"]), .connected)
        XCTAssertEqual(TerminalDemo.state(arguments: ["-terminalDemoState", "reconnecting"]), .reconnecting)
    }

    func testStatusTextMapping() {
        let key = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:x")
        XCTAssertEqual(TerminalStatus(.connecting), TerminalStatus(.idle))
        XCTAssertEqual(TerminalStatus(.connecting).text, "연결 중")
        XCTAssertFalse(TerminalStatus(.connecting).isWarn)
        XCTAssertEqual(TerminalStatus(.connected).text, "연결됨")
        XCTAssertEqual(TerminalStatus(.reconnecting).text, "다시 연결 중")
        XCTAssertEqual(TerminalStatus(.hostKeyChanged(stored: key, presented: key)).text, "접속 중단됨")
        XCTAssertTrue(TerminalStatus(.hostKeyChanged(stored: key, presented: key)).isWarn)
        XCTAssertEqual(TerminalStatus(.disconnected(reason: nil)).text, "연결 끊김")
        XCTAssertEqual(TerminalStatus(.disconnected(reason: TerminalConnection.droppedReason)).text, "연결 끊김")
        XCTAssertTrue(TerminalStatus(.disconnected(reason: nil)).isWarn)
        XCTAssertEqual(TerminalStatus(.disconnected(reason: TerminalErrorText.unreachable)).text,
                       "접속 실패 · 서버에 닿지 않음")
    }

    func testShortHostName() {
        XCTAssertEqual(HostDisplay.shortName("my-mac.example.ts.net"), "my-mac")
        XCTAssertEqual(HostDisplay.shortName("my-mac"), "my-mac")
        XCTAssertEqual(HostDisplay.shortName("100.64.0.7"), "100.64.0.7")
        XCTAssertEqual(HostDisplay.shortName("fd7a:115c::1"), "fd7a:115c::1")
        XCTAssertEqual(HostDisplay.shortName(""), "")
    }

    func testHostKeyAlgorithmLabel() {
        XCTAssertEqual(HostKeyDisplay.algorithmLabel("ssh-ed25519"), "ED25519")
        XCTAssertEqual(HostKeyDisplay.algorithmLabel("ecdsa-sha2-nistp256"), "ECDSA")
        XCTAssertEqual(HostKeyDisplay.algorithmLabel("ssh-rsa"), "RSA")
    }

    @MainActor
    func testPresenterOpenAndDismissClosesConnection() {
        var made = 0
        let presenter = TerminalPresenter(makeConnection: {
            made += 1
            return TerminalConnection(settings: TerminalSettings(defaults: UserDefaults(suiteName: "t3-\(UUID())")!,
                                                                 serverURL: URL(string: "http://example.test")!))
        })
        presenter.open(initialInput: "ls")
        XCTAssertTrue(presenter.isPresented)
        XCTAssertEqual(presenter.initialInput, "ls")
        presenter.open(initialInput: "pwd")  // 이미 열려 있으면 무시
        XCTAssertEqual(made, 1)
        presenter.dismissed()
        XCTAssertNil(presenter.connection)
        XCTAssertNil(presenter.initialInput)
    }
}

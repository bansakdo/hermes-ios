// 구현 목적: 터미널 색표(ANSI 16색 + 전경·배경·커서)를 라이트 L4 / 다크 D3 테마마다 하나씩 정한다.
// 설계: 값은 0xRRGGBB 정수로 두어 SwiftTerm 없이 테스트한다. 빨강 자리(1·9)는 안 읽음 배지 빨강과 다른 녹슨 주황 계열이다.
import SwiftUI
import SwiftTerm
import UIKit

enum TerminalTheme {
    /// 시안 4·5번 값을 따르고, 밝은 변형은 같은 색상에서 명도만 올렸다.
    private static let lightANSI: [UInt32] = [
        0x2B2A27, 0xB5422B, 0x0E7C86, 0x9A5B00, 0x3D5BA9, 0x8A3FA0, 0x0E7C86, 0x6B6860,
        0x8C897F, 0xCC5238, 0x129BA6, 0xB87000, 0x5573CC, 0xA855C0, 0x129BA6, 0x111010,
    ]
    private static let darkANSI: [UInt32] = [
        0x1E1F2F, 0xFF8A7A, 0x7FD1B9, 0xF5B357, 0x8C93FF, 0xD49BF0, 0x7FD1B9, 0xD5D1BF,
        0x7C7990, 0xFFA89B, 0x9BE3CD, 0xFFC983, 0xA9AEFF, 0xE2B7F7, 0x9BE3CD, 0xF2EEE0,
    ]

    static func ansi(dark: Bool) -> [UInt32] { dark ? darkANSI : lightANSI }
    static func foreground(dark: Bool) -> UInt32 { dark ? 0xD5D1BF : 0x2B2A27 }
    static func background(dark: Bool) -> UInt32 { dark ? 0x0A0A14 : 0xFBFAF6 }
    static func cursor(dark: Bool) -> UInt32 { dark ? 0x8C93FF : 0x0E7C86 }
    /// 알림용 흐린 글자(시안의 dim) — 빨강 자리를 쓰지 않는다.
    static func dim(dark: Bool) -> UInt32 { ansi(dark: dark)[8] }

    static func uiColor(_ hex: UInt32) -> UIColor {
        UIColor(red: CGFloat((hex >> 16) & 255) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: 1)
    }

    static func background(_ scheme: ColorScheme) -> SwiftUI.Color { SwiftUI.Color(uiColor: uiColor(background(dark: scheme == .dark))) }

    static func palette(dark: Bool) -> [SwiftTerm.Color] {
        ansi(dark: dark).map {
            SwiftTerm.Color(red8: UInt16(($0 >> 16) & 255), green8: UInt16(($0 >> 8) & 255), blue8: UInt16($0 & 255))
        }
    }

    /// 모양(글꼴·색)을 터미널 뷰에 입힌다. 같은 값이면 다시 입히지 않도록 호출자가 비교한다.
    @MainActor static func apply(to view: TerminalView, dark: Bool, fontSize: Int) {
        view.installColors(palette(dark: dark))
        view.nativeForegroundColor = uiColor(foreground(dark: dark))
        view.nativeBackgroundColor = uiColor(background(dark: dark))
        view.caretColor = uiColor(cursor(dark: dark))
        view.font = UIFont.monospacedSystemFont(ofSize: CGFloat(fontSize), weight: .regular)
        // SF Mono에 없는 Nerd Font 프롬프트 아이콘만 대체 글꼴로 그린다.
        view.glyphFallbackProvider = NerdSymbolsFallback.shared
    }
}

/// D12: 런치 인자 `-terminalDemo`로만 켜지는 스크린샷·테스트용 데모(Release에서도 인자 없이는 해가 없다).
enum TerminalDemo {
    static let argument = "-terminalDemo"

    static var isEnabled: Bool { isEnabled(arguments: ProcessInfo.processInfo.arguments) }

    static func isEnabled(arguments: [String]) -> Bool { arguments.contains(argument) }

    /// `-terminalDemoState <connecting|connected|reconnecting|dropped|failed|changed|trust>`(기본 connected).
    static func state(arguments: [String]) -> TerminalConnection.State {
        guard let i = arguments.firstIndex(of: "-terminalDemoState"), i + 1 < arguments.count else { return .connected }
        let old = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:q3VxJ0b7mWc2aT1sKp9yRZ8eH4uLfN6dGo5iX9Lk")
        let new = StoredHostKey(algorithm: "ssh-ed25519", fingerprint: "SHA256:Zt71pQe0VbN3wX8kHa5LcR2mYdF9sJ6uTg4oE1Ib")
        switch arguments[i + 1] {
        case "connecting": return .connecting
        case "reconnecting": return .reconnecting
        case "dropped": return .disconnected(reason: TerminalConnection.droppedReason)
        case "failed": return .disconnected(reason: TerminalErrorText.unreachable)
        case "changed": return .hostKeyChanged(stored: old, presented: new)
        case "trust": return .needsTrust(old)
        default: return .connected
        }
    }

    /// `-terminalDemoScheme light|dark`: 시뮬레이터 모양 설정이 말을 안 들을 때 스크린샷용으로 화면 모드를 고정한다.
    static func scheme(arguments: [String]) -> ColorScheme? {
        guard let i = arguments.firstIndex(of: "-terminalDemoScheme"), i + 1 < arguments.count else { return nil }
        switch arguments[i + 1] { case "light": return .light; case "dark": return .dark; default: return nil }
    }

    /// `-terminalDemoNotice`: 다시 연결 알약을 스크린샷용으로 띄운다.
    static func notice(arguments: [String]) -> String? {
        arguments.contains("-terminalDemoNotice") ? TerminalNotice.reconnected(session: TmuxSessionName.fallback) : nil
    }

    /// `-terminalDemoSessions`: 세션 목록 시트를 스크린샷용으로 바로 연다.
    static func opensSessions(arguments: [String]) -> Bool { arguments.contains("-terminalDemoSessions") }

    /// 프롬프트·색·한글이 든 출력(시안 4번). 마지막 줄은 Nerd Font 아이콘 프롬프트(대체 글꼴 확인용).
    static let output = """
    \u{1B}[1;32mme\u{1B}[0m \u{1B}[1;34m~\u{1B}[0m % hermes gateway status\r
    \u{1B}[32m●\u{1B}[0m hermes-gateway  \u{1B}[1;32mrunning\u{1B}[0m  pid 51207\r
      uptime   \u{1B}[33m2h 14m\u{1B}[0m\r
      platforms discord, \u{1B}[34mhermes-app\u{1B}[0m\r
      plugins  hermes_app \u{1B}[90m(127.0.0.1:8643)\u{1B}[0m\r
    \u{1B}[1;32mme\u{1B}[0m \u{1B}[1;34m~\u{1B}[0m % tail -n 4 ~/.hermes/logs/gw.log\r
    \u{1B}[90m17:52:03\u{1B}[0m \u{1B}[34mINFO\u{1B}[0m  ws client connected\r
    \u{1B}[90m17:53:40\u{1B}[0m \u{1B}[33mWARN\u{1B}[0m  codex 429, retry in 8s\r
    \u{1B}[90m17:53:49\u{1B}[0m \u{1B}[34mINFO\u{1B}[0m  안녕하세요, 한글 출력 확인 (6.4s)\r
    \u{1B}[1;32mme\u{1B}[0m \u{1B}[1;34m~\u{1B}[0m % zsh\r
    \u{1B}[34m\u{F179} \u{F07B} ~/workspace\u{1B}[0m \u{1B}[32m\u{E0A0} main\u{1B}[0m \u{1B}[90m\u{F418} \u{E5FF}\u{1B}[0m ❯\u{20}
    """

    static var bytes: [UInt8] { Array(output.utf8) }
}

// 구현 목적: 셸 프롬프트(Powerlevel10k·Starship)의 Nerd Font 아이콘(사용자 영역 글리프)이 "?" 상자로 나오지 않게 한다.
// 설계: 기본 글꼴은 SF Mono 그대로 두고, SwiftTerm의 glyphFallbackProvider로 SF Mono에 없는 글리프만
// 앱에 넣은 Symbols Nerd Font Mono(v3.5.1, MIT, Resources/Fonts, Info.plist UIAppFonts로 등록)로 그린다.
// 시스템 글꼴에 cascade list를 붙이는 방법은 CoreText 줄 배치(CTLine)가 무시해서 쓰지 않는다.
import CoreGraphics
import CoreText
import Foundation
import SwiftTerm

final class NerdSymbolsFallback: TerminalGlyphFallbackProvider, @unchecked Sendable {
    static let shared = NerdSymbolsFallback()
    static let fontName = "SymbolsNFM"

    let generation: UInt64 = 1
    /// 대체 글꼴이 실제로 가진 사용자 영역 글자만 맡는다(정확한 집합). 등록에 실패하면 비어 있어 아무것도 맡지 않는다.
    private let covered: CharacterSet
    private let lock = NSLock()
    private var fonts: [CGFloat: CTFont] = [:]

    init() {
        let probe = CTFontCreateWithName(Self.fontName as CFString, 12, nil)
        covered = CTFontCopyPostScriptName(probe) as String == Self.fontName
            ? CTFontCopyCharacterSet(probe) as CharacterSet : CharacterSet()
    }

    static func isPrivateUse(_ value: UInt32) -> Bool {
        (0xE000...0xF8FF).contains(value) || (0xF0000...0x10FFFD).contains(value)
    }

    func placementPolicy(for scalar: Unicode.Scalar) -> TerminalGlyphPlacementPolicy? {
        guard Self.isPrivateUse(scalar.value), covered.contains(scalar) else { return nil }
        return TerminalGlyphPlacementPolicy(placement: .icon)
    }

    /// 렌더러 캐시가 글꼴 객체 동일성으로 묶이므로 크기마다 한 객체를 돌려준다.
    func fallbackFont(forPointSize size: CGFloat) -> CTFont? {
        guard !covered.isEmpty else { return nil }
        lock.lock()
        defer { lock.unlock() }
        if let font = fonts[size] { return font }
        let font = CTFontCreateWithName(Self.fontName as CFString, size, nil)
        fonts[size] = font
        return font
    }
}

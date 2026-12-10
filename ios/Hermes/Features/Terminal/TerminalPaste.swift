// 구현 목적: 클립보드 텍스트를 셸 입력으로 넣되 실행하지 않는 붙여넣기 규칙(순수 로직, 화면과 분리해 테스트한다).
// 설계: 확인 없이 바로 넣는다. 한 줄은 입력만 한다. 여러 줄은 bracketed paste(ESC[200~ … ESC[201~)로 보내 zsh/bash가 줄을 실행하지 않게 한다.
// 원격이 bracketed paste 모드(DEC 2004)를 켜지 않았으면 줄바꿈을 그대로 보내면 실행되므로, 줄을 이어 붙이는 방식도 안전하지 않아
// 첫 줄만 입력하고 `첫 줄만 붙여넣음 · 여러 줄 붙여넣기 미지원 셸` 안내를 보인다.
import Foundation

enum TerminalPaste {
    static let emptyNotice = "붙여넣을 내용 없음"
    static let firstLineOnlyNotice = "첫 줄만 붙여넣음 · 여러 줄 붙여넣기 미지원 셸"

    /// 붙여넣기 키·메뉴를 켜는 조건: 연결됐을 때만.
    static func isAvailable(in state: TerminalConnection.State) -> Bool {
        if case .connected = state { return true }
        return false
    }

    /// 정리된 클립보드 내용.
    enum Plan: Equatable {
        case empty
        case single(String)
        case multi(lines: [String])
    }

    /// 보낼 바이트와, 있으면 사용자에게 알릴 안내.
    struct Output: Equatable {
        var bytes: [UInt8]
        var notice: String?
    }

    /// 줄바꿈을 `\n`으로 통일하고 끝의 줄바꿈 하나를 뗀다. 탭·줄바꿈 말고 제어 문자(ESC 포함)는 뺀다
    /// (붙여넣기 끝 표시를 흉내 내 빠져나오는 입력을 막는다).
    static func plan(_ raw: String?) -> Plan {
        guard var text = raw else { return .empty }
        text = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        if text.hasSuffix("\n") { text.removeLast() }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: text.unicodeScalars.filter { !isStripped($0) })
        text = String(scalars)
        guard !text.isEmpty else { return .empty }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        return lines.count == 1 ? .single(text) : .multi(lines: lines)
    }

    /// `bracketed`는 원격이 붙여넣기 모드를 켰는지.
    static func output(for plan: Plan, bracketed: Bool) -> Output {
        switch plan {
        case .empty:
            return Output(bytes: [], notice: emptyNotice)
        case .single(let text):
            return Output(bytes: TerminalInput.typedBytes(text, bracketed: bracketed), notice: nil)
        case .multi(let lines):
            if bracketed {
                let body = Array(lines.joined(separator: "\n").utf8)
                return Output(bytes: Array("\u{1B}[200~".utf8) + body + Array("\u{1B}[201~".utf8), notice: nil)
            }
            let first = lines.first { !$0.isEmpty } ?? ""
            return Output(bytes: TerminalInput.typedBytes(first, bracketed: false), notice: firstLineOnlyNotice)
        }
    }

    private static func isStripped(_ s: Unicode.Scalar) -> Bool {
        let v = s.value
        if v == 0x0A || v == 0x09 { return false }
        return v < 0x20 || v == 0x7f || (0x80...0x9f).contains(v)
    }
}

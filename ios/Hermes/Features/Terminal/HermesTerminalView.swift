// 구현 목적: 한글 키보드로 지우고 다시 쓸 때 지운 글자가 되살아나는 문제를 막는다.
// 원인: iOS 한글 키보드는 고칠 음절을 `selectedTextRange = [앞 글자+음절] → deleteBackward → insertText(앞 글자) → insertText(새 음절)`로
// 바꿔 넣는다. SwiftTerm(1.99.5까지)은 이 모양을 "받침이 다음 음절로 옮겨 감"으로 보고 보정하는데, 지우기로 받침만 뗀 경우('가난'⌫ → '가나')도
// 모양이 같아 '가나나'를 보내고, 지우기로 남은 낱자('가가'⌫ → '가ㄱ')는 앞 음절 받침('각')으로 붙인다.
// 설계: 그 보정은 키보드가 받침을 낱자로 따로 보내 SwiftTerm이 음절을 합친 경우(실기기 기록, SwiftTerm #563)에만 필요하다.
// 그래서 키보드가 고쳐 넣는 마지막 한 글자는, 지운 음절을 SwiftTerm이 낱자로 합친 것이 아닐 때만 추측 없는 공개 `replace(_:withText:)`로 넣는다.
// 그 밖의 입력(차례로 치는 낱자 포함)은 SwiftTerm 경로를 그대로 탄다. 낱자로 합친 음절을 고쳐 넣는 호출은 그 키보드의 모음 입력과
// 모양이 같아(헛 + ㅔ → [ 헛] 지우고 ' ', '세') 지우기와 구별할 수 없으므로 받침 옮김으로 둔다.
// 키 막대·붙여넣기·하드웨어 Esc/방향키처럼 키보드를 거치지 않고 보내기 전에는 입력 문맥을 비워, 키보드가 화면에 없는 음절에 이어 조합하지 않게 한다.
import SwiftTerm
import UIKit

class HermesTerminalView: TerminalView {
    /// 키보드가 고쳐 넣는 중인 범위: deleteBackward로 지운 글자 중 다시 넣을 앞부분과 마지막 음절.
    private struct KeyboardReplacement {
        var prefix: String?
        let base: Character
        let baseWasComposedFromJamo: Bool
    }
    private var replacement: KeyboardReplacement?
    /// SwiftTerm이 낱자 받침을 앞 음절에 붙여 만든 마지막 음절(예: '허' + 'ㅅ' → '헛').
    private var jamoComposedSyllable: Character?

    override func deleteBackward() {
        replacement = nil
        if markedTextRange == nil, let range = selectedTextRange, !range.isEmpty,
           let deleted = text(in: range), let base = deleted.last {
            replacement = KeyboardReplacement(prefix: deleted.count > 1 ? String(deleted.dropLast()) : nil, base: base,
                                              baseWasComposedFromJamo: base == jamoComposedSyllable)
        }
        jamoComposedSyllable = nil
        super.deleteBackward()
    }

    override func insertText(_ text: String) {
        if var pending = replacement {
            replacement = nil
            if let prefix = pending.prefix {
                // 키보드가 앞 글자를 다시 넣는 단계. SwiftTerm에도 그대로 넘겨 자체 상태와 맞춘다.
                if text == prefix {
                    pending.prefix = nil
                    replacement = pending
                    super.insertText(text)
                    return
                }
            } else if !pending.baseWasComposedFromJamo, canInsertWithoutGuessing(text), let range = selectedTextRange {
                jamoComposedSyllable = nil
                replace(range, withText: text)
                return
            }
        }
        insertTrackingJamoComposition(text)
    }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        if presses.contains(where: { Self.movesCursorOutsideKeyboard($0.key?.keyCode) }) { resetTextInputContext() }
        super.pressesBegan(presses, with: event)
    }

    /// 키보드가 기억하는 입력 문맥(SwiftTerm의 입력 그림자)을 터미널에 아무것도 보내지 않고 비운다.
    /// 커서를 옮기거나 키보드 밖에서 글자를 보낸 뒤 키보드가 화면에 없는 음절에 이어 조합하지 않게 한다.
    func resetTextInputContext() {
        replacement = nil
        jamoComposedSyllable = nil
        guard markedTextRange == nil, hasText,
              let all = textRange(from: beginningOfDocument, to: endOfDocument) else { return }
        selectedTextRange = all
        // 표시 중인 조합 글자가 없으면 setMarkedText(nil)는 선택 범위를 입력 그림자에서만 지우고 아무것도 보내지 않는다.
        setMarkedText(nil, selectedRange: NSRange(location: 0, length: 0))
    }

    /// 한글 음절(가-힣) 또는 호환 자모(ㄱ-ㅣ) 한 글자인가. SwiftTerm의 한글 추측은 이 한 글자 입력에서만 일어난다.
    static func isSingleHangul(_ text: String) -> Bool {
        guard text.count == 1, text.unicodeScalars.count == 1, let scalar = text.unicodeScalars.first else { return false }
        return (0xAC00...0xD7A3).contains(scalar.value) || (0x3131...0x318E).contains(scalar.value)
    }

    /// 하드웨어 키보드에서 키보드 입력 문맥 밖으로 커서를 옮기거나 모드를 바꾸는 키.
    static func movesCursorOutsideKeyboard(_ keyCode: UIKeyboardHIDUsage?) -> Bool {
        guard let keyCode else { return false }
        return [.keyboardEscape, .keyboardTab, .keyboardLeftArrow, .keyboardRightArrow, .keyboardUpArrow, .keyboardDownArrow,
                .keyboardHome, .keyboardEnd, .keyboardPageUp, .keyboardPageDown].contains(keyCode)
    }

    /// `replace`는 글자를 그대로 보낸다. SwiftTerm이 따로 바꿔 보내야 하는 경우(Ctrl/Meta 조합,
    /// Kitty 키보드의 모든 키 보고 모드)는 SwiftTerm 경로에 맡긴다. Kitty의 그 밖의 모드(nvim 기본 등)는 글자를 그대로 보낸다.
    private func canInsertWithoutGuessing(_ text: String) -> Bool {
        Self.isSingleHangul(text) && markedTextRange == nil && selectedTextRange?.isEmpty == true
            && !controlModifier && !metaModifier && !keyboardEnhancementFlags.contains(.reportAllKeys)
    }

    private func insertTrackingJamoComposition(_ text: String) {
        let before = lastCharacterAndCount()
        super.insertText(text)
        let after = lastCharacterAndCount()
        // 낱자 한 글자를 넣었는데 글자 수가 그대로이고 마지막 음절이 바뀌었으면 SwiftTerm이 앞 음절에 붙인 것이다.
        if Self.isSingleHangul(text), let scalar = text.unicodeScalars.first, (0x3131...0x318E).contains(scalar.value),
           let before, let after, before.count == after.count, before.last != after.last {
            jamoComposedSyllable = after.last
        } else {
            jamoComposedSyllable = nil
        }
    }

    private func lastCharacterAndCount() -> (last: Character, count: Int)? {
        guard let all = textRange(from: beginningOfDocument, to: endOfDocument),
              let text = text(in: all), let last = text.last else { return nil }
        return (last, text.count)
    }
}

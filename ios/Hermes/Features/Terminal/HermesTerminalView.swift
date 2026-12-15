// 구현 목적: 한글 키보드로 지우고 다시 쓸 때 지운 글자가 되살아나는 문제를 막는다.
// 원인: iOS 한글 키보드는 음절을 스스로 조합해 `선택 → deleteBackward → insertText(음절)`로 바꿔 넣는다.
// SwiftTerm 1.99.3은 그 위에 자체 재음절화 추측(받침 옮김·받침 붙임)을 덧씌워, 지우기로 받침만 뗀 음절('가난'⌫ → '가나')을
// 받침이 다음 음절로 옮겨 간 것으로 보고 '가나나'를 보내거나, 지우기로 남은 낱자('가가'⌫ → '가ㄱ')를 앞 음절 받침('각')으로 붙인다.
// 설계: 한글 한 글자 입력은 추측을 거치지 않는 공개 `replace(_:withText:)`로 넣는다(조합은 키보드에 맡긴다).
// 키 막대·붙여넣기처럼 키보드를 거치지 않고 보내기 전에는 입력 문맥을 비워, 키보드가 화면에 없는 이전 음절에 이어 조합하지 않게 한다.
import SwiftTerm
import UIKit

class HermesTerminalView: TerminalView {
    override func insertText(_ text: String) {
        guard Self.isSingleHangul(text),
              markedTextRange == nil,
              let range = selectedTextRange, range.isEmpty,
              !controlModifier, !metaModifier,
              keyboardEnhancementFlags.isEmpty else {
            super.insertText(text)
            return
        }
        replace(range, withText: text)
    }

    /// 키보드가 기억하는 입력 문맥(SwiftTerm의 입력 그림자)을 터미널에 아무것도 보내지 않고 비운다.
    /// 커서를 옮기거나 키보드 밖에서 글자를 보낸 뒤 키보드가 화면에 없는 음절에 이어 조합하지 않게 한다.
    func resetTextInputContext() {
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
}

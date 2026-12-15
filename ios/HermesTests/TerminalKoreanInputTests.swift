// 한글 키보드로 지우고 다시 쓸 때 지운 글자가 되살아나던 문제(SwiftTerm 1.99.3 한글 추측)의 회귀 테스트.
// 호출 순서는 시뮬레이터의 실제 iOS 한글 두벌식 키보드가 TerminalView에 보낸 UITextInput 호출을 그대로 옮겼다.
import XCTest
import UIKit
@testable import Hermes
import SwiftTerm

@MainActor
final class TerminalKoreanInputTests: XCTestCase {
    /// SwiftTerm의 한글 추측은 입력 모드가 한국어일 때만 켜진다. 테스트에서는 키보드 없이 한국어 모드로 보이게 한다.
    final class KoreanMode: UITextInputMode {
        override var primaryLanguage: String? { "ko-KR" }
    }
    static let koreanMode = KoreanMode()

    /// 앱처럼 SwiftTerm 기본 액세서리 대신 자체 키 막대를 쓰는 것으로 둔다(Ctrl 상태는 뷰의 `controlModifier`).
    final class KoreanHermesView: HermesTerminalView {
        override var textInputMode: UITextInputMode? { TerminalKoreanInputTests.koreanMode }
        override init(frame: CGRect) { super.init(frame: frame); inputAccessoryView = nil }
        required init?(coder: NSCoder) { fatalError() }
    }
    final class KoreanStockView: TerminalView {
        override var textInputMode: UITextInputMode? { TerminalKoreanInputTests.koreanMode }
        override init(frame: CGRect) { super.init(frame: frame); inputAccessoryView = nil }
        required init?(coder: NSCoder) { fatalError() }
    }

    final class Recorder: NSObject, TerminalViewDelegate {
        var bytes: [UInt8] = []
        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {}
        func send(source: TerminalView, data: ArraySlice<UInt8>) { bytes += data }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func clipboardCopy(source: TerminalView, content: Data) {}
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    }

    /// 한 줄 입력의 화면: DEL(0x7f)은 앞 글자 하나를 지우고, 나머지는 UTF-8 글자로 붙인다.
    static func screen(_ bytes: [UInt8]) -> String {
        var out: [Character] = []
        var run: [UInt8] = []
        func flush() { out.append(contentsOf: String(decoding: run, as: UTF8.self)); run = [] }
        for b in bytes {
            if b == 0x7f { flush(); if !out.isEmpty { out.removeLast() } } else { run.append(b) }
        }
        flush()
        return String(out)
    }

    /// 키보드가 하는 일: 바꿀 음절을 고르고(selectedTextRange) 지운 뒤(deleteBackward) 새 글자를 넣는다(insertText).
    enum Step { case type(String), replace(Int, Int) }

    private func play(_ steps: [Step], on view: TerminalView) -> (screen: String, document: String) {
        let recorder = Recorder()
        view.terminalDelegate = recorder
        for step in steps {
            switch step {
            case .type(let text): view.insertText(text)
            case .replace(let from, let to):
                let start = view.position(from: view.beginningOfDocument, offset: from)!
                let end = view.position(from: view.beginningOfDocument, offset: to)!
                view.selectedTextRange = view.textRange(from: start, to: end)
                view.deleteBackward()
            }
        }
        let document = view.text(in: view.textRange(from: view.beginningOfDocument, to: view.endOfDocument)!) ?? ""
        return (Self.screen(recorder.bytes), document)
    }

    // MARK: 시뮬레이터의 실제 두벌식 키보드 기록

    /// '가난' 입력 뒤 지우기 한 번(난 → 나): 키보드는 [가난]을 지우고 '가', '나'를 차례로 넣는다.
    let deleteFinalOfNan: [Step] = [
        .type("ㄱ"), .replace(0, 1), .type("가"), .replace(0, 1), .type("간"), .replace(0, 1), .type("가나"),
        .replace(0, 2), .type("가"), .type("난"),
        .replace(0, 2), .type("가"), .type("나"),
    ]

    func testDeletingFinalConsonantDoesNotResendSyllable() {
        let result = play(deleteFinalOfNan, on: KoreanHermesView(frame: .zero))
        XCTAssertEqual(result.screen, "가나")
        XCTAssertEqual(result.document, "가나")
    }

    /// 같은 호출이 SwiftTerm 기본 뷰에서는 '가나나'가 된다(재현 확인). SwiftTerm이 고쳐지면 이 테스트를 지우고 하위 클래스도 걷어낸다.
    func testStockTerminalViewStillResendsDeletedSyllable() {
        XCTAssertEqual(play(deleteFinalOfNan, on: KoreanStockView(frame: .zero)).screen, "가나나")
    }

    /// 줄 가운데(앞에 공백)에서 '난' 지우기: 키보드는 [ 난]을 지우고 ' ', '나'를 넣는다. 기본 뷰는 '하 나나'.
    func testDeletingFinalMidLineAfterSpace() {
        let steps: [Step] = [
            .type("ㅎ"), .replace(0, 1), .type("하"), .type(" "), .type("ㄴ"),
            .replace(1, 3), .type(" "), .type("나"), .replace(1, 3), .type(" "), .type("난"),
            .replace(1, 3), .type(" "), .type("나"),
        ]
        XCTAssertEqual(play(steps, on: KoreanStockView(frame: .zero)).screen, "하 나나")
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "하 나")
    }

    /// '각' 뒤 지우기(각 → 가), 이어서 'ㅏ'. 기본 뷰는 '가가ㅏ'를 보냈다.
    func testDeleteThenRetypeKeepsOnlyRemainingSyllable() {
        let steps: [Step] = [
            .type("ㄱ"), .replace(0, 1), .type("가"), .replace(0, 1), .type("각"),
            .replace(0, 1), .type("가"),
            .type("ㅏ"),
        ]
        XCTAssertEqual(play(steps, on: KoreanStockView(frame: .zero)).screen, "가가ㅏ")
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "가ㅏ")
    }

    /// 지우기 뒤 남은 낱자 'ㄱ'을 앞 음절 받침으로 붙이지 않는다('가가'⌫ → '가ㄱ', 기본 뷰는 '각').
    func testRemainingJamoIsNotMergedIntoPreviousSyllable() {
        let steps: [Step] = [.type("가가"), .replace(0, 2), .type("가"), .type("ㄱ")]
        XCTAssertEqual(play(steps, on: KoreanStockView(frame: .zero)).screen, "각")
        let result = play(steps, on: KoreanHermesView(frame: .zero))
        XCTAssertEqual(result.screen, "가ㄱ")
        XCTAssertEqual(result.document, "가ㄱ")
    }

    /// 실제 받침 옮김: '각' + 'ㅏ' → 키보드가 '가가'를 한 번에 넣는다.
    func testRealResyllabificationFromKeyboard() {
        let steps: [Step] = [
            .type("ㄱ"), .replace(0, 1), .type("가"), .replace(0, 1), .type("각"), .replace(0, 1), .type("가가"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "가가")
    }

    /// 겹받침 '굯'(국 + ㅅ) 뒤 'ㅜ'(→ 국수). SwiftTerm 1.99.3은 '구국수'를 보냈다(1.99.5 #864에서 고쳐짐).
    func testCompoundFinalThenVowelTypesOnce() {
        let steps: [Step] = [
            .type("ㄱ"), .replace(0, 1), .type("구"), .replace(0, 1), .type("국"),
            .replace(0, 1), .type("굯"), .replace(0, 1), .type("국수"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "국수")
    }

    /// '않는지': '는' 뒤 'ㅈ'이 겹받침 '늕'이 되었다가 'ㅣ'에서 '는지'로 나뉜다. SwiftTerm 1.99.3은 '않느는지'를 보냈다(1.99.5 #864).
    func testAnneunji() {
        let steps: [Step] = [
            .type("ㅇ"), .replace(0, 1), .type("아"), .replace(0, 1), .type("안"), .replace(0, 1), .type("않"),
            .type("ㄴ"), .replace(0, 2), .type("않"), .type("느"), .replace(0, 2), .type("않"), .type("는"),
            .replace(0, 2), .type("않"), .type("늕"), .replace(0, 2), .type("않"), .type("는지"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "않는지")
    }

    func testTypingKoreanSentenceIsUnchanged() {
        let steps: [Step] = [
            .type("ㅇ"), .replace(0, 1), .type("아"), .replace(0, 1), .type("안"),
            .type("ㄴ"), .replace(1, 2), .type("녀"), .replace(1, 2), .type("녕"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "안녕")
    }

    /// Kitty 키보드 구분 모드(nvim 기본, CSI > 1 u)에서도 글자는 그대로 가므로 같은 수정이 적용된다.
    func testKittyDisambiguateModeStillFixed() {
        let view = KoreanHermesView(frame: .zero)
        view.feed(text: "\u{1b}[>1u")
        XCTAssertFalse(view.keyboardEnhancementFlags.isEmpty)
        XCTAssertEqual(play(deleteFinalOfNan, on: view).screen, "가나")
    }

    // MARK: 실기기 키보드 기록(SwiftTerm #563): 받침은 낱자로 따로 오고, 모음은 [앞 글자+음절]을 고쳐 넣는다

    private let echoPrefix: [Step] = [.type("e"), .type("c"), .type("h"), .type("o"), .type(" ")]

    func testDeviceFinalJamoComposes() {
        let steps = echoPrefix + [.type("ㅎ"), .replace(4, 6), .type(" "), .type("허"), .type("ㅅ")]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "echo 헛")
    }

    func testDeviceFinalMovesToFollowingVowel() {
        let steps = echoPrefix + [.type("ㅎ"), .replace(4, 6), .type(" "), .type("허"), .type("ㅅ"),
                                  .replace(4, 6), .type(" "), .type("세")]
        let result = play(steps, on: KoreanHermesView(frame: .zero))
        XCTAssertEqual(result.screen, "echo 허세")
        XCTAssertEqual(result.document, "echo 허세")
    }

    func testDeviceUng() {
        let steps: [Step] = [.type("ㅇ"), .replace(0, 1), .type("우"), .type("ㅇ")]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "웅")
    }

    func testDeviceHaseyo() {
        let steps: [Step] = [
            .type("ㅎ"), .replace(0, 1), .type("하"), .type("ㅅ"), .replace(0, 1), .type("세"),
            .type("ㅇ"), .replace(0, 2), .type("하"), .type("요"),
        ]
        let stock = play(steps, on: KoreanStockView(frame: .zero)).screen
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "하세요")
        XCTAssertEqual(stock, "하세요")
    }

    /// 겹받침 낱자 붙이기('달' + 'ㄱ' → '닭', SwiftTerm 1.99.4 #829).
    func testDeviceCompoundFinal() {
        let steps: [Step] = [.type("ㄷ"), .replace(0, 1), .type("다"), .type("ㄹ"), .type("ㄱ")]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "닭")
    }

    /// 받침을 낱자로 따로 보내는 키보드에서 '가나' + 'ㄴ'(→ '가난') 뒤 [가난] 고쳐 넣기 → '가', '나'.
    /// 이 호출은 그 키보드의 'ㅏ' 입력(헛 + ㅔ → 허세와 같은 모양, 여기서는 '가나나')과 똑같아 지우기와 구별할 수 없다.
    /// 그 키보드에게 문서는 '가나ㄴ'이라 지우기는 낱자 'ㄴ' 하나를 지우는 빈 선택 deleteBackward가 될 것이므로, 받침 옮김으로 본다.
    func testDeviceJamoFinalThenReplaceIsTreatedAsResyllabification() {
        let steps: [Step] = [.type("가나"), .type("ㄴ"), .replace(0, 2), .type("가"), .type("나")]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "가나나")
    }

    func testAsciiControlAndReturnStillUseTerminalView() {
        let view = KoreanHermesView(frame: .zero)
        let recorder = Recorder()
        view.terminalDelegate = recorder
        view.insertText("a")
        view.controlModifier = true
        view.insertText("c")
        view.insertText("\n")
        XCTAssertEqual(recorder.bytes, [0x61, 0x03, 0x0d])
    }

    func testControlModifierWithHangulIsLeftToTerminalView() {
        let hermes = KoreanHermesView(frame: .zero), stock = KoreanStockView(frame: .zero)
        let a = Recorder(), b = Recorder()
        hermes.terminalDelegate = a
        stock.terminalDelegate = b
        hermes.controlModifier = true
        stock.controlModifier = true
        hermes.insertText("한")
        stock.insertText("한")
        XCTAssertEqual(a.bytes, b.bytes)
    }

    /// 키 막대(Esc·방향키)로 보낸 뒤에는 입력 문맥을 비운다. 비울 때 터미널에는 아무것도 보내지 않는다.
    func testResetTextInputContextClearsDocumentWithoutSending() {
        let view = KoreanHermesView(frame: .zero)
        let recorder = Recorder()
        view.terminalDelegate = recorder
        view.insertText("한")
        recorder.bytes = []
        view.resetTextInputContext()
        XCTAssertEqual(recorder.bytes, [])
        XCTAssertFalse(view.hasText)
        XCTAssertEqual(view.text(in: view.textRange(from: view.beginningOfDocument, to: view.endOfDocument)!), "")
        // 비운 뒤의 지우기는 지금처럼 터미널에 지우기 키를 보낸다.
        view.deleteBackward()
        XCTAssertEqual(recorder.bytes, [0x7f])
    }

    func testHardwareKeysThatResetContext() {
        for key: UIKeyboardHIDUsage in [.keyboardEscape, .keyboardLeftArrow, .keyboardUpArrow, .keyboardTab] {
            XCTAssertTrue(HermesTerminalView.movesCursorOutsideKeyboard(key))
        }
        XCTAssertFalse(HermesTerminalView.movesCursorOutsideKeyboard(.keyboardA))
        XCTAssertFalse(HermesTerminalView.movesCursorOutsideKeyboard(nil))
    }

    func testIsSingleHangul() {
        for text in ["가", "힣", "ㄱ", "ㅏ", "ㅣ"] { XCTAssertTrue(HermesTerminalView.isSingleHangul(text), text) }
        for text in ["", "a", "가나", "\n", "あ", "😀", "ㄱㅏ"] { XCTAssertFalse(HermesTerminalView.isSingleHangul(text), text) }
    }
}

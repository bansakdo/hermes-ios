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

    /// 겹받침 '굯'(국 + ㅅ) 뒤 'ㅜ'(→ 국수). 기본 뷰는 '구국수'를 보냈다.
    func testCompoundFinalThenVowelTypesOnce() {
        let steps: [Step] = [
            .type("ㄱ"), .replace(0, 1), .type("구"), .replace(0, 1), .type("국"),
            .replace(0, 1), .type("굯"), .replace(0, 1), .type("국수"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "국수")
    }

    func testTypingKoreanSentenceIsUnchanged() {
        let steps: [Step] = [
            .type("ㅇ"), .replace(0, 1), .type("아"), .replace(0, 1), .type("안"),
            .type("ㄴ"), .replace(1, 2), .type("녀"), .replace(1, 2), .type("녕"),
        ]
        XCTAssertEqual(play(steps, on: KoreanHermesView(frame: .zero)).screen, "안녕")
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

    func testIsSingleHangul() {
        for text in ["가", "힣", "ㄱ", "ㅏ", "ㅣ"] { XCTAssertTrue(HermesTerminalView.isSingleHangul(text), text) }
        for text in ["", "a", "가나", "\n", "あ", "😀", "ㄱㅏ"] { XCTAssertFalse(HermesTerminalView.isSingleHangul(text), text) }
    }
}

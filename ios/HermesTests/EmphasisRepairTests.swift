import XCTest
@testable import Hermes

/// 문장부호 + 한국어 조사 사이에서 Foundation 파서가 남기는 강조 표시를 서식으로 바꾸는지 본다.
final class EmphasisRepairTests: XCTestCase {
    private func paragraph(_ markdown: String, file: StaticString = #filePath, line: UInt = #line) -> AttributedString {
        guard case .paragraph(let t)? = MarkdownBlocks.parse(markdown).first else {
            XCTFail("paragraph 아님: \(markdown)", file: file, line: line)
            return AttributedString()
        }
        return t
    }

    private func plain(_ t: AttributedString) -> String { String(t.characters) }

    /// 서식이 붙은 글 조각만 모은다.
    private func pieces(_ t: AttributedString, _ intent: InlinePresentationIntent) -> [String] {
        t.runs.filter { $0.inlinePresentationIntent?.contains(intent) == true }.map { String(t[$0.range].characters) }
    }

    func testPunctuationBeforeParticleBecomesBold() {
        let cases: [(String, String, String)] = [
            ("**‘숨은 혜택 조회하기’**를 눌러", "‘숨은 혜택 조회하기’를 눌러", "‘숨은 혜택 조회하기’"),
            ("**“인용”**은 중요", "“인용”은 중요", "“인용”"),
            ("**(괄호)**를 봐", "(괄호)를 봐", "(괄호)"),
            ("**'숨은'**를 눌러", "'숨은'를 눌러", "'숨은'"),
        ]
        for (source, text, bold) in cases {
            let t = paragraph(source)
            XCTAssertEqual(plain(t), text, source)
            XCTAssertEqual(pieces(t, .stronglyEmphasized), [bold], source)
        }
    }

    func testNormalEmphasisUnchanged() {
        let t = paragraph("**숨은**를 a **b** c *기울*")
        XCTAssertEqual(plain(t), "숨은를 a b c 기울")
        XCTAssertEqual(pieces(t, .stronglyEmphasized), ["숨은", "b"])
        XCTAssertEqual(pieces(t, .emphasized), ["기울"])
    }

    func testSeveralInOneLine() {
        let t = paragraph("**“인용”**은 **(괄호)**를 **'숨은'**를")
        XCTAssertEqual(plain(t), "“인용”은 (괄호)를 '숨은'를")
        XCTAssertEqual(pieces(t, .stronglyEmphasized), ["“인용”", "(괄호)", "'숨은'"])
    }

    func testItalicStrikethroughUnderscoreBold() {
        let t = paragraph("*‘기울’*을 ~~‘취소’~~는 __‘굵’__을")
        XCTAssertEqual(plain(t), "‘기울’을 ‘취소’는 ‘굵’을")
        XCTAssertEqual(pieces(t, .emphasized), ["‘기울’"])
        XCTAssertEqual(pieces(t, .strikethrough), ["‘취소’"])
        XCTAssertEqual(pieces(t, .stronglyEmphasized), ["‘굵’"])
    }

    func testCodeSpanAndCodeBlockKeepMarks() {
        let t = paragraph("`**x**를` 와 **‘a’**를")
        XCTAssertEqual(plain(t), "**x**를 와 ‘a’를")
        XCTAssertEqual(pieces(t, .code), ["**x**를"])
        XCTAssertEqual(pieces(t, .stronglyEmphasized), ["‘a’"])
        XCTAssertEqual(MarkdownBlocks.parse("```\n**‘b’**를\n```"), [.code(language: nil, text: "**‘b’**를")])
    }

    func testWordInternalAndMathUntouched() {
        XCTAssertEqual(plain(paragraph("snake__case__name my_var_name")), "snake__case__name my_var_name")
        XCTAssertEqual(plain(paragraph("2 * 3 * 4")), "2 * 3 * 4")
        XCTAssertTrue(pieces(paragraph("2 * 3 * 4"), .emphasized).isEmpty)
        // __init__.py는 파서 자체가 CommonMark대로 init만 굵게 한다. 후처리는 더 바꾸지 않는다.
        XCTAssertEqual(plain(paragraph("__init__.py")), "init.py")
        XCTAssertEqual(plain(paragraph("`__init__.py` 파일")), "__init__.py 파일")
    }

    func testStreamingUnclosedStaysLiteral() {
        for partial in ["**‘숨은", "**‘숨은 혜택’", "**‘숨은 혜택’를 눌러 *"] {
            let t = paragraph(partial)
            XCTAssertTrue(pieces(t, .stronglyEmphasized).isEmpty, partial)
            XCTAssertEqual(plain(t), partial, partial)
        }
        // 닫힌 직후(뒤 글자 전)와 조사가 붙은 뒤 모두 굵게 보여 깜빡이지 않는다.
        XCTAssertEqual(pieces(paragraph("**‘숨은’**"), .stronglyEmphasized), ["‘숨은’"])
        XCTAssertEqual(pieces(paragraph("**‘숨은’**를"), .stronglyEmphasized), ["‘숨은’"])
    }

    func testEscapedMarksStayLiteral() {
        XCTAssertEqual(plain(paragraph("\\*\\*x\\*\\*")), "**x**")
    }

    func testLinkKeptAndOtherBlocks() {
        let t = paragraph("**[‘링크’](https://example.com)**를 눌러")
        XCTAssertEqual(plain(t), "‘링크’를 눌러")
        XCTAssertEqual(pieces(t, .stronglyEmphasized), ["‘링크’"])
        XCTAssertTrue(t.runs.contains { $0.link?.absoluteString == "https://example.com" })

        let blocks = MarkdownBlocks.parse("## **‘제목’**은\n\n- **‘항목’**을\n\n> **‘인용’**은")
        guard case .heading(_, let h) = blocks[0],
              case .list(_, _, let items) = blocks[1], case .paragraph(let li) = items[0][0],
              case .quote(let q) = blocks[2], case .paragraph(let qt) = q[0] else { return XCTFail("\(blocks)") }
        XCTAssertEqual([plain(h), plain(li), plain(qt)], ["‘제목’은", "‘항목’을", "‘인용’은"])
    }

    func testPairsStayInsideOneParagraph() {
        let blocks = MarkdownBlocks.parse("**‘가\n\n나’**를")
        XCTAssertEqual(blocks.count, 2)
        for case .paragraph(let t) in blocks { XCTAssertTrue(plain(t).contains("**")) }
    }

    func testSpokenTextHasNoMarks() {
        let content = AnswerContent(markdown: "**‘숨은 혜택 조회하기’**를 눌러 주세요.")
        XCTAssertEqual(content.spoken, "‘숨은 혜택 조회하기’를 눌러 주세요.")
    }
    // MARK: - 수정 라운드 1: 파서가 CJK 때문에 거부한 모양만 복구

    func testMathAndASCIIOuterStayLiteral() {
        for source in ["2*(3+4)*5", "a**(1/2) 와 b**(1/3)"] {
            let t = paragraph(source)
            XCTAssertEqual(plain(t), source, source)
            XCTAssertTrue(pieces(t, .emphasized).isEmpty && pieces(t, .stronglyEmphasized).isEmpty, source)
        }
    }

    func testDunderNextToKoreanStaysLiteral() {
        for source in ["__init__에서", "__main__이", "필드__name__을"] {
            let t = paragraph(source)
            XCTAssertEqual(plain(t), source, source)
            XCTAssertTrue(pieces(t, .stronglyEmphasized).isEmpty, source)
        }
    }

    func testOpeningSideRejectedByParserIsRepaired() {
        let cases: [(String, String, String)] = [
            ("값은 **“a”**를", "값은 “a”를", "“a”"),
            ("를**‘X’**", "를‘X’", "‘X’"),
            ("를**‘X’**를", "를‘X’를", "‘X’"),
        ]
        for (source, text, bold) in cases {
            let t = paragraph(source)
            XCTAssertEqual(plain(t), text, source)
            XCTAssertEqual(pieces(t, .stronglyEmphasized), [bold], source)
        }
    }

    func testCodeOrLinkInsideCountsAsPunctuation() {
        let code = paragraph("**`코드`**를")
        XCTAssertEqual(plain(code), "코드를")
        XCTAssertEqual(pieces(code, .stronglyEmphasized), ["코드"])
        XCTAssertEqual(pieces(code, .code), ["코드"])
        let link = paragraph("**[링크](https://example.com)**를")
        XCTAssertEqual(pieces(link, .stronglyEmphasized), ["링크"])
    }

    func testStreamingSingleClosingStar() {
        // `**‘a’*`는 파서가 CommonMark대로 앞 `*` 하나를 남기고 기울임을 준다(후처리 전과 같음). 다음 `*`가 오면 굵게.
        let t = paragraph("**‘a’*")
        XCTAssertEqual(plain(t), "*‘a’")
        XCTAssertEqual(pieces(t, .emphasized), ["‘a’"])
        XCTAssertEqual(pieces(paragraph("**‘a’**"), .stronglyEmphasized), ["‘a’"])
    }

    func testPlainAndSpeakablePathsUseSameRule() {
        XCTAssertEqual(MarkdownPlain.text("**‘숨은’**를 눌러"), "‘숨은’를 눌러")
        XCTAssertEqual(MarkdownPlain.text("2*(3+4)*5 와 __init__에서"), "2*(3+4)*5 와 __init__에서")
        XCTAssertEqual(MarkdownPlain.spoken("**(괄호)**를 봐"), "(괄호)를 봐")
        XCTAssertFalse(SpeakableText.speakable(fromMarkdown: "**‘숨은’**를 눌러 주세요.").contains("*"))
        // SpeakableText.cleanup은 원래 남은 `__` 기호를 소리 내지 않게 지우므로, 밑줄 유지는 MarkdownPlain으로 본다.
        XCTAssertEqual(MarkdownPlain.spoken("필드__name__을 봐"), "필드__name__을 봐")
    }
}

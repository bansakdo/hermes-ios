import XCTest
@testable import Hermes

final class SpeakableTextTests: XCTestCase {
    // MARK: 한 번에 바꾸기

    func testHeadingBoldAndListsLoseSymbols() {
        let markdown = "## 오늘 요약\n\n**중요한** 일은 *두 가지*예요.\n\n- 첫째 일\n- 둘째 일\n\n1. 순서 하나\n2. 순서 둘"
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown),
                       "오늘 요약\n중요한 일은 두 가지예요.\n첫째 일\n둘째 일\n순서 하나\n순서 둘")
    }

    func testInlineCodeKeepsWordsWithoutBackticks() {
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: "`git status`로 확인하세요."), "git status로 확인하세요.")
    }

    func testLinksKeepTextAndDropAddresses() {
        let markdown = "[설치 문서](https://example.com/docs/install)를 보세요. 주소는 https://example.com/a?b=1 이에요. <https://raw.example.com/x>"
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown), "설치 문서를 보세요.\n주소는 이에요.")
    }

    func testCitationGroupsAreNotRead() {
        let markdown = "서울은 오늘 맑아요 ([weather.com](https://weather.com/seoul), [kma.go.kr](https://kma.go.kr)). 내일은 비가 와요."
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown), "서울은 오늘 맑아요.\n내일은 비가 와요.")
    }

    func testCitationAfterSentenceEndIsNotRead() {
        // 문장 끝 뒤에 붙은 출처 묶음은 따로 잘려도 호스트 글 링크라 읽지 않는다.
        let markdown = "결과가 나왔어요. ([github.com](https://github.com/a/b))"
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown), "결과가 나왔어요.")
    }

    func testTableReadsRowByRowAsHeaderValue() {
        let markdown = "| 이름 | 나이 | 메모 |\n|---|:---:|---|\n| 철수 | 10 | **반장** |\n| 영희 | 12 |  |"
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown),
                       "이름 철수, 나이 10, 메모 반장\n이름 영희, 나이 12")
    }

    func testPipeLineWithoutSeparatorIsPlainText() {
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: "| 그냥 글이에요\n다음 줄"), "그냥 글이에요\n다음 줄")
    }

    func testCodeBlockBecomesPlaceholder() {
        let markdown = "설명이에요.\n\n```swift\nlet a = 1. // 읽으면 안 됨\n```\n\n끝이에요."
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: markdown), "설명이에요.\n코드는 화면에서 확인\n끝이에요.")
    }

    func testIndentedListLineIsNotCode() {
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: "- 상위\n    - 하위 항목"), "상위\n하위 항목")
    }

    func testRulesQuotesAndHtmlAreDropped() {
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: "> 인용한 말\n\n---\n\n줄<br>바꿈"), "인용한 말\n줄 바꿈")
    }

    func testKoreanSentencesAndNumbersStayWhole() {
        XCTAssertEqual(SpeakableText.speakable(fromMarkdown: "원주율은 3.14예요! 정말요? 네."),
                       "원주율은 3.14예요!\n정말요?\n네.")
    }

    // MARK: 받는 대로 자르기

    private func feed(_ chunks: [String], maxLength: Int = SpeakableText.maxSentenceLength) -> (steps: [[String]], tail: [String]) {
        var splitter = SpeakableSentenceSplitter(maxLength: maxLength)
        let steps = chunks.map { splitter.append($0) }
        return (steps, splitter.finish())
    }

    func testSentenceIsReleasedOnlyAfterFollowingSpace() {
        var splitter = SpeakableSentenceSplitter()
        XCTAssertEqual(splitter.append("안녕하세요."), [])
        XCTAssertEqual(splitter.append(" 오늘"), ["안녕하세요."])
        XCTAssertEqual(splitter.append("은 맑아요"), [])
        XCTAssertEqual(splitter.finish(), ["오늘은 맑아요"])
    }

    func testTokenByTokenMarkdownMatchesWholeConversion() {
        let markdown = "## 정리\n오늘은 **맑**음이에요! [자세히](https://a.com/x) 보세요. 내일은\n- 비 `소식`이 있어요.\n끝"
        let (steps, tail) = feed(markdown.map(String.init))
        XCTAssertEqual(steps.flatMap { $0 } + tail, ["정리", "오늘은 맑음이에요!", "자세히 보세요.", "내일은", "비 소식이 있어요.", "끝"])
        XCTAssertEqual((steps.flatMap { $0 } + tail).joined(separator: "\n"),
                       SpeakableText.speakable(fromMarkdown: markdown))
    }

    func testNewlineEndsSentence() {
        let (steps, tail) = feed(["첫 줄\n", "둘째 줄"])
        XCTAssertEqual(steps, [["첫 줄"], []])
        XCTAssertEqual(tail, ["둘째 줄"])
    }

    func testListNumberIsNotSentenceEnd() {
        let (steps, tail) = feed(["1. 첫째", " 항목\n2. 둘째"])
        XCTAssertEqual(steps.flatMap { $0 } + tail, ["첫째 항목", "둘째"])
    }

    func testUnclosedFenceIsNotSpoken() {
        var splitter = SpeakableSentenceSplitter()
        XCTAssertEqual(splitter.append("설명이에요. 아래를 보세요.\n``"), ["설명이에요.", "아래를 보세요."])
        XCTAssertEqual(splitter.append("`py"), [], "펜스 줄이 끝날 때까지 기다린다")
        XCTAssertEqual(splitter.append("thon\nprint(1). 이건 코드\n"), ["코드는 화면에서 확인"])
        XCTAssertTrue(splitter.isInsideCode)
        XCTAssertEqual(splitter.append("x = 2. y\n"), [])
        XCTAssertEqual(splitter.append("```\n끝이에요. "), ["끝이에요."])
        XCTAssertFalse(splitter.isInsideCode)
        XCTAssertEqual(splitter.finish(), [])
    }

    func testAnswerEndingInsideFenceSpeaksNothingMore() {
        let (steps, tail) = feed(["앞이에요.\n```\n", "let a = 1. b\n"])
        XCTAssertEqual(steps, [["앞이에요.", "코드는 화면에서 확인"], []])
        XCTAssertEqual(tail, [])
    }

    func testTableRowsStreamOneByOne() {
        var splitter = SpeakableSentenceSplitter()
        XCTAssertEqual(splitter.append("| 도시 | 날씨 |\n|---|"), [])
        XCTAssertEqual(splitter.append("---|\n| 서울 | 맑음 |\n| 부"), ["도시 서울, 날씨 맑음"])
        XCTAssertEqual(splitter.append("산 | 비 |\n표 끝이에요. "), ["도시 부산, 날씨 비", "표 끝이에요."])
    }

    func testLongSentenceSplitsAtCommas() {
        let sentence = "가나다라마바사아자차, 카타파하가나다라마바, 사아자차카타파하가나."
        XCTAssertEqual(SpeakableText.splitLong(sentence, maxLength: 20),
                       ["가나다라마바사아자차,", "카타파하가나다라마바,", "사아자차카타파하가나."])
        XCTAssertEqual(SpeakableText.splitLong("1,000원이고 쉼표 없는 아주 긴 문장입니다", maxLength: 5),
                       ["1,000원이고 쉼표 없는 아주 긴 문장입니다"], "숫자 속 쉼표에서는 자르지 않는다")
    }

    func testLongUnfinishedSentenceIsReleasedAtComma() {
        var splitter = SpeakableSentenceSplitter(maxLength: 20)
        XCTAssertEqual(splitter.append("가나다라마바사아자차, 카타파하"), [])
        XCTAssertEqual(splitter.append("가나다라마바사"), ["가나다라마바사아자차,"])
        XCTAssertEqual(splitter.finish(), ["카타파하가나다라마바사"])
    }

    func testFinishResetsForNextAnswer() {
        var splitter = SpeakableSentenceSplitter()
        _ = splitter.append("```\n코드")
        XCTAssertEqual(splitter.finish(), [])
        XCTAssertEqual(splitter.append("새 답이에요. "), ["새 답이에요."])
    }
}

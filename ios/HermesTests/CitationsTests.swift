import SwiftUI
import XCTest
@testable import Hermes

final class CitationsTests: XCTestCase {
    private func rewrite(_ md: String) -> Citations.Result { Citations.rewrite(md) }

    func testParenthesizedDomainLinkBecomesNumberWithoutSpaceOrParens() {
        let r = rewrite("Docker 배포를 지원합니다 ([github.com](https://github.com/example/repo)).")
        XCTAssertEqual(r.markdown, "Docker 배포를 지원합니다[1](hermes-cite:1).")
        XCTAssertEqual(r.sources.map(\.number), [1])
        XCTAssertEqual(r.sources.first?.url.absoluteString, "https://github.com/example/repo")
    }

    func testBareLinksOutsideParenthesesAreNeverCitations() {
        // 리뷰 I1: 괄호 밖 링크는 말이 사라지면 안 된다.
        for md in ["정기 분석을 지원합니다. [docs.docker.com](https://docs.docker.com/compose/)",
                   "자세한 건 [github.com](https://github.com/a/b)에서 보세요.",
                   "See [github.com](https://github.com/x) for details.",
                   "참고 사이트는 [github.com](https://github.com) 입니다",
                   "[a.com](https://a.com/x) 에 있습니다",
                   "끝 [github.com](https://github.com/a/b)"] {
            XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []), md)
        }
    }

    func testLinkTextMustBeTheURLHost() {
        // 리뷰 I1: 제품·파일 이름 링크는 출처가 아니다.
        for md in ["런타임은 [Node.js](https://nodejs.org) 22를 씁니다",
                   "런타임은 ([Node.js](https://nodejs.org)) 22를 씁니다",
                   "- [Next.js](https://nextjs.org) — React 프레임워크",
                   "수정 파일 ([ChatView.swift](https://github.com/a/b/blob/main/ChatView.swift))",
                   "문서 ([README.md](https://github.com/a/b/blob/main/README.md))",
                   "로컬 ([localhost.localdomain](http://localhost))",
                   "다른 곳 ([a.com](https://b.com/x))"] {
            XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []), md)
        }
        let r = rewrite("대소문자 ([WWW.GitHub.com](https://github.com/a)) 무시")
        XCTAssertEqual(r.markdown, "대소문자[1](hermes-cite:1) 무시")
    }

    func testParenthesesWithOtherWordsAreNotCitations() {
        // 리뷰 I1 문제 3: 링크 밖 글이 섞인 괄호는 그대로.
        for md in ["(참고: [a.com](https://a.com/x))", "([a.com](https://a.com/x)과 [b.com](https://b.com/y))",
                   "붙은 링크 ([a.com](https://a.com/x)[b.com](https://b.com/y))", "빈 괄호 () 와 [x]"] {
            XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []), md)
        }
    }

    func testGroupsAtLineOrBlockStartKeepStructure() {
        // 리뷰 I2: 줄 맨 앞(목록·번호·제목·인용·표 칸 기호 뒤)의 묶음은 보통 링크로 둔다.
        let md = """
        출처:
        - ([github.com](https://github.com/a/b))
        - [docs.docker.com](https://docs.docker.com/)
        1. ([a.com](https://a.com/x))
        2) ([a.com](https://a.com/x))
        ## ([a.com](https://a.com/x))
        > ([a.com](https://a.com/x))
        > - ([a.com](https://a.com/x))
        ([a.com](https://a.com/x))
        | h |
        |---|
        | ([a.com](https://a.com/x)) |
        """
        XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []))
        // 목록 항목 글 뒤의 묶음은 바꾼다(목록 기호는 그대로).
        let item = rewrite("- 항목 ([a.com](https://a.com/x))\n- 둘 ([b.com](https://b.com/y))")
        XCTAssertEqual(item.markdown, "- 항목[1](hermes-cite:1)\n- 둘[2](hermes-cite:2)")
        guard case .list(_, _, let items) = MarkdownBlocks.parse(item.markdown).first else { return XCTFail("list") }
        XCTAssertEqual(items.count, 2)
    }

    func testOnlyOnePrecedingSpaceIsRemoved() {
        XCTAssertEqual(rewrite("가  ([a.com](https://a.com/x))").markdown, "가 [1](hermes-cite:1)")
    }

    func testAdjacentGroupsMergeIntoOneMarker() {
        // 리뷰 M1: `¹²`가 12로 읽히지 않게 `1,2`로 합친다.
        XCTAssertEqual(rewrite("둘 ([a.com](https://a.com/x)) ([b.com](https://b.com/y)) 끝").markdown,
                       "둘[1,2](hermes-cite:1,2) 끝")
        XCTAssertEqual(rewrite("둘 ([a.com](https://a.com/x))([a.com](https://a.com/x))").markdown, "둘[1](hermes-cite:1)")
    }

    func testMiddleDotSeparator() {
        XCTAssertEqual(rewrite("가 ([a.com](https://a.com/x) · [b.com](https://b.com/y))").markdown, "가[1,2](hermes-cite:1,2)")
    }

    func testEscapesBeforeMarker() {
        // 리뷰 M2: `\!`는 이미 글자이고, 홀수 `\` 뒤에서는 공백을 지우지 않는다.
        XCTAssertEqual(rewrite("foo\\! ([a.com](https://a.com/x))").markdown, "foo\\![1](hermes-cite:1)")
        XCTAssertEqual(rewrite("foo\\ ([a.com](https://a.com/x))").markdown, "foo\\ [1](hermes-cite:1)")
    }

    func testStreamingPrefixesNeverDecideEarly() {
        // 리뷰 I3: 어느 지점에서 끊어도 닫히지 않은 묶음은 그대로이고, 닫힌 뒤 결과는 끝난 글의 앞부분과 같다.
        let full = "지원합니다 ([github.com](https://github.com/a/b)). 이어서 [github.com](https://github.com/a/b)에서 받습니다."
        let final = rewrite(full)
        XCTAssertEqual(final.markdown, "지원합니다[1](hermes-cite:1). 이어서 [github.com](https://github.com/a/b)에서 받습니다.")
        let chars = Array(full)
        // 묶음을 닫는 `)` 바로 다음 자리(`)).`의 마지막 `.`). 앞부분이 이보다 짧으면 묶음이 아직 닫히지 않았다.
        let close = full.distance(from: full.startIndex, to: full.range(of: ")).")!.upperBound) - 1
        for n in 1...chars.count {
            let prefix = String(chars[0..<n])
            let r = rewrite(prefix)
            if n < close {
                XCTAssertEqual(r, Citations.Result(markdown: prefix, sources: []), prefix)
            } else {
                XCTAssertTrue(final.markdown.hasPrefix(r.markdown), prefix)
                XCTAssertEqual(r.sources, final.sources, prefix)
            }
        }
    }

    func testDuplicateURLsShareANumberAndNumbersFollowFirstAppearance() {
        let md = "가 ([b.com](https://b.com/x)) 나 ([a.com](https://a.com/y)) 다 ([b.com](https://b.com/x))"
        let r = rewrite(md)
        XCTAssertEqual(r.markdown, "가[1](hermes-cite:1) 나[2](hermes-cite:2) 다[1](hermes-cite:1)")
        XCTAssertEqual(r.sources.map(\.url.absoluteString), ["https://b.com/x", "https://a.com/y"])
    }

    func testSeveralLinksInOneGroup() {
        let r = rewrite("둘 다 맞습니다 ([a.com](https://a.com/1), [b.org](https://b.org/2); [a.com](https://a.com/1)).")
        XCTAssertEqual(r.markdown, "둘 다 맞습니다[1,2](hermes-cite:1,2).")
        XCTAssertEqual(r.sources.count, 2)
    }

    func testDescriptiveLinksAndNonHTTPAreUntouched() {
        for md in ["[공식 문서](https://docs.docker.com/)를 보세요 ([설치 안내](https://a.com/x))",
                   "버전 ([v2.0](https://a.com/r)) 참고", "메일 ([a.com](mailto:x@a.com))", "이미지 (![a.com](https://a.com/i.png))"] {
            XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []), md)
        }
    }

    func testLinksInsideCodeAreUntouched() {
        let md = """
        코드 `([a.com](https://a.com/1))` 그대로

        ```
        ([b.com](https://b.com/2))
        ```

        ~~~md
        [c.com](https://c.com/3)
        ~~~
        밖 ([d.com](https://d.com/4))
        """
        let r = rewrite(md)
        XCTAssertTrue(r.markdown.contains("`([a.com](https://a.com/1))`"))
        XCTAssertTrue(r.markdown.contains("\n([b.com](https://b.com/2))\n"))
        XCTAssertTrue(r.markdown.contains("\n[c.com](https://c.com/3)\n"))
        XCTAssertTrue(r.markdown.hasSuffix("밖[1](hermes-cite:1)"))
        XCTAssertEqual(r.sources.map(\.url.absoluteString), ["https://d.com/4"])
    }

    func testNoCitationsMeansNoSources() {
        let md = "그냥 글입니다. [링크](https://a.com) (괄호) [x]"
        XCTAssertEqual(rewrite(md), Citations.Result(markdown: md, sources: []))
        XCTAssertTrue(AnswerContent(markdown: md).sources.isEmpty)
    }

    func testIncompleteLinkWhileStreamingIsLeftAlone() {
        let md = "지원합니다 ([github.com](https://github.com/a"
        XCTAssertEqual(rewrite(md).markdown, md)
    }

    func testExclamationBeforeCitationDoesNotBecomeImage() {
        let r = rewrite("좋아요! ([a.com](https://a.com/x))")
        XCTAssertEqual(r.markdown, "좋아요\\![1](hermes-cite:1)")
        guard case .paragraph(let text) = MarkdownBlocks.parse(r.markdown).first else { return XCTFail("paragraph") }
        XCTAssertEqual(String(text.characters), "좋아요!1")
    }

    func testURLWithParenthesesAndTitle() {
        let r = rewrite("뜻 ([en.wikipedia.org](https://en.wikipedia.org/wiki/Foo_(bar) \"Foo\"))")
        XCTAssertEqual(r.markdown, "뜻[1](hermes-cite:1)")
        XCTAssertEqual(r.sources.first?.url.absoluteString, "https://en.wikipedia.org/wiki/Foo_(bar)")
    }

    func testLabels() {
        let urls = ["https://github.com/example/repo", "https://www.docs.docker.com/compose/",
                    "https://news.example.com/a/first", "https://news.example.com/b/second%20page", "https://github.com"]
        let labels = Citations.sources(for: urls.compactMap(URL.init(string:))).map(\.label)
        XCTAssertEqual(labels, ["github.com · repo", "docs.docker.com",
                                "news.example.com · first", "news.example.com · second page", "github.com"])
    }

    func testIsHostLink() {
        XCTAssertTrue(Citations.isHostLink(text: "github.com", destination: "https://github.com/a"))
        XCTAssertTrue(Citations.isHostLink(text: "www.example.org", destination: "http://example.org"))
        XCTAssertTrue(Citations.isHostLink(text: "Docs.Docker.com", destination: "https://docs.docker.com/x"))
        XCTAssertFalse(Citations.isHostLink(text: "docker.com", destination: "https://docs.docker.com/x"))
        XCTAssertFalse(Citations.isHostLink(text: "Node.js", destination: "https://nodejs.org"))
        XCTAssertFalse(Citations.isHostLink(text: "a.com", destination: "ftp://a.com"))
        XCTAssertFalse(Citations.isHostLink(text: "a.com", destination: "mailto:x@a.com"))
    }

    // MARK: - 답변 내용

    func testAnswerContentKeepsSuperscriptOutOfSpokenTextAndAddsSourceLinks() {
        let content = AnswerContent(markdown: "지원합니다 ([github.com](https://github.com/a/b)).\n\n- 항목 ([a.com](https://a.com/x))")
        XCTAssertEqual(content.spoken, "지원합니다.\n항목")
        XCTAssertEqual(content.links.map(\.absoluteString), ["https://github.com/a/b", "https://a.com/x"])
        XCTAssertEqual(content.sources.map(\.number), [1, 2])
        guard case .paragraph(let text) = content.blocks.first else { return XCTFail("paragraph") }
        XCTAssertEqual(String(text.characters), "지원합니다1.")
        XCTAssertTrue(text.runs.contains { $0.link?.scheme == Citations.scheme })
    }

    func testStyledCitationIsSuperscriptAccentWithoutLink() {
        let content = AnswerContent(markdown: "가 ([a.com](https://a.com/x))")
        guard case .paragraph(let text) = content.blocks.first else { return XCTFail("paragraph") }
        let styled = MarkdownStyle.styled(text)
        let number = styled.runs.first { String(styled[$0.range].characters) == "1" }
        XCTAssertNotNil(number)
        XCTAssertNil(number?.link)
        XCTAssertEqual(number?.baselineOffset, 6)
    }

    func testStyledStrongBecomesSemiboldOnlyForParagraphs() {
        guard case .paragraph(let text) = MarkdownBlocks.parse("본문 **굵게**").first else { return XCTFail("paragraph") }
        let semibold = MarkdownStyle.styled(text, strong: MarkdownStyle.paragraphStrong)
        let strongRun = semibold.runs.first { String(semibold[$0.range].characters) == "굵게" }
        XCTAssertEqual(strongRun?.font, MarkdownStyle.paragraphStrong)
        XCTAssertEqual(strongRun?.inlinePresentationIntent?.contains(.stronglyEmphasized), false)
        // 제목·표(strong 없음)는 기본 굵게 그대로.
        let plain = MarkdownStyle.styled(text)
        XCTAssertEqual(plain.runs.first { String(plain[$0.range].characters) == "굵게" }?.inlinePresentationIntent?
            .contains(.stronglyEmphasized), true)
    }
}

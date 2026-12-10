import XCTest
@testable import Hermes

final class ToolCallPresentationTests: XCTestCase {
    private func decode(_ json: String) throws -> ChatMessage {
        let d = JSONDecoder()
        d.keyDecodingStrategy = .convertFromSnakeCase
        return try d.decode(ChatMessage.self, from: Data(json.utf8))
    }

    private let base = #""id":"m_1","chat_id":"c_1","content":"x","status":"final","created_at":"a","updated_at":"a""#

    func testToolDecodeAndStatusText() throws {
        let m = try decode(#"{\#(base),"role":"tool","tool":{"call_id":"c","name":"terminal","summary":"ls","args":"{\"command\": \"ls\"}","status":"ok","duration_ms":400,"result":"{\"output\": \"18\", \"exit_code\": 0, \"error\": null}","path":null,"diff":null,"diff_truncated":false}}"#)
        let call = try XCTUnwrap(m.tool)
        XCTAssertEqual(call.name, "terminal")
        XCTAssertEqual(call.durationMs, 400)
        XCTAssertEqual(ToolCallPresentation.status(call).text, "완료 · 0.4초")
        XCTAssertFalse(ToolCallPresentation.status(call).isFailure)
        XCTAssertEqual(ToolCallPresentation.inputText(call), "ls")
        XCTAssertEqual(ToolCallPresentation.resultText(call), "18")
        XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "t", status: "running")).text, "실행 중")
        let failed = ToolCallPresentation.status(ToolCall(name: "t", status: "failed"))
        XCTAssertEqual(failed.text, "실패")
        XCTAssertTrue(failed.isFailure)
        XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "t", status: "ok", durationMs: 12_400)).text, "완료 · 12초")
    }

    func testLegacyToolRowWithoutToolField() throws {
        let m = try decode(#"{\#(base),"role":"tool"}"#)
        XCTAssertNil(m.tool)
        XCTAssertNil(m.reasoning)
        XCTAssertEqual(m.role, .tool)
    }

    func testReasoningDecodeAndHeader() throws {
        let m = try decode(#"{\#(base),"role":"assistant","reasoning":"생각","reasoning_ms":12000}"#)
        XCTAssertEqual(m.reasoning, "생각")
        XCTAssertEqual(ReasoningPresentation.header(reasoningMs: m.reasoningMs, streaming: false), "생각 과정 · 12초")
        XCTAssertEqual(ReasoningPresentation.header(reasoningMs: nil, streaming: true), "생각 중")
    }

    func testResultAndInputFormatting() {
        let pretty = ToolCall(name: "x", args: #"{"b": 2, "a": "/p"}"#, status: "ok", result: "plain text")
        XCTAssertEqual(ToolCallPresentation.inputText(pretty), "{\n  \"a\" : \"/p\",\n  \"b\" : 2\n}")
        XCTAssertEqual(ToolCallPresentation.resultText(pretty), "plain text")
        let exit = ToolCall(name: "terminal", status: "failed", result: #"{"output": "boom", "exit_code": 2}"#)
        XCTAssertEqual(ToolCallPresentation.resultText(exit), "boom\n종료 코드 2")
        XCTAssertEqual(ToolCallPresentation.resultText(ToolCall(name: "x", status: "failed", error: "denied")), "denied")
        XCTAssertNil(ToolCallPresentation.inputText(ToolCall(name: "x", args: "{}")))
    }

    func testDiffParseCountsAndKinds() {
        let diff = "--- a/f.py\n+++ b/f.py\n@@ -1,3 +1,4 @@\n ctx\n-old\n+new1\n+new2\n+new3\n"
        let p = DiffLines.parse(diff)
        XCTAssertEqual(p.added, 3)
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.lines.map(\.kind), [.header, .header, .hunk, .context, .removed, .added, .added, .added])
        XCTAssertEqual(DiffLines.summaryText(p), "+3 −1")
    }

    func testDiffSummaryText() {
        // 첫 @@ 뒤의 `--- x`는 삭제 줄이다.
        let p = DiffLines.parse("@@ -1 +1 @@\n--- x\n+y")
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.added, 1)
        XCTAssertEqual(DiffLines.summaryText(p), "+1 −1")
    }

    func testIconAndAccessibilityLabel() {
        XCTAssertEqual(ToolCallPresentation.icon(for: "terminal"), "terminal")
        XCTAssertEqual(ToolCallPresentation.icon(for: "unknown_tool"), "wrench.and.screwdriver")
        let label = ToolCallPresentation.accessibilityLabel(ToolCall(name: "patch", summary: "f.py", status: "ok", durationMs: 400, diff: "@@\n+a\n-b"), diffSummary: "+1 −1")
        XCTAssertTrue(label.hasPrefix("🔧"))
        XCTAssertTrue(label.contains("+1 −1"))
    }

    func testAccessibilityLabelDoesNotRepeatName() {
        let call = ToolCall(name: "terminal", summary: "terminal ls -la", status: "ok", durationMs: 400)
        XCTAssertEqual(ToolCallPresentation.accessibilityLabel(call), "🔧 명령 실행 · ls -la · 완료 · 0.4초")
        let bare = ToolCall(name: "terminal", summary: "terminal", status: "running")
        XCTAssertEqual(ToolCallPresentation.accessibilityLabel(bare), "🔧 명령 실행 · 실행 중")
    }

    func testStagedMemoryToolShowsPending() {
        let staged = ToolCall(name: "memory", status: "ok", durationMs: 300, result: #"{"success": true, "staged": true, "pending_id": "ab12"}"#)
        XCTAssertEqual(ToolCallPresentation.status(staged).text, "승인 대기")
        XCTAssertFalse(ToolCallPresentation.status(staged).isFailure)
        XCTAssertEqual(ToolCallPresentation.displayName("memory"), "기억")
        let notStaged = [#"{"success": true}"#, #"{"staged": false}"#, #"{"staged": "true"}"#, #"{"staged": 1}"#, "not json", #"[{"staged": true}]"#]
        for r in notStaged {
            XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "memory", status: "ok", result: r)).text, "완료", r)
        }
        XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "memory", status: "ok")).text, "완료")
        XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "terminal", status: "ok", result: #"{"staged": true}"#)).text, "완료")
        XCTAssertEqual(ToolCallPresentation.status(ToolCall(name: "memory", status: "running", result: #"{"staged": true}"#)).text, "실행 중")
        XCTAssertTrue(ToolCallPresentation.status(ToolCall(name: "memory", status: "failed", result: #"{"staged": true}"#)).isFailure)
    }

    // MARK: 한국어 도구 이름

    func testKnownToolsHaveKoreanNounNames() {
        let expected: [String: String] = [
            "web_search": "웹 검색", "web_extract": "웹 페이지 읽기", "terminal": "명령 실행", "execute_code": "코드 실행",
            "read_file": "파일 읽기", "write_file": "파일 쓰기", "search_files": "파일 검색", "patch": "파일 수정",
            "memory": "기억", "skills_list": "스킬 목록", "skill_view": "스킬 보기", "skill_manage": "스킬 관리",
            "cronjob_manage": "작업 관리", "browser_navigate": "브라우저 열기", "image_generate": "이미지 생성",
            "vision_analyze": "이미지 분석", "delegate_task": "작업 위임", "todo_list": "할 일 목록", "clarify": "질문",
            "session_search": "대화 기록 검색", "kanban_create": "칸반 카드 생성", "process_manage": "프로세스 관리",
        ]
        for (raw, name) in expected { XCTAssertEqual(ToolCallPresentation.displayName(raw), name, raw) }
        XCTAssertEqual(ToolCallPresentation.displayName("Terminal"), "명령 실행", "대소문자 무시")
        XCTAssertEqual(ToolCallPresentation.displayName(" search_files "), "파일 검색")
        for name in ToolCallPresentation.toolNames.values {
            XCTAssertFalse(name.hasSuffix("요") || name.hasSuffix("다"), "명사형: \(name)")
        }
    }

    func testMCPAndFamiliesAndFallback() {
        XCTAssertEqual(ToolCallPresentation.displayName("mcp__github__create_issue"), "MCP 도구")
        XCTAssertEqual(ToolCallPresentation.displayName("mcp_linear_list"), "MCP 도구")
        XCTAssertEqual(ToolCallPresentation.displayName("browser_new_tab"), "브라우저", "표에 없는 같은 갈래")
        XCTAssertEqual(ToolCallPresentation.displayName("kanban_archive"), "칸반")
        XCTAssertEqual(ToolCallPresentation.displayName("my_custom-tool"), "my custom tool", "모르는 도구는 읽기 좋게")
        XCTAssertEqual(ToolCallPresentation.displayName("feishu_doc_read"), "feishu doc read")
        XCTAssertEqual(ToolCallPresentation.displayName("search"), "search", "밑줄 없는 이름은 그대로")
        XCTAssertEqual(ToolCallPresentation.displayName("__"), "도구")
        XCTAssertEqual(ToolCallPresentation.displayName(""), "도구")
    }

    /// 통화 자막의 도구 줄: 한국어 이름 · 개수, 아이콘은 원래 이름으로 고른다. 구조화 안 된 옛 줄은 첫 줄 그대로.
    func testCallToolLineUsesKoreanName() {
        func toolMessage(_ id: String, _ name: String?) -> ChatMessage {
            var m = ChatMessage(id: id, chatId: "c", role: .tool, content: name == nil ? "🔧 옛 도구 줄\n자세히" : "",
                                status: .final, createdAt: "2026-11-14T09:00:00.000000+09:00",
                                updatedAt: "2026-11-14T09:00:00.000000+09:00", clientMsgId: nil)
            if let name { m.tool = ToolCall(name: name, summary: nil, status: "ok") }
            return m
        }
        let line = VoiceCallToolLine.make([toolMessage("1", "terminal"), toolMessage("2", "search_files")])
        XCTAssertEqual(line?.text, "파일 검색 · 도구 2개")
        XCTAssertEqual(line?.icon, ToolCallPresentation.icon(for: "search_files"))
        XCTAssertEqual(VoiceCallToolLine.make([toolMessage("3", "mcp__notion__search")])?.text, "MCP 도구 · 도구 1개")
        XCTAssertEqual(VoiceCallToolLine.make([toolMessage("4", "weird_tool")])?.text, "weird tool · 도구 1개")
        XCTAssertEqual(VoiceCallToolLine.make([toolMessage("5", nil)])?.text, "🔧 옛 도구 줄 · 도구 1개")
        XCTAssertNil(VoiceCallToolLine.make([]))
    }

    func testDiffPreviewSkipsFileHeaders() {
        let diff = "diff --git a/f b/f\nindex 1..2\n--- a/f\n+++ b/f\n@@ -1,3 +1,3 @@\n a\n-b\n+c\n d\n"
        let lines = DiffLines.parse(diff).lines
        let preview = DiffLines.preview(lines)
        XCTAssertEqual(preview.shown.map(\.text), ["@@ -1,3 +1,3 @@", " a", "-b", "+c", " d"])
        XCTAssertFalse(preview.clipped, "머리줄만 넘치는 diff는 전체 보기가 필요 없다")
        XCTAssertEqual(lines.count, 9, "전체 시트·복사용 줄에는 머리줄이 남는다")

        let long = DiffLines.parse("--- a/f\n+++ b/f\n@@ -1,7 +1,7 @@\n" + (1...7).map { " l\($0)" }.joined(separator: "\n")).lines
        let clipped = DiffLines.preview(long)
        XCTAssertEqual(clipped.shown.count, ToolCallPresentation.previewLines)
        XCTAssertEqual(clipped.shown.first?.kind, .hunk)
        XCTAssertTrue(clipped.clipped)
    }

    func testMultiFileDiffCountsOnlyBodies() {
        let diff = "diff --git a/a b/a\nindex 1..2\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\ndiff --git a/b b/b\nindex 3..4\n--- a/b\n+++ b/b\n@@ -1 +1,2 @@\n z\n+w\n+v\n"
        let p = DiffLines.parse(diff)
        XCTAssertEqual(p.added, 3)
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.lines.filter { $0.kind == .header }.count, 8)
        // diff 줄 없이 이어 붙인 두 번째 파일의 머리줄 쌍
        let q = DiffLines.parse("--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-p\n+q")
        XCTAssertEqual(q.added, 2)
        XCTAssertEqual(q.removed, 2)
    }

    func testDiffCRLFAndNoNewlineMarker() {
        let p = DiffLines.parse("@@ -1 +1 @@\r\n-a\r\n+b\r\n\\ No newline at end of file\r\n")
        XCTAssertEqual(p.added, 1)
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.lines.last, DiffLine(kind: .context, text: "\\ No newline at end of file"))
        XCTAssertEqual(p.lines[1].text, "-a")
    }

    func testIconOrderAndThread() {
        XCTAssertEqual(ToolCallPresentation.icon(for: "search_files"), "magnifyingglass")
        XCTAssertEqual(ToolCallPresentation.icon(for: "read_file"), "doc.text")
        XCTAssertEqual(ToolCallPresentation.icon(for: "thread_summary"), "wrench.and.screwdriver")
    }

    func testResultTruncatedDecodes() throws {
        let m = try decode(#"{\#(base),"role":"tool","tool":{"name":"terminal","status":"ok","result_truncated":true}}"#)
        XCTAssertEqual(m.tool?.resultTruncated, true)
        XCTAssertEqual(try decode(#"{\#(base),"role":"tool","tool":{"name":"t"}}"#).tool?.resultTruncated, false)
    }

    func testHunkBodyLinesLookingLikeHeaders() {
        let p = DiffLines.parse("@@ -1,2 +1,2 @@\n--- foo\n+++ bar\n keep\n")
        // 본문의 `--- foo`(삭제 `-- foo`)와 `+++ bar`(추가 `++ bar`)
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.added, 1)
        XCTAssertEqual(p.lines.map(\.kind), [.hunk, .removed, .added, .context])
    }

    func testMultiFileWithAndWithoutDiffGit() {
        let a = DiffLines.parse("--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-p\n+q\n")
        XCTAssertEqual(a.added, 2)
        XCTAssertEqual(a.removed, 2)
        XCTAssertEqual(a.lines.filter { $0.kind == .header }.count, 4)
        let b = DiffLines.parse("diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ -1 +1 @@\n-x\n+y\ndiff --git a/b b/b\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-p\n+q\n")
        XCTAssertEqual(b.added, 2)
        XCTAssertEqual(b.removed, 2)
    }

    func testYamlSeparatorInsideHunk() {
        let p = DiffLines.parse("@@ -1,3 +1,3 @@\n a: 1\n----\n+---\n b: 2\n")
        // 본문 `----`(삭제 `---`)와 `+---`(추가 `---`)
        XCTAssertEqual(p.removed, 1)
        XCTAssertEqual(p.added, 1)
        XCTAssertFalse(p.lines.contains { $0.kind == .header })
    }

    func testMalformedHunkFallsBack() {
        let p = DiffLines.parse("@@ nonsense @@\n-a\n+b\n--- a/b\n+++ b/b\n@@ -1 +1 @@\n-c\n+d\n")
        XCTAssertEqual(p.removed, 2)
        XCTAssertEqual(p.added, 2)
    }
}

// 구현 목적: 구조화된 도구 호출(message.tool)을 카드로 그린다(접힘 한 줄 + 펼침 입력/결과/변경 내역).
// 설계: 문구·diff 분석·JSON 보기 좋게 바꾸기는 뷰와 분리한 순수 함수라 단위 테스트한다. 색은 Theme 토큰만 쓴다.
import SwiftUI
import UIKit

enum ToolCallPresentation {
    /// 상태 글. 실패만 isFailure(Theme.warn으로 그린다).
    static func status(_ call: ToolCall) -> (text: String, isFailure: Bool) {
        switch call.status {
        case "running": return ("실행 중", false)
        case "failed": return ("실패", true)
        default:
            if isStagedMemory(call) { return ("승인 대기", false) }
            guard let ms = call.durationMs else { return ("완료", false) }
            return ("완료 · \(seconds(ms))초", false)
        }
    }

    /// 기억 도구가 저장을 승인 대기로 넘겼는가. 결과 JSON이 객체이고 `"staged": true`일 때만 참이다.
    static func isStagedMemory(_ call: ToolCall) -> Bool {
        guard call.name == "memory", let data = call.result?.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let staged = obj["staged"] as? NSNumber,
              CFGetTypeID(staged) == CFBooleanGetTypeID() else { return false }
        return staged.boolValue
    }

    /// 1초 아래·10초 아래는 소수 한 자리, 그 이상은 정수.
    static func seconds(_ ms: Int) -> String {
        let s = Double(max(ms, 0)) / 1000
        return s < 10 ? String(format: "%.1f", s) : String(Int(s.rounded()))
    }

    static func icon(for name: String) -> String {
        let n = name.lowercased()
        if n.contains("terminal") || n.contains("shell") || n.contains("bash") || n.contains("exec") { return "terminal" }
        if n.contains("search") || n.contains("grep") || n.contains("find") { return "magnifyingglass" }
        if n.contains("patch") || n.contains("edit") { return "pencil.and.outline" }
        if n.contains("write") { return "square.and.pencil" }
        if n.hasPrefix("read") || n.contains("_read") || n.contains("file") { return "doc.text" }
        if n.contains("web") || n.contains("browse") || n.contains("fetch") || n.contains("http") { return "globe" }
        return "wrench.and.screwdriver"
    }

    /// 접근성·옛 한 줄과 같은 모양의 요약: `🔧 이름 · 요약 · 상태`.
    /// 요약은 "이름 세부" 꼴이라 이름 줄과 겹치지 않게 이름을 뗀다.
    static func detail(_ call: ToolCall) -> String? {
        guard let s = call.summary else { return nil }
        guard s.hasPrefix(call.name + " ") else { return s == call.name ? nil : s }
        return String(s.dropFirst(call.name.count + 1))
    }

    static func accessibilityLabel(_ call: ToolCall, diffSummary: String? = nil) -> String {
        var parts = [displayName(call.name)]
        if let d = detail(call), !d.isEmpty { parts.append(d) }
        parts.append(status(call).text)
        if let diffSummary { parts.append(diffSummary) }
        return "🔧 " + parts.joined(separator: " · ")
    }

    /// 입력 칸 글: `{"command": ...}` 하나뿐이면 명령 문자열, 아니면 보기 좋은 JSON, 못 읽으면 원문.
    static func inputText(_ call: ToolCall) -> String? {
        guard let raw = call.args?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty, raw != "{}" else { return nil }
        if let dict = parsedObject(raw), dict.count == 1, let cmd = dict["command"] as? String { return cmd }
        return pretty(raw)
    }

    /// 결과 칸 글: `output`이 있으면 그 글(종료 코드가 0이 아니면 덧붙임), 아니면 보기 좋은 JSON·원문. 비면 오류 글.
    static func resultText(_ call: ToolCall) -> String? {
        if let raw = call.result?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            if let dict = parsedObject(raw), let out = dict["output"] as? String {
                var text = out
                if let code = dict["exit_code"] as? Int, code != 0 { text += (text.isEmpty ? "" : "\n") + "종료 코드 \(code)" }
                if text.isEmpty, let err = dict["error"] as? String, !err.isEmpty { text = err }
                if !text.isEmpty { return text }
            }
            return pretty(raw)
        }
        if let e = call.error, !e.isEmpty { return e }
        return nil
    }

    /// D9: `terminal` 도구 호출의 `args.command`. 다른 도구이거나 명령이 없으면 nil.
    static func terminalCommand(_ call: ToolCall) -> String? {
        guard call.name.lowercased() == "terminal", let raw = call.args,
              let cmd = parsedObject(raw)?["command"] as? String,
              !cmd.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return cmd
    }

    /// `터미널에서 열기`로 입력해도 되는 명령. 끝 줄바꿈은 걷고, 안에 줄바꿈·제어 문자가 있으면 nil(입력하는 순간 실행되므로).
    static func terminalInputCommand(_ call: ToolCall) -> String? {
        terminalCommand(call).flatMap(TerminalInput.safeCommand)
    }

    private static func parsedObject(_ raw: String) -> [String: Any]? {
        guard let data = raw.data(using: .utf8) else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func pretty(_ raw: String) -> String {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data), obj is [String: Any] || obj is [Any],
              let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let text = String(data: out, encoding: .utf8) else { return raw }
        return text
    }

    /// 미리보기 줄 수 한계. 넘으면 `전체 보기`.
    static let previewLines = 6
}

struct DiffLine: Equatable {
    enum Kind: Equatable { case added, removed, hunk, context, header }
    var kind: Kind
    var text: String
}

enum DiffLines {
    /// unified diff를 줄 종류로 나눈다. 첫 `@@` 앞의 `---`/`+++`/`diff`/`index` 줄은 머리줄이라 개수에서 뺀다.
    static func parse(_ diff: String) -> (lines: [DiffLine], added: Int, removed: Int) {
        var lines: [DiffLine] = []
        var added = 0, removed = 0
        // 열린 hunk의 남은 (옛, 새) 줄 수. nil이면 세지 않는 모드(머리줄 쌍 규칙으로 대신한다).
        var remaining: (old: Int, new: Int)?
        var inHunk = false
        var raw = diff.components(separatedBy: "\n").map { $0.hasSuffix("\r") ? String($0.dropLast()) : $0 }
        if raw.last == "" { raw.removeLast() }
        for (i, line) in raw.enumerated() {
            if line.hasPrefix("@@") {
                inHunk = true
                remaining = hunkCounts(line)
                lines.append(DiffLine(kind: .hunk, text: line))
                continue
            }
            if line.hasPrefix("diff ") {
                inHunk = false
                remaining = nil
                lines.append(DiffLine(kind: .header, text: line))
                continue
            }
            if line.hasPrefix("\\") { // "\ No newline at end of file": 어느 쪽도 소비하지 않는다.
                lines.append(DiffLine(kind: .context, text: line))
                continue
            }
            if let r = remaining, r.old > 0 || r.new > 0 {
                // 줄 수가 남은 동안은 `--- `·`+++ `로 시작해도 본문이다.
                if line.hasPrefix("+") {
                    added += 1
                    remaining = (r.old, max(r.new - 1, 0))
                    lines.append(DiffLine(kind: .added, text: line))
                } else if line.hasPrefix("-") {
                    removed += 1
                    remaining = (max(r.old - 1, 0), r.new)
                    lines.append(DiffLine(kind: .removed, text: line))
                } else {
                    remaining = (max(r.old - 1, 0), max(r.new - 1, 0))
                    lines.append(DiffLine(kind: .context, text: line))
                }
                continue
            }
            let counted = remaining != nil // hunk가 끝났다: 다음 @@ 전까지 머리줄 규칙
            let isHeader: Bool
            if counted || !inHunk {
                isHeader = line.hasPrefix("--- ") || line.hasPrefix("+++ ") || line.hasPrefix("index ")
            } else {
                // 세지 않는 hunk(줄 수가 깨짐): 다음 줄이 `+++ `인 `--- `만 새 파일 머리줄로 본다.
                isHeader = line.hasPrefix("--- ") && i + 1 < raw.count && raw[i + 1].hasPrefix("+++ ")
                if isHeader { inHunk = false }
            }
            if isHeader {
                lines.append(DiffLine(kind: .header, text: line))
            } else if line.hasPrefix("+") {
                added += 1
                lines.append(DiffLine(kind: .added, text: line))
            } else if line.hasPrefix("-") {
                removed += 1
                lines.append(DiffLine(kind: .removed, text: line))
            } else {
                lines.append(DiffLine(kind: .context, text: line))
            }
        }
        return (lines, added, removed)
    }

    /// `@@ -a[,b] +c[,d] @@`에서 (b, d)(생략하면 1). 모양이 다르면 nil.
    private static func hunkCounts(_ line: String) -> (old: Int, new: Int)? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 3, parts[0] == "@@", parts[1].hasPrefix("-"), parts[2].hasPrefix("+") else { return nil }
        func count(_ p: Substring) -> Int? {
            let nums = p.dropFirst().split(separator: ",", omittingEmptySubsequences: false)
            guard (1...2).contains(nums.count), Int(nums[0]) != nil else { return nil }
            return nums.count == 2 ? Int(nums[1]) : 1
        }
        guard let o = count(parts[1]), let n = count(parts[2]), o >= 0, n >= 0 else { return nil }
        return (o, n)
    }

    /// 접힌 카드의 미리보기 줄: 파일 머리줄(`---`·`+++`·`diff`·`index`)은 경로가 이미 보이므로 빼고 앞에서 limit줄.
    /// clipped면 `전체 보기`를 띄운다(전체 시트와 복사 글은 머리줄을 그대로 둔다).
    static func preview(_ lines: [DiffLine], limit: Int = ToolCallPresentation.previewLines) -> (shown: [DiffLine], clipped: Bool) {
        let body = lines.filter { $0.kind != .header }
        return (Array(body.prefix(limit)), body.count > limit)
    }

    /// `+3 −1`(빼기는 U+2212).
    static func summaryText(_ parsed: (lines: [DiffLine], added: Int, removed: Int)) -> String {
        "+\(parsed.added) −\(parsed.removed)"
    }
}

// MARK: - 뷰

struct ToolCallCard: View {
    let call: ToolCall
    /// 펼침을 기억할 키(목록 셀 안: ChatRowMemory, 셀을 다시 써도 남는다). 없으면 이 카드의 @State.
    private let memoryKey: String?
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var localExpanded = false
    @State private var sheet: ToolSheetContent?
    // 파싱·JSON 정리는 카드를 만들 때 한 번만 한다(body는 자주 다시 계산된다). 스트리밍 중 부모가 다시 그려질 때
    // 카드가 새로 만들어지지 않게 MessageRow는 Equatable(.equatable())이다.
    private let status: (text: String, isFailure: Bool)
    private let parsedDiff: (lines: [DiffLine], added: Int, removed: Int)?
    private let diffSummary: String?
    private let input: String?
    private let result: String?

    init(call: ToolCall, memoryKey: String? = nil) {
        self.call = call
        self.memoryKey = memoryKey
        status = ToolCallPresentation.status(call)
        if let d = call.diff, !d.isEmpty {
            let parsed = DiffLines.parse(d)
            parsedDiff = parsed
            diffSummary = DiffLines.summaryText(parsed)
        } else {
            parsedDiff = nil
            diffSummary = nil
        }
        input = ToolCallPresentation.inputText(call)
        result = ToolCallPresentation.resultText(call)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            if expanded { details }
        }
        .background(Theme.chip, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
        .sheet(item: $sheet) { ToolFullSheet(content: $0) }
    }

    private var header: some View {
        Button(action: toggle) { headerLabel }
            .buttonStyle(.plain)
            .accessibilityLabel(ToolCallPresentation.accessibilityLabel(call, diffSummary: diffSummary))
            .accessibilityValue(expanded ? "펼침" : "접힘")
            .accessibilityIdentifier("message.tool")
            .contextMenu { ToolTerminalMenu(call: call, result: result) }
    }

    private var headerLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: ToolCallPresentation.icon(for: call.name))
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .frame(width: 20)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                Text(ToolCallPresentation.displayName(call.name)).font(.footnote.weight(.semibold)).foregroundStyle(Theme.strong)
                if let s = ToolCallPresentation.detail(call), !s.isEmpty {
                    Text(s).font(.caption).foregroundStyle(Theme.muted).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if call.status == "running" { ProgressView().controlSize(.small).tint(Theme.accent) }
            VStack(alignment: .trailing, spacing: 1) {
                Text(status.text)
                    .font(.caption)
                    .foregroundStyle(status.isFailure ? Theme.warn : Theme.muted)
                if let diffSummary {
                    Text(diffSummary).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
                }
            }
            Image(systemName: "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.muted)
                .rotationEffect(.degrees(expanded ? 180 : 0))
                .accessibilityHidden(true)
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var expanded: Bool {
        if let memory, let memoryKey { memory.isExpanded(memoryKey) } else { localExpanded }
    }

    private func toggle() {
        withAnimation(.easeOut(duration: 0.15)) {
            if let memory, let memoryKey { memory.toggle(memoryKey) } else { localExpanded.toggle() }
        }
    }

    @ViewBuilder
    private var details: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let input {
                ToolTextBlock(title: "입력", text: input, onFull: { sheet = .text(title: "입력", text: input, truncated: false) })
            }
            if let parsed = parsedDiff {
                DiffBlock(path: call.path, parsed: parsed, truncated: call.diffTruncated,
                          onFull: { sheet = .diff(path: call.path, text: call.diff ?? "", truncated: call.diffTruncated) })
            }
            if let result {
                ToolTextBlock(title: "결과", text: result, truncated: call.resultTruncated,
                              onFull: { sheet = .text(title: "결과", text: result, truncated: call.resultTruncated) },
                              isFailure: status.isFailure)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 12)
    }
}

/// terminal 도구만 메뉴가 있다(카드 머리와 펼친 도구 목록의 한 줄이 같이 쓴다). 명령 복사·터미널에서 열기(입력만, 실행은
/// 사용자)는 명령이 있을 때, 결과 복사는 결과가 있을 때(서로 독립).
struct ToolTerminalMenu: View {
    let call: ToolCall
    /// 결과 칸 글(ToolCallPresentation.resultText). 카드는 만들 때 구한 값을 넘긴다.
    let result: String?
    @Environment(TerminalPresenter.self) private var terminal: TerminalPresenter?

    var body: some View {
        if let command = ToolCallPresentation.terminalCommand(call) {
            Button { UIPasteboard.general.string = command } label: {
                Label("명령 복사", systemImage: "doc.on.doc")
            }
            if let terminal, let input = ToolCallPresentation.terminalInputCommand(call) {
                Button { terminal.open(initialInput: input) } label: {
                    Label("터미널에서 열기", systemImage: "terminal")
                }
            }
        }
        if call.name.lowercased() == "terminal", let result {
            Button { UIPasteboard.general.string = result } label: {
                Label("결과 복사", systemImage: "doc.on.clipboard")
            }
        }
    }
}

enum ToolSheetContent: Identifiable {
    /// truncated: 서버가 일부만 저장했다(시트 아래에 `일부만 저장됨`).
    case text(title: String, text: String, truncated: Bool)
    case diff(path: String?, text: String, truncated: Bool)

    var id: String {
        switch self {
        case .text(let title, _, _): "text-\(title)"
        case .diff: "diff"
        }
    }
}

private struct BlockHeader: View {
    let title: String
    var trailing: String? = nil
    let copyText: String

    var body: some View {
        HStack {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(Theme.muted)
            if let trailing {
                Text(trailing).font(.caption2.monospacedDigit()).foregroundStyle(Theme.muted)
            }
            Spacer()
            CopyButton(text: copyText, identifier: "tool.copy")
        }
    }
}

private struct FullViewButton: View {
    let action: () -> Void
    var body: some View {
        Button("전체 보기", action: action)
            .font(.caption.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .frame(minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityIdentifier("tool.full")
    }
}

private func previewText(_ text: String) -> (shown: String, clipped: Bool) {
    let lines = text.components(separatedBy: "\n")
    guard lines.count > ToolCallPresentation.previewLines else { return (text, false) }
    return (lines.prefix(ToolCallPresentation.previewLines).joined(separator: "\n"), true)
}

private struct ToolTextBlock: View {
    let title: String
    let text: String
    var truncated = false
    let onFull: () -> Void
    var isFailure = false

    var body: some View {
        let preview = previewText(text)
        VStack(alignment: .leading, spacing: 0) {
            BlockHeader(title: title, copyText: text)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(preview.shown)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(isFailure ? Theme.warn : Theme.text)
                    .textSelection(.enabled)
            }
            if preview.clipped || truncated { FullViewButton(action: onFull) }
        }
    }
}

private struct DiffBlock: View {
    let path: String?
    let parsed: (lines: [DiffLine], added: Int, removed: Int)
    let truncated: Bool
    let onFull: () -> Void

    var body: some View {
        let preview = DiffLines.preview(parsed.lines)
        VStack(alignment: .leading, spacing: 0) {
            BlockHeader(title: "변경 내역", trailing: DiffLines.summaryText(parsed),
                        copyText: parsed.lines.map(\.text).joined(separator: "\n"))
            if let path, !path.isEmpty {
                Text(path).font(.system(.caption2, design: .monospaced)).foregroundStyle(Theme.muted).lineLimit(1).truncationMode(.head)
            }
            DiffLinesView(lines: preview.shown)
                .padding(.top, 4)
            if preview.clipped || truncated { FullViewButton(action: onFull) }
        }
    }
}

/// 줄 단위로 색을 입힌 diff(고정폭, 가로 스크롤). 추가 = accent 12%, 삭제 = warn 12%, `@@`·머리줄 = muted.
struct DiffLinesView: View {
    let lines: [DiffLine]
    var lazy = false

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            // 줄 너비를 맞추려고 쌓는 틀 전체에 fixedSize를 준다: 모든 줄이 가장 긴 줄만큼 늘어나 색 띠가 한 폭이 된다.
            // 긴 diff만 지연 로딩: 지연 스택은 줄 너비를 한꺼번에 못 재서 색 띠가 고르지 않다. 그래서 2000줄까지는 즉시 그린다.
            if lazy, lines.count > 2000 {
                LazyVStack(alignment: .leading, spacing: 0) { rows }.fixedSize(horizontal: true, vertical: false)
            } else {
                VStack(alignment: .leading, spacing: 0) { rows }.fixedSize(horizontal: true, vertical: false)
            }
        }
        .background(Theme.surface, in: .rect(cornerRadius: 8))
        .clipShape(.rect(cornerRadius: 8))
    }

    private var rows: some View {
        ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
            Text(line.text.isEmpty ? " " : line.text)
                .font(.system(.caption, design: .monospaced))
                .foregroundStyle(line.kind == .hunk || line.kind == .header ? Theme.muted : Theme.text)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(background(line.kind))
                .textSelection(.enabled)
        }
    }

    private func background(_ kind: DiffLine.Kind) -> Color {
        switch kind {
        case .added: Theme.accent.opacity(0.12)
        case .removed: Theme.warn.opacity(0.12)
        default: .clear
        }
    }
}

/// `전체 보기` 시트. diff는 만들 때 한 번만 나눈다(body가 다시 계산될 때마다 파싱하지 않도록).
private struct ToolFullSheet: View {
    let content: ToolSheetContent
    private let diffLines: [DiffLine]
    @Environment(\.dismiss) private var dismiss

    init(content: ToolSheetContent) {
        self.content = content
        if case .diff(_, let text, _) = content {
            diffLines = DiffLines.parse(text).lines
        } else {
            diffLines = []
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    switch content {
                    case .text(_, let text, _):
                        ScrollView(.horizontal) {
                            Text(text).font(.system(.footnote, design: .monospaced)).foregroundStyle(Theme.text)
                                .textSelection(.enabled).padding(16)
                        }
                    case .diff:
                        DiffLinesView(lines: diffLines, lazy: true).padding(16)
                    }
                    if truncated {
                        Text("일부만 저장됨")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 16)
                            .accessibilityIdentifier("tool.full.truncated")
                    }
                }
            }
            .background(Theme.bg)
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(label: "닫기") { dismiss() }
                ToolbarItem(placement: .primaryAction) { CopyButton(text: copyText, identifier: "tool.copy") }
            }
        }
    }

    private var truncated: Bool {
        switch content {
        case .text(_, _, let t), .diff(_, _, let t): t
        }
    }

    private var title: String {
        switch content {
        case .text(let t, _, _): t
        case .diff(let path, _, _): path ?? "변경 내역"
        }
    }

    private var copyText: String {
        switch content {
        case .text(_, let t, _), .diff(_, let t, _): t
        }
    }
}

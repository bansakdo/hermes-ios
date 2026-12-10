// 구현 목적: MarkdownBlock을 SwiftUI로 그린다(문단·제목·목록·인용·코드·표·구분선).
// 설계: 색은 Theme 토큰만 쓴다. AssistantMarkdown은 스트리밍 중 재파싱을 100ms에 한 번으로 줄이는 뷰 계층 래퍼다.
//       읽기 쉬운 답변(사용자 결정 2026-11-20, 시안 `바꾼 뒤 1`): 블록 사이 16pt, 목록 항목 사이 10pt, 줄 높이 약 1.6배,
//       굵게는 semibold, 출처 링크는 위첨자 번호 + 맨 밑 `출처` 칩. 코드 블록·표는 예전 줄 간격 그대로다.
import SwiftUI
import UIKit

struct MarkdownView: View {
    let blocks: [MarkdownBlock]
    /// 블록(문단·목록·코드…) 사이. 목록 항목 안의 블록은 목록 간격을 쓴다.
    var spacing: CGFloat = MarkdownStyle.blockSpacing

    var body: some View {
        VStack(alignment: .leading, spacing: spacing) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                MarkdownBlockView(block: block)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension EnvironmentValues {
    /// 마크다운 제목을 한 단계 작게 그린다(편지함 리포트 카드처럼 인용한 글 안에서).
    @Entry var markdownCompactHeadings = false
}

enum MarkdownStyle {
    static let blockSpacing: CGFloat = 16
    static let listItemSpacing: CGFloat = 10
    /// 문단의 굵게: Bold 대신 Semibold(본문 크기를 따라간다).
    static let paragraphStrong: Font = .body.weight(.semibold)

    /// 제목 글꼴. compact(편지함 리포트 카드 안)는 한 단계 작게: H1 title3 semibold, H2 headline, H3 이하 body semibold
    /// (본문보다 작아지지 않게).
    static func headingFont(level: Int, compact: Bool) -> Font {
        if compact {
            return level <= 1 ? .title3.weight(.semibold) : level == 2 ? .headline : .body.weight(.semibold)
        }
        return level <= 1 ? .title2.bold() : level == 2 ? .title3.bold() : .headline
    }

    /// 링크는 accent + 밑줄, 인라인 코드는 고정폭 + 칩 배경, 출처 번호는 accent 위첨자.
    /// strong: 굵게(`**`) 글에 줄 글꼴. nil이면 기본 굵게(제목·표).
    static func styled(_ text: AttributedString, strong: Font? = nil) -> AttributedString {
        var result = text
        let marks = text.runs.map { ($0.range, $0.link != nil, $0.inlinePresentationIntent ?? []) }
        for (range, isLink, intent) in marks {
            let isCode = intent.contains(.code)
            if let strong, intent.contains(.stronglyEmphasized), !isCode {
                result[range].inlinePresentationIntent = intent.subtracting(.stronglyEmphasized)
                result[range].font = intent.contains(.emphasized) ? strong.italic() : strong
                result[range].foregroundColor = Theme.strong
            }
            if isLink, result[range].link?.scheme == Citations.scheme {
                result[range].link = nil
                result[range].font = .caption2.weight(.semibold)
                result[range].baselineOffset = 6
                result[range].foregroundColor = Theme.accent
                continue
            }
            if isLink {
                if let url = result[range].link, AnswerContent.isOpenable(url) {
                    result[range].foregroundColor = Theme.accent
                    result[range].underlineStyle = .single
                } else {
                    result[range].link = nil // http(s)·mailto 밖의 스킴은 글자로만 보인다.
                }
            }
            if isCode {
                result[range].font = .system(.callout, design: .monospaced)
                result[range].backgroundColor = Theme.chip
            }
        }
        return result
    }
}

private struct MarkdownBlockView: View {
    let block: MarkdownBlock
    @Environment(\.markdownCompactHeadings) private var compactHeadings

    var body: some View {
        switch block {
        case .paragraph(let text):
            Text(MarkdownStyle.styled(text, strong: MarkdownStyle.paragraphStrong)).fixedSize(horizontal: false, vertical: true)
        case .heading(let level, let text):
            Text(MarkdownStyle.styled(text))
                .font(MarkdownStyle.headingFont(level: level, compact: compactHeadings))
                .foregroundStyle(Theme.strong)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        case .list(let ordered, let start, let items):
            VStack(alignment: .leading, spacing: MarkdownStyle.listItemSpacing) {
                ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(ordered ? "\(start + index)." : "•")
                            .foregroundStyle(Theme.muted)
                            .frame(minWidth: 18, alignment: .trailing)
                        MarkdownView(blocks: item, spacing: MarkdownStyle.listItemSpacing)
                    }
                }
            }
        case .quote(let inner):
            HStack(alignment: .top, spacing: 10) {
                Rectangle().fill(Theme.hairline).frame(width: 3)
                MarkdownView(blocks: inner).foregroundStyle(Theme.muted)
            }
            .fixedSize(horizontal: false, vertical: true)
        case .code(let language, let text):
            CodeBlockView(language: language, text: text)
        case .table(let header, let rows):
            TableBlockView(header: header, rows: rows)
        case .rule:
            Rectangle().fill(Theme.hairline).frame(height: 1).padding(.vertical, 4)
        }
    }
}

/// 복사 버튼(코드 블록·도구 카드 공용): `복사` → `복사됨`(1.5초), VoiceOver에도 `복사됨`을 알린다.
struct CopyButton: View {
    let text: String
    let identifier: String
    @State private var copied = false

    var body: some View {
        Button(copied ? "복사됨" : "복사") {
            UIPasteboard.general.string = text
            copied = true
            UIAccessibility.post(notification: .announcement, argument: "복사됨")
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                copied = false
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(Theme.accent)
        .frame(minWidth: 44, minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityIdentifier(identifier)
    }
}

private struct CodeBlockView: View {
    let language: String?
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(language ?? "")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                Spacer()
                CopyButton(text: text, identifier: "code.copy")
            }
            .padding(.leading, 12)
            .padding(.trailing, 4)
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(Theme.text)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
            }
        }
        .padding(.top, 4)
        .lineSpacing(0) // 답변 줄 간격(1.6배)은 코드에 주지 않는다.
        .background(Theme.chip, in: .rect(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

private struct TableBlockView: View {
    let header: [AttributedString]
    let rows: [[AttributedString]]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        cellView(cell, bold: true)
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { _, cell in
                            cellView(cell, bold: false)
                        }
                    }
                }
            }
            .overlay(Rectangle().strokeBorder(Theme.hairline, lineWidth: 1))
        }
        .lineSpacing(0) // 표는 예전 줄 간격 그대로.
    }

    private func cellView(_ text: AttributedString, bold: Bool) -> some View {
        Text(MarkdownStyle.styled(text))
            .font(bold ? .subheadline.bold() : .subheadline)
            .foregroundStyle(bold ? Theme.strong : Theme.text)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(minWidth: 64, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            // ShapeStyle 바탕(.background(Theme.chip))은 iOS 26에서 칸 모양을 둘레 모양에 맞춰 둥글게 깎을 수 있다(첫 머리 칸이 둥글게 보였음). 사각형을 직접 그린다.
            .background { Rectangle().fill(bold ? Theme.chip : Color.clear) }
            .overlay(Rectangle().strokeBorder(Theme.hairline, lineWidth: 0.5))
    }
}

/// 스트리밍 중 파싱 결과를 들고, 재파싱을 100ms에 한 번으로 줄인다(마지막 글은 항상 반영).
@MainActor @Observable
final class StreamingMarkdownModel {
    private(set) var content: AnswerContent?
    @ObservationIgnored private var throttle: ThrottledLatest?

    init() {
        throttle = ThrottledLatest(
            interval: 0.1,
            now: { ProcessInfo.processInfo.systemUptime },
            schedule: { delay, work in
                let task = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled else { return }
                    work()
                }
                return { task.cancel() }
            },
            apply: { [weak self] text in self?.content = AnswerContent(markdown: text) })
    }

    func submit(_ text: String) { throttle?.submit(text) }
    func flush(_ text: String) { throttle?.flush(text) }
    func cancel() { throttle?.cancel() }
}

/// 접근성 동작 하나(이름 + 할 일). 답변 본문 요소에 코드 복사·링크 열기와 함께 붙는다.
struct AnswerAction {
    let name: String
    let run: () -> Void
}

/// 답변 본문: 스트리밍 커서(▍)를 마지막 블록 끝에 붙이고, 출처가 있으면 맨 밑에 `출처` 칩을 둔다.
/// init은 파싱하지 않는다(부모 body가 다시 계산될 때마다 불리므로). 끝난 메시지는 캐시, 스트리밍은 모델이 들고 있다.
/// 접근성: 본문 전체가 하나의 정적 글 요소다(UI 테스트가 `message.assistant` label과 끝의 ▍를 본다). 코드 복사·링크 열기와
/// actions는 사용자 지정 동작으로 둔다. 출처 칩은 본문 요소 밖의 버튼이다.
struct AssistantMarkdown: View {
    let text: String
    let streaming: Bool
    var actions: [AnswerAction] = []
    /// 본문 요소의 접근성 식별자. 채팅 답변은 `message.assistant`(UI 테스트가 본다), 편지함 리포트 본문은 다른 이름을 쓴다.
    var identifier = "message.assistant"
    /// false면(접혀 가려진 리포트 본문) 출처 칩을 접근성에서 숨기고, 링크·코드 동작과 누르기를 막는다. 본문 글은 VoiceOver가 그대로 읽는다.
    var interactive = true
    @State private var model = StreamingMarkdownModel()
    @Environment(\.openURL) private var openURL
    /// 본문 줄 높이 약 1.6배(17pt 글 → 약 27pt 줄). 글자 크기 설정을 따라 커진다.
    @ScaledMetric(relativeTo: .body) private var lineSpacing: CGFloat = 7

    var body: some View {
        // 스트리밍 첫 프레임은 모델이 비어 있으므로 한 번 바로 파싱한다(곧 .task가 모델을 채운다).
        let content = streaming
            ? (model.content ?? AnswerContent(markdown: text))
            : MarkdownCache.content(text)
        VStack(alignment: .leading, spacing: MarkdownStyle.blockSpacing) {
            MarkdownView(blocks: streaming ? MarkdownBlocks.appendingCursor(content.blocks, cursor: Self.cursor) : content.blocks)
                .lineSpacing(lineSpacing)
                .accessibilityElement(children: .ignore)
                .accessibilityAddTraits(.isStaticText)
                .accessibilityLabel(streaming ? content.spoken + " ▍" : content.spoken)
                .accessibilityIdentifier(identifier)
                .accessibilityActions {
                    ForEach(Array((interactive ? content.codes : []).enumerated()), id: \.offset) { index, code in
                        Button(content.codes.count == 1 ? "코드 복사" : "코드 복사 \(index + 1)") {
                            UIPasteboard.general.string = code
                            UIAccessibility.post(notification: .announcement, argument: "복사됨")
                        }
                    }
                    ForEach(interactive ? content.links : [], id: \.self) { url in
                        Button("링크 열기: \(url.host ?? url.absoluteString)") { openURL(url) }
                    }
                    ForEach(Array(actions.enumerated()), id: \.offset) { _, action in
                        Button(action.name, action: action.run)
                    }
                }
            if !content.sources.isEmpty {
                // 막힌 동안에도 그려 둔다(배치가 같아야 접기 판정이 흔들리지 않는다). 접근성에서만 숨긴다.
                AnswerSourcesView(sources: content.sources)
                    .accessibilityHidden(!interactive)
            }
        }
        .allowsHitTesting(interactive)
        .task(id: streaming) {
            if streaming { model.flush(text) } else { model.cancel() }
        }
        .onChange(of: text) { if streaming { model.submit(text) } }
        .onDisappear { model.cancel() }
    }

    private static var cursor: AttributedString {
        var cursor = AttributedString(" ▍")
        cursor.foregroundColor = Theme.accent
        return cursor
    }
}

/// 답변 맨 밑 출처: `출처` 라벨과 번호 칩(누르면 링크를 연다). 칩은 줄을 넘겨 감싼다.
struct AnswerSourcesView: View {
    let sources: [CitationSource]
    @Environment(\.openURL) private var openURL
    /// 감싼 줄 사이. 누르는 영역은 위아래로 이 값의 절반씩만 넓혀 줄끼리 겹치지 않는다(칩 높이 약 24 + 10 = 약 34pt).
    static let rowSpacing: CGFloat = 10

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("출처")
                .font(.caption2)
                .tracking(0.7)
                .foregroundStyle(Theme.muted)
                .accessibilityAddTraits(.isHeader)
            FlowLayout(spacing: 6, lineSpacing: AnswerSourcesView.rowSpacing) {
                ForEach(sources, id: \.number) { source in
                    chip(source)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chip(_ source: CitationSource) -> some View {
        Button { openURL(source.url) } label: {
            // 칩 글은 .caption(12pt, 글자 크기 설정을 따름). 번호도 같은 크기로 accent 굵게.
            HStack(spacing: 5) {
                Text("\(source.number)")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Theme.accent)
                Text(source.label)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Theme.chip, in: Capsule())
            // 보이는 칩은 작게 두고, 누르는 영역만 위아래로 줄 간격의 절반씩 넓힌다(감싼 줄끼리 겹치지 않는다).
            .padding(.vertical, Self.rowSpacing / 2)
            .contentShape(Rectangle())
            .padding(.vertical, -Self.rowSpacing / 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("출처 \(source.number), \(source.label)")
        .accessibilityIdentifier("answer.source")
    }
}

/// 왼쪽부터 채우고 넘치면 다음 줄로 감싸는 배치. 한 줄보다 넓은 칸은 줄 너비로 줄여 말줄임이 되게 한다.
struct FlowLayout: Layout {
    /// 같은 줄 안 칸 사이.
    var spacing: CGFloat = 6
    /// 줄 사이.
    var lineSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        arrange(width: proposal.width ?? .infinity, subviews: subviews).size
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let frames = arrange(width: bounds.width, subviews: subviews).frames
        for (subview, frame) in zip(subviews, frames) {
            subview.place(at: CGPoint(x: bounds.minX + frame.minX, y: bounds.minY + frame.minY),
                          proposal: ProposedViewSize(frame.size))
        }
    }

    private func arrange(width: CGFloat, subviews: Subviews) -> (frames: [CGRect], size: CGSize) {
        var frames: [CGRect] = []
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, usedWidth: CGFloat = 0
        for subview in subviews {
            var size = subview.sizeThatFits(.unspecified)
            if size.width > width { size = subview.sizeThatFits(ProposedViewSize(width: width, height: nil)) }
            if x > 0 && x + size.width > width {
                x = 0
                y += rowHeight + lineSpacing
                rowHeight = 0
            }
            frames.append(CGRect(origin: CGPoint(x: x, y: y), size: size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            usedWidth = max(usedWidth, x - spacing)
        }
        return (frames, CGSize(width: usedWidth, height: y + rowHeight))
    }
}

/// 끝난 메시지의 파싱 결과를 다시 쓴다(스크롤로 행이 다시 만들어질 때마다 파싱하지 않도록).
private enum MarkdownCache {
    private final class Box { let content: AnswerContent; init(_ content: AnswerContent) { self.content = content } }
    nonisolated(unsafe) private static let cache: NSCache<NSString, Box> = {
        let cache = NSCache<NSString, Box>()
        cache.countLimit = 200
        return cache
    }()

    static func content(_ text: String) -> AnswerContent {
        let key = text as NSString
        if let hit = cache.object(forKey: key) { return hit.content }
        let content = AnswerContent(markdown: text)
        cache.setObject(Box(content), forKey: key)
        return content
    }
}

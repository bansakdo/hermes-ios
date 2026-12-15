// 구현 목적: 메시지 말풍선 길게 누르기 메뉴(복사·텍스트 선택·소리 내어 읽기·공유)의 항목 구성과, 일부만 골라 복사하는 텍스트 선택 시트.
// 항목 구성은 순수 함수(MessageMenu.items)라 단위 테스트가 본다. 메뉴는 말풍선의 SwiftUI .contextMenu로 붙는다(목록 셀이 호스팅하는
// SwiftUI 행 안에서도 뜬다: 답 말풍선의 기존 메뉴로 확인). 스트리밍 중·빈 글에는 메뉴가 없다(토큰마다 body가 다시 계산된다).
// 텍스트 선택 시트는 UITextView(편집 불가·선택 가능)로 그린다: SwiftUI Text의 textSelection은 iOS에서 글 전체 복사만 된다.
import SwiftUI
import UIKit

enum MessageMenuItem: Equatable {
    case copy
    case select
    case readAloud
    case share

    var title: String {
        switch self {
        case .copy: "복사"
        case .select: "텍스트 선택"
        case .readAloud: "소리 내어 읽기"
        case .share: "공유"
        }
    }

    var systemImage: String {
        switch self {
        case .copy: "doc.on.doc"
        case .select: "selection.pin.in.out"
        case .readAloud: "speaker.wave.2"
        case .share: "square.and.arrow.up"
        }
    }
}

enum MessageMenu {
    /// 말풍선 메뉴 항목. 답: 복사·텍스트 선택·소리 내어 읽기·공유, 질문: 복사·텍스트 선택·공유. 도구·시스템 줄과 스트리밍 중·빈 글은 없음.
    /// 소리 내어 읽기는 통화 중에도 항목은 두고 비활성으로 보인다(canReadAloud는 그리는 쪽이 본다).
    static func items(role: Role, streaming: Bool, content: String) -> [MessageMenuItem] {
        guard !streaming, !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return [] }
        switch role {
        case .assistant: return [.copy, .select, .readAloud, .share]
        case .user: return [.copy, .select, .share]
        default: return []
        }
    }

    static func items(for message: ChatMessage) -> [MessageMenuItem] {
        items(role: message.role, streaming: message.status == .streaming, content: message.content)
    }

    /// VoiceOver 동작 이름(메뉴 대신 동작 목록으로 쓴다). 공유는 시스템 시트라 동작에서 뺀다.
    static func accessibilityItems(for message: ChatMessage, canReadAloud: Bool) -> [MessageMenuItem] {
        items(for: message).filter { $0 != .share && ($0 != .readAloud || canReadAloud) }
    }
}

/// 말풍선 .contextMenu 안의 버튼들.
struct MessageMenuButtons: View {
    let message: ChatMessage
    var canReadAloud = true
    let onCopy: () -> Void
    let onSelect: () -> Void
    var onRead: () -> Void = {}

    var body: some View {
        ForEach(MessageMenu.items(for: message), id: \.title) { item in
            switch item {
            case .copy: Button(item.title, systemImage: item.systemImage, action: onCopy)
            case .select: Button(item.title, systemImage: item.systemImage, action: onSelect)
            case .readAloud:
                Button(item.title, systemImage: item.systemImage, action: onRead)
                    .disabled(!canReadAloud)
                    .accessibilityHint(canReadAloud ? "" : VoiceCallController.audioLockedHint)
            case .share:
                // 공유 글은 메뉴가 열릴 때만 만든다(답은 마크다운 기호를 뺀 글).
                ShareLink(item: SharedMessage(text: message.content, markdown: message.role == .assistant),
                          preview: SharePreview(message.role == .assistant ? "답변" : "메시지")) {
                    Label(item.title, systemImage: item.systemImage)
                }
            }
        }
    }
}

/// 공유할 때에만 마크다운 기호를 뺀 글로 바꾼다(메뉴를 만들 때마다 파싱하지 않도록).
struct SharedMessage: Transferable, Sendable {
    let text: String
    let markdown: Bool
    static var transferRepresentation: some TransferRepresentation {
        ProxyRepresentation<SharedMessage, String>(exporting: { $0.markdown ? MarkdownPlain.spoken($0.text) : $0.text })
    }
}

/// 텍스트 선택 시트에 보일 글. 답은 마크다운을 읽기 좋은 서식 글로(제목 굵게, 목록 `•`·번호, 코드 고정폭), 질문은 그대로.
enum MessageSelectionText {
    struct Fonts {
        var body: UIFont = .preferredFont(forTextStyle: .body)
        var code: UIFont = .monospacedSystemFont(ofSize: UIFont.preferredFont(forTextStyle: .callout).pointSize, weight: .regular)
    }

    static func attributed(_ message: ChatMessage, fonts: Fonts = Fonts(), color: UIColor = .label) -> NSAttributedString {
        message.role == .assistant
            ? attributed(markdown: message.content, fonts: fonts, color: color)
            : NSAttributedString(string: message.content, attributes: [.font: fonts.body, .foregroundColor: color])
    }

    static func attributed(markdown: String, fonts: Fonts = Fonts(), color: UIColor = .label) -> NSAttributedString {
        let out = NSMutableAttributedString()
        // 답 화면과 같이 출처 묶음을 번호 링크(hermes-cite)로 바꾼 뒤 파싱한다(번호는 inline에서 ` [1]`로 쓴다).
        let blocks = AnswerContent(markdown: markdown).blocks
        for (index, block) in blocks.enumerated() {
            if index > 0 { out.append(NSAttributedString(string: "\n\n", attributes: [.font: fonts.body])) }
            append(block, indent: "", to: out, fonts: fonts, color: color)
        }
        // 답 본문처럼 줄 사이를 조금 띄운다.
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = 4
        out.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: out.length))
        return out
    }

    private static func append(_ block: MarkdownBlock, indent: String, to out: NSMutableAttributedString, fonts: Fonts, color: UIColor) {
        func plain(_ s: String, font: UIFont = fonts.body) {
            out.append(NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color]))
        }
        switch block {
        case .paragraph(let text):
            out.append(inline(text, base: fonts.body, fonts: fonts, color: color))
        case .heading(_, let text):
            out.append(inline(text, base: bold(fonts.body), fonts: fonts, color: color))
        case .list(let ordered, let start, let items):
            for (i, item) in items.enumerated() {
                if i > 0 { plain("\n") }
                plain(indent + (ordered ? "\(start + i). " : "• "))
                for (j, child) in item.enumerated() {
                    // 안쪽 목록은 줄마다 제 들여쓰기·기호를 쓰므로 줄만 바꾼다. 그 밖의 이어지는 블록은 글머리 너비만큼 민다.
                    if j > 0 {
                        if case .list = child { plain("\n") } else { plain("\n" + indent + "   ") }
                    }
                    append(child, indent: indent + "   ", to: out, fonts: fonts, color: color)
                }
            }
        case .quote(let inner):
            for (i, child) in inner.enumerated() {
                if i > 0 { plain("\n") }
                plain("│ ")
                append(child, indent: indent, to: out, fonts: fonts, color: color)
            }
        case .code(_, let text):
            plain(text, font: fonts.code)
        case .table(let header, let rows):
            let lines = ([header] + rows).map { $0.map { String($0.characters) }.joined(separator: "\t") }
            plain(lines.joined(separator: "\n"))
        case .rule:
            plain("―――")
        }
    }

    /// 굵게·기울임·코드·링크만 옮긴다. 출처 번호(위첨자)는 앞 낱말에 붙지 않게 ` [1]`로 쓴다.
    private static func inline(_ text: AttributedString, base: UIFont, fonts: Fonts, color: UIColor) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if run.link?.scheme == Citations.scheme {
                out.append(NSAttributedString(string: " [\(piece)]", attributes: [.font: base, .foregroundColor: color]))
                continue
            }
            var font = base
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.code) { font = fonts.code }
            if intent.contains(.stronglyEmphasized) { font = bold(font) }
            if intent.contains(.emphasized) { font = italic(font) }
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
            if let link = run.link, AnswerContent.isOpenable(link) { attributes[.link] = link }
            out.append(NSAttributedString(string: piece, attributes: attributes))
        }
        return out
    }

    private static func bold(_ font: UIFont) -> UIFont { styled(font, .traitBold) }
    private static func italic(_ font: UIFont) -> UIFont { styled(font, .traitItalic) }
    private static func styled(_ font: UIFont, _ trait: UIFontDescriptor.SymbolicTraits) -> UIFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait)) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
}

/// 메시지 글 일부를 골라 복사하는 시트. 위쪽 막대는 ✕ 닫기만.
/// 서식 글은 시트가 열릴 때 한 번만 만든다(body가 다시 계산될 때마다 마크다운을 파싱하지 않게).
struct MessageTextSheet: View {
    let message: ChatMessage
    @Environment(\.dismiss) private var dismiss
    @State private var text: NSAttributedString?

    /// 글이 바뀌었는지 보는 값(전체 글 비교 대신).
    private var key: String { "\(message.id)|\(message.updatedAt)|\(message.content.utf16.count)" }

    var body: some View {
        NavigationStack {
            SelectableTextView(key: key, text: text ?? NSAttributedString())
                .task(id: key) { text = MessageSelectionText.attributed(message, color: Theme.dynamicUIColor(.text)) }
                .accessibilityIdentifier("message.selectableText")
                .background(Theme.bg)
                .navigationTitle("텍스트 선택")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { CancelToolbarItem(label: "닫기", identifier: "message.selectClose") { dismiss() } }
        }
    }
}

/// 편집 불가·선택 가능한 UITextView. 길게 누르거나 두 번 눌러 고른 뒤 손잡이로 범위를 넓히고, 링크는 눌러 연다.
private struct SelectableTextView: UIViewRepresentable {
    /// 글이 바뀌었는지 보는 값. 같으면 attributedText를 다시 넣지 않는다(선택이 풀리지 않게, 큰 글 비교 비용 없이).
    let key: String
    let text: NSAttributedString

    final class Coordinator { var key: String? }
    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = PlainCopyTextView()
        view.isEditable = false
        view.isSelectable = true
        view.backgroundColor = .clear
        view.adjustsFontForContentSizeCategory = true
        view.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        view.alwaysBounceVertical = true
        view.linkTextAttributes = [.foregroundColor: Theme.dynamicUIColor(.accent), .underlineStyle: NSUnderlineStyle.single.rawValue]
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        // 서식 글이 준비되기 전(시트 첫 프레임)에는 넣지 않는다. 메뉴는 빈 글에 없으므로 준비된 글은 비어 있지 않다.
        guard text.length > 0, context.coordinator.key != key else { return }
        view.attributedText = text
        context.coordinator.key = key
    }
}

/// 고른 글을 평문으로만 복사하는 UITextView. 기본 복사는 RTF(다크 모드 글자색·글꼴)까지 넣어, 다른 앱에 붙이면 색이 따라간다.
final class PlainCopyTextView: UITextView {
    override func copy(_ sender: Any?) {
        guard let range = Range(selectedRange, in: text), !range.isEmpty else { return }
        UIPasteboard.general.string = String(text[range])
    }
}

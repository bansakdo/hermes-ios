// 구현 목적: 편지함 리포트로 시작한 대화(`이어서 대화`)의 첫 시스템 메시지(`📥 제목\n\n본문`)를 가운데 회색 알림 대신
//           왼쪽 정렬 리포트 카드로 보인다. 짧은 시스템 알림(`답변 중단됨` 등)은 예전 모양 그대로다.
//           제목 줄은 카드에 두지 않는다(대화 제목이 이미 보인다, 사용자 결정 2026-11-20). 카드 안 마크다운 제목은 한 단계 작다.
// 설계: 제목·본문 나누기와 접기 판정은 화면 없이 검증하는 순수 함수다. 본문은 채팅 답변과 같은 AssistantMarkdown으로 그린다.
//       카드는 인용한 원문이라 앱의 기본 카드(themeCard: surface 바탕 + surfaceBorder 1pt)를 쓴다. 질문 말풍선(accent 바탕·테두리)과도,
//       흐린 도구 줄과도 다르게 보인다.
import SwiftUI

/// 편지함 리포트 시스템 메시지의 제목과 본문.
struct InboxReport: Equatable {
    let title: String
    /// 빈 줄 뒤 마크다운 본문. 없으면 빈 문자열.
    let body: String

    /// 플러그인이 붙이는 머리(U+1F4E5 + 공백).
    static let prefix = "📥 "

    /// `📥 제목\n\n본문`을 나눈다. 머리가 없으면 리포트가 아니다(nil).
    static func parse(_ content: String) -> InboxReport? {
        guard content.hasPrefix(prefix) else { return nil }
        let rest = content.dropFirst(prefix.count)
        guard let newline = rest.firstIndex(where: \.isNewline) else {
            return InboxReport(title: rest.trimmingCharacters(in: .whitespaces), body: "")
        }
        let title = rest[..<newline].trimmingCharacters(in: .whitespaces)
        // 앞쪽은 빈 줄만 뺀다(들여쓴 코드로 시작하는 본문의 첫 줄 들여쓰기를 지키려고). 뒤쪽은 공백·줄바꿈을 뺀다.
        let body = String(rest[newline...].drop(while: \.isNewline))
            .replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression)
        return InboxReport(title: title, body: body)
    }

    /// 카드 머리의 VoiceOver 라벨.
    var spokenHeader: String { title.isEmpty ? Self.sourceLabel : "\(Self.sourceLabel), \(title)" }

    static let sourceLabel = "편지함에서 가져옴"
}

/// 시스템 메시지를 어떤 모양으로 그릴지.
enum SystemMessageStyle: Equatable {
    /// 가운데 작은 회색 알림. stop이면 멈춤 아이콘을 붙인다.
    case notice(stop: Bool)
    /// 왼쪽 정렬 리포트 카드.
    case report(InboxReport)

    /// 시스템 메시지가 아니면 nil.
    static func of(_ message: ChatMessage) -> SystemMessageStyle? {
        guard message.role == .system else { return nil }
        if let report = InboxReport.parse(message.content) { return .report(report) }
        return .notice(stop: message.isStopLine)
    }
}

/// 긴 리포트 접기 판정: 접힌 높이보다 한 줄 넘게 길 때만 접는다(한 줄 가리려고 버튼을 두지 않는다).
enum ReportCollapse {
    static let collapsedLines: CGFloat = 8

    static func isLong(contentHeight: CGFloat, collapsedHeight: CGFloat, lineHeight: CGFloat) -> Bool {
        contentHeight > collapsedHeight + lineHeight
    }

    /// 본문을 접힌 높이로 자를지. 아직 재지 않았으면(nil) 잘라 둔다: 행이 다시 만들어질 때 한 프레임 전체 높이로 튀지 않게.
    /// 짧은 리포트는 잘라도 접힌 높이보다 낮으므로 보이는 모습이 같다.
    static func isClipped(expanded: Bool, measuredHeight: CGFloat?, collapsedHeight: CGFloat, lineHeight: CGFloat) -> Bool {
        guard !expanded else { return false }
        guard let measuredHeight else { return true }
        return isLong(contentHeight: measuredHeight, collapsedHeight: collapsedHeight, lineHeight: lineHeight)
    }

    /// `펼치기`/`접기`를 보일지. 펼친 카드는 재기 전에도 `접기`를 보인다(긴 리포트만 펼칠 수 있다).
    static func showsToggle(expanded: Bool, measuredHeight: CGFloat?, collapsedHeight: CGFloat, lineHeight: CGFloat) -> Bool {
        if expanded { return true }
        guard let measuredHeight else { return false }
        return isLong(contentHeight: measuredHeight, collapsedHeight: collapsedHeight, lineHeight: lineHeight)
    }
}

/// 펼침 상태는 ChatView가 메시지 id로 들고 있다(LazyVStack이 행을 다시 만들어도 유지된다).
struct InboxReportCard: View {
    let report: InboxReport
    let expanded: Bool
    let onToggle: () -> Void
    /// 잰 본문 높이. 재기 전에는 nil(잘라 둔다).
    @State private var measuredHeight: CGFloat?
    /// 답변 본문 한 줄 높이(17pt 글 + 줄 간격 7 ≈ 29pt). 글자 크기 설정을 따라 커진다.
    @ScaledMetric(relativeTo: .body) private var lineHeight: CGFloat = 29
    private static let fadeHeight: CGFloat = 56

    private var collapsedHeight: CGFloat { lineHeight * ReportCollapse.collapsedLines }
    private var clipped: Bool {
        ReportCollapse.isClipped(expanded: expanded, measuredHeight: measuredHeight, collapsedHeight: collapsedHeight, lineHeight: lineHeight)
    }
    private var showsToggle: Bool {
        ReportCollapse.showsToggle(expanded: expanded, measuredHeight: measuredHeight, collapsedHeight: collapsedHeight, lineHeight: lineHeight)
    }
    /// 흐림은 길다고 잰 뒤 접혀 있을 때만(재기 전 한 프레임에는 짧은 리포트에도 흐림이 생기지 않게).
    private var fades: Bool { clipped && showsToggle }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            if !report.body.isEmpty {
                reportBody
                if showsToggle { toggle }
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 14)
        .padding(.bottom, showsToggle ? 4 : 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("message.report")
    }

    /// 제목은 대화 내비게이션 제목에 이미 보이므로 카드에는 라벨 줄만 둔다(VoiceOver는 제목까지 읽는다).
    private var header: some View {
        Label(InboxReport.sourceLabel, systemImage: "tray.and.arrow.down")
            .font(.caption)
            .foregroundStyle(Theme.muted)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(report.spokenHeader)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("report.header")
    }

    private var reportBody: some View {
        // 잘려 있는 동안은 가려진 출처 칩·링크에 VoiceOver·스위치 제어·누르기가 닿지 않게 한다(본문 글은 그대로 읽는다).
        AssistantMarkdown(text: report.body, streaming: false, identifier: "report.body", interactive: !clipped)
            .foregroundStyle(Theme.text)
            .environment(\.markdownCompactHeadings, true)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { measuredHeight = $0 }
            .frame(maxHeight: clipped ? collapsedHeight : nil, alignment: .top)
            .clipped()
            .mask(alignment: .top) {
                VStack(spacing: 0) {
                    Color.black
                    LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                        .frame(height: fades ? Self.fadeHeight : 0)
                }
            }
    }

    private var toggle: some View {
        Button {
            withAnimation(.snappy) { onToggle() }
        } label: {
            HStack(spacing: 4) {
                Text(expanded ? "접기" : "펼치기")
                Image(systemName: expanded ? "chevron.up" : "chevron.down").imageScale(.small)
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.accent)
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "접기" : "펼치기")
        .accessibilityIdentifier("report.toggle")
    }
}

// 구현 목적: 도구 활동 줄의 뷰. 답변 중에는 지금 하는 일을 알약 한 줄(깜빡이는 점 + `config.yaml 읽는 중`, 도구 사이 `생각 중`)로,
// 끝나면 `도구 N개 · 실패 M` 요약 줄로 보인다. 줄을 누르면 도구 목록(아이콘·이름·세부·시간)이 펼쳐지고, 목록 한 줄을 누르면
// 그 자리에서 예전 도구 카드(입력·결과·변경 내역, 터미널 메뉴)가 열린다. 펼침은 ChatRowMemory에 남는다(셀을 다시 써도).
// 문구·묶기는 ToolActivity(순수 함수). 색은 Theme 토큰만: 실패는 warn, 빨강은 쓰지 않는다.
import SwiftUI
import UIKit

/// 깜빡이는 점과 한 줄 글의 알약(도는 중 도구 줄·입력 중 `생각 중` 칸이 같이 쓴다). Reduce Motion이면 점이 멈춰 있다.
struct ToolActivityPill: View {
    let text: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .subheadline) private var dot: CGFloat = 8

    var body: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(Theme.accent)
                .frame(width: dot, height: dot)
                .modifier(PulseOpacity(active: !reduceMotion))
                .accessibilityHidden(true)
            Text(text)
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
                .truncationMode(.tail)
                .contentTransition(.opacity)
                .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: text)
        }
        .padding(.leading, 10)
        .padding(.trailing, 12)
        .padding(.vertical, 7)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
    }
}

/// 0.35 ↔ 1 불투명도를 1.2초마다 오간다(시안 pulse).
private struct PulseOpacity: ViewModifier {
    let active: Bool

    func body(content: Content) -> some View {
        if active {
            content.phaseAnimator([0.35, 1.0]) { view, phase in
                view.opacity(phase)
            } animation: { _ in .easeInOut(duration: 0.6) }
        } else {
            content
        }
    }
}

/// 입력 중 칸: 도구 줄이 없을 때(첫 도구 전·중간 답 뒤) 같은 알약으로 `생각 중`.
struct ThinkingLine: View {
    var body: some View {
        ToolActivityPill(text: ToolActivity.thinking)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ToolActivity.thinking)
    }
}

/// 잇단 도구 묶음 한 칸: 도는 중 알약 또는 요약 줄, 펼치면 도구 목록.
struct ToolRunView: View {
    let run: ToolRun
    /// 묶음 안에서 강조할 메시지(검색 이동).
    var highlightedId: String?
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var localExpanded = false

    private var key: String { ChatRowMemory.runKey(run.id) }
    private var expanded: Bool { memory?.isExpanded(key) ?? localExpanded }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: toggle) { header }
                .buttonStyle(.plain)
                .accessibilityLabel(ToolActivity.accessibilityLabel(run))
                .accessibilityHint(run.messages.isEmpty ? "" : ToolActivity.accessibilityHint(expanded: expanded))
                .accessibilityIdentifier(run.live ? "tool.activity" : "tool.summary")
            if expanded && !run.messages.isEmpty { ToolRunList(run: run, highlightedId: highlightedId) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: run.live ? ToolActivity.livePhrase(run) : nil) { _, phrase in
            if let phrase { LivePhraseAnnouncer.shared.announce(phrase) }
        }
    }

    @ViewBuilder
    private var header: some View {
        if run.live {
            ToolActivityPill(text: ToolActivity.livePhrase(run))
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        } else {
            ToolSummaryLine(parts: ToolActivity.summaryParts(run), expanded: expanded)
        }
    }

    private func toggle() {
        guard !run.messages.isEmpty else { return }  // 첫 도구 전(`생각 중`)에는 펼칠 것이 없다
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) {
            if let memory { memory.toggle(key) } else { localExpanded.toggle() }
        }
    }
}

/// 끝난 도구 묶음의 요약 줄: 상자 없이 흐린 한 줄(턴 묶음 줄과 같은 모양). `실패 M`만 warn, 나머지는 muted.
struct ToolSummaryLine: View {
    let parts: [TurnActivitySummary.Part]
    let expanded: Bool

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.footnote)
                .foregroundStyle(Theme.muted.opacity(0.7))
                .accessibilityHidden(true)
            TurnActivitySummary.styled(parts)
                .font(.footnote)
                .lineLimit(1)
            Image(systemName: expanded ? "chevron.up" : "chevron.down")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.muted.opacity(0.7))
                .accessibilityHidden(true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 4)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }
}

/// 펼친 도구 목록. boxed면 자기 상자(surface, 모서리 14)에 담는다(턴 묶음 안에서는 이미 상자 안이라 뺀다).
struct ToolRunList: View {
    let run: ToolRun
    var highlightedId: String?
    var boxed = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(run.messages.enumerated()), id: \.element.id) { index, message in
                if index > 0 { Rectangle().fill(Theme.hairline).frame(height: 1).accessibilityHidden(true) }
                ToolRunRow(message: message, live: run.live, highlighted: message.id == highlightedId)
            }
        }
        .background(boxed ? Theme.surface : .clear, in: .rect(cornerRadius: 14, style: .continuous))
        .overlay {
            if boxed { RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1) }
        }
        .clipShape(.rect(cornerRadius: boxed ? 14 : 0, style: .continuous))
    }
}

/// 목록 한 줄: 아이콘 · 이름 세부(한 줄) · 시간. 누르면 그 자리가 도구 카드로 바뀌고, 카드 머리를 누르면 다시 한 줄로.
/// 카드와 같은 펼침 키(ChatRowMemory.toolKey)를 쓴다. 옛 도구 줄(message.tool 없음)은 누를 수 없는 글 줄.
private struct ToolRunRow: View {
    let message: ChatMessage
    /// 도는 중 묶음의 줄인가(끝난 묶음에 `running`으로 남은 도구는 `중단`).
    var live = false
    var highlighted = false
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content
            .background(highlighted ? Theme.accent.opacity(0.15) : .clear)
    }

    @ViewBuilder
    private var content: some View {
        if let call = message.tool {
            let key = ChatRowMemory.toolKey(message.id)
            if memory == nil || memory?.isExpanded(key) == true {
                ToolCallCard(call: call, memoryKey: key)
                    .padding(6)
            } else {
                Button { toggle(key) } label: { compact(call) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(ToolCallPresentation.accessibilityLabel(call, diffSummary: diffSummary(call)))
                    .accessibilityValue("접힘")
                    .accessibilityIdentifier("message.tool")
                    .contextMenu { ToolTerminalMenu(call: call, result: ToolCallPresentation.resultText(call)) }
            }
        } else {
            legacy
        }
    }

    private func toggle(_ key: String) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.15)) { memory?.toggle(key) }
    }

    /// 카드 머리와 같은 접근성 이름(변경 내역 요약 포함): 눌러 카드로 바뀌어도 같은 줄로 읽힌다.
    private func diffSummary(_ call: ToolCall) -> String? {
        guard let diff = call.diff, !diff.isEmpty else { return nil }
        return DiffLines.summaryText(DiffLines.parse(diff))
    }

    private func compact(_ call: ToolCall) -> some View {
        let status = ToolActivity.rowStatus(call, live: live)
        let detail = ToolCallPresentation.detail(call).flatMap(ToolActivity.oneLine)
        let tone = status.isFailure ? Theme.warn : Theme.strong
        return HStack(spacing: 10) {
            Image(systemName: status.isFailure ? "exclamationmark.triangle" : ToolCallPresentation.icon(for: call.name))
                .font(.footnote)
                .foregroundStyle(status.isFailure ? Theme.warn : Theme.muted)
                .frame(width: 20)
            Text("\(Text(ToolCallPresentation.displayName(call.name)).foregroundStyle(tone))\(Text(detail.map { "  " + $0 } ?? "").foregroundStyle(status.isFailure ? Theme.warn : Theme.muted))")
                .font(.subheadline)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 8)
            Text(status.text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(status.isFailure ? Theme.warn : Theme.muted)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Theme.muted.opacity(0.7))
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private var legacy: some View {
        HStack(spacing: 10) {
            Image(systemName: "wrench.and.screwdriver")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .frame(width: 20)
                .accessibilityHidden(true)
            Text(message.content)
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("🔧 \(message.content)")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("message.tool")
    }
}

/// 도는 중 문구가 바뀌면 VoiceOver로 알린다(AnnouncementThrottle: 3초에 한 번까지). 화면 전체에 하나.
@MainActor
final class LivePhraseAnnouncer {
    static let shared = LivePhraseAnnouncer()
    private var throttle = AnnouncementThrottle()

    func announce(_ phrase: String) {
        guard UIAccessibility.isVoiceOverRunning, throttle.shouldAnnounce(at: Date()) else { return }
        UIAccessibility.post(notification: .announcement, argument: phrase)
    }
}

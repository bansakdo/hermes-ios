// 구현 목적: 입력창 안 C의 아래 줄. `+` · (모델·프로필 칩 등 leading) · 빈칸 · 오른쪽 원들(상태에 따라 바뀜).
// 채팅 입력창(기존 대화·새 대화)이 쓴다. 오른쪽 원들의 순서 판정은 순수 함수로 둔다.
import SwiftUI

/// 오른쪽 원 하나. stop의 prominent는 보내기 자리를 차지하는지(채움색)다.
enum ComposerButton: Hashable {
    case mic, recording, send, voiceCall
    case stop(prominent: Bool)
}

enum ComposerTrailing {
    /// 보내기 자리를 보내기로 쓸 내용이 있는지: 공백뿐이 아닌 글이나 첨부가 하나라도 있으면.
    /// preparingCount(아직 준비 중인 첨부)는 버튼 판단에만 넘긴다: 준비되는 동안 통화 버튼이 그 자리에 나오지 않게.
    static func hasContent(draft: String, attachmentCount: Int, preparingCount: Int = 0) -> Bool {
        !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || attachmentCount + preparingCount > 0
    }

    /// 받아쓰기 원(대기 중이면 마이크, 녹음 중이면 파형)은 늘 있어서, 글이 있어도 받아쓰기를 끄고 다시 켤 수 있다.
    /// 맨 오른쪽 자리: 글·첨부가 있으면 보내기, 비었고 답변 중이면 답변 멈추기,
    /// 비었고 음성 통화가 켜져 있고 대화의 프로필을 쓸 수 있으면 음성 통화(녹음 중에는 숨긴다), 아니면 비운다.
    /// 답변 중에 글이 있으면 답변 멈추기는 받아쓰기 원 왼쪽으로 비킨다.
    static func buttons(hasContent: Bool, isRecording: Bool, answering: Bool,
                        profileAvailable: Bool = true,
                        voiceCall: Bool = FeatureFlags.voiceCall) -> [ComposerButton] {
        let dictation: ComposerButton = isRecording ? .recording : .mic
        if hasContent { return (answering ? [.stop(prominent: false)] : []) + [dictation, .send] }
        if answering { return [dictation, .stop(prominent: true)] }
        if voiceCall, profileAvailable, !isRecording { return [dictation, .voiceCall] }
        return [dictation]
    }
}

/// 36pt 원 버튼(눌림 영역은 44pt). 아이콘은 SF Symbol이나 직접 그린 모양.
struct ComposerCircleButton<Icon: View>: View {
    let icon: Icon
    let fill: Color
    let foreground: Color
    let label: String
    let identifier: String
    var enabled = true
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            icon
                .foregroundStyle(foreground)
                .frame(width: 36, height: 36)
                .background(fill, in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.4)
        .accessibilityLabel(label)
        .accessibilityIdentifier(identifier)
    }
}

extension ComposerCircleButton where Icon == ComposerSymbol {
    init(systemName: String, iconSize: CGFloat = 16, fill: Color, foreground: Color, label: String,
         identifier: String, enabled: Bool = true, action: @escaping () -> Void) {
        self.init(icon: ComposerSymbol(systemName: systemName, size: iconSize), fill: fill, foreground: foreground,
                  label: label, identifier: identifier, enabled: enabled, action: action)
    }
}

struct ComposerSymbol: View {
    let systemName: String
    let size: CGFloat
    var body: some View { Image(systemName: systemName).font(.system(size: size, weight: .semibold)) }
}

/// 음성 통화 아이콘: 높낮이가 다른 막대 6개 파형(시안의 24pt 격자 값). SF Symbol `waveform`은 막대가 많고 좌우가 대칭이라 쓰지 않는다.
struct CallWaveShape: Shape {
    /// 막대 높이(아이콘 높이 대비). 가운데가 아닌 세 번째가 가장 높고 양 끝이 낮다.
    static let heights: [CGFloat] = [0.18, 0.42, 0.76, 0.34, 0.59, 0.22]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        let count = CGFloat(Self.heights.count)
        let barWidth = rect.width * 2.2 / 24
        let step = (rect.width - barWidth) / (count - 1)
        for (i, h) in Self.heights.enumerated() {
            let height = max(barWidth, rect.height * h)
            let bar = CGRect(x: rect.minX + CGFloat(i) * step, y: rect.midY - height / 2, width: barWidth, height: height)
            path.addRoundedRect(in: bar, cornerSize: CGSize(width: barWidth / 2, height: barWidth / 2))
        }
        return path
    }
}

struct ComposerToolbar<Leading: View, Chip: View>: View {
    let buttons: [ComposerButton]
    var canSend = true
    var canStop = true
    var sendIdentifier = "composer.send"
    var micIdentifier = "composer.mic"
    let onSend: () -> Void
    var onStop: () -> Void = {}
    let onMic: () -> Void
    /// 받아쓰기를 쓸 수 있는지. 음성 통화 중에는 꺼진다(같은 오디오 세션을 바꿔 통화가 깨진다).
    var micEnabled = true
    /// 음성 통화 버튼을 눌렀을 때. 화면이 통화를 시작한다.
    let onStartCall: () -> Void
    /// 왼쪽 묶음이 줄어들 수 있는지(모델 칩: 모델 이름 가운데를 `…`로 줄인다). 줄어들지 않는 칩(프로필)은 자르지 않는다.
    var compressLeading = false
    @ViewBuilder let leading: () -> Leading
    /// 왼쪽 묶음 뒤에 따로 놓는 칩(새 대화의 모델 칩). 줄이 모자라면 윗줄(왼쪽 묶음 옆)이나 아랫줄(오른쪽 원들 왼쪽) 중
    /// 다 들어가는 쪽, 둘 다 모자라면 더 넓은 쪽에 놓고 그 너비로 줄인다. 왼쪽 묶음(프로필 칩)은 자르지 않는다.
    @ViewBuilder let chip: () -> Chip

    var body: some View {
        // 한 줄에 다 들어가지 않으면(좁은 화면·큰 글씨) 먼저 모델 칩을 줄여 보고, 그래도 안 되면 오른쪽 원들을 아랫줄로 내린다.
        ComposerBarLayout(compressLeading: compressLeading) {
            HStack(spacing: 4) { leading() }
            chip()
            HStack(spacing: 0) {
                ForEach(buttons, id: \.self) { view(for: $0) }
            }
        }
    }

    @ViewBuilder private func view(for button: ComposerButton) -> some View {
        switch button {
        case .mic:
            ComposerCircleButton(systemName: "mic.fill", fill: Theme.chip, foreground: Theme.text,
                                 label: "받아쓰기", identifier: micIdentifier, enabled: micEnabled, action: onMic)
                .accessibilityHint(micEnabled ? "" : VoiceCallController.audioLockedHint)
        case .recording:
            ComposerCircleButton(systemName: "waveform", fill: Theme.accent, foreground: Theme.onPrimary,
                                 label: "받아쓰기 중지", identifier: micIdentifier, action: onMic)
        case .send:
            // 보내기는 강조색(라이트 청록·다크 보라). 글자색은 받아쓰기 중 원과 같은 onPrimary(다크에서 흰색은 대비가 모자란다).
            ComposerCircleButton(systemName: "arrow.up", fill: Theme.accent, foreground: Theme.onPrimary,
                                 label: "보내기", identifier: sendIdentifier, enabled: canSend, action: onSend)
        case .voiceCall:
            // 통화는 강조색 없는 무채색 원(strong 바탕, bg 아이콘).
            ComposerCircleButton(icon: CallWaveShape().frame(width: 18, height: 18), fill: Theme.strong, foreground: Theme.bg,
                                 label: "음성 통화", identifier: "composer.voiceCall", action: onStartCall)
        case .stop(let prominent):
            ComposerCircleButton(systemName: "stop.fill", iconSize: 14,
                                 fill: prominent ? Theme.primary : Theme.chip,
                                 foreground: prominent ? Theme.onPrimary : Theme.text,
                                 label: "답변 멈추기", identifier: "composer.stop", enabled: canStop, action: onStop)
        }
    }
}

/// 입력창 아래 줄의 배치. 왼쪽 묶음(`+`·칩)과 오른쪽 원들이 본래 너비로 한 줄에 들어가면 한 줄(사이 최소 8pt).
/// 줄어들 수 있는 왼쪽 묶음(모델 칩)은 남는 너비로 줄여도 한 줄 높이를 지키면 한 줄. 아니면 왼쪽 묶음을 윗줄 전체 폭에,
/// 오른쪽 원들을 아랫줄 오른쪽에 둔다. 화면이 한 벌이라 칩·첨부 버튼 상태가 유지된다.
/// 하위 뷰가 셋이면 가운데는 따로 놓는 칩(새 대화의 모델 칩)이다: chipArrangement를 따른다.
struct ComposerBarLayout: Layout {
    static let gap: CGFloat = 8
    /// 왼쪽 묶음과 따로 놓는 칩 사이(왼쪽 묶음 안 간격과 같다).
    static let chipGap: CGFloat = 4
    var compressLeading = false

    enum Arrangement: Equatable {
        /// 한 줄. 왼쪽 묶음에 줄 너비.
        case oneRow(leadingWidth: CGFloat)
        case twoRows
    }

    /// 따로 놓는 칩의 자리와 너비.
    enum ChipArrangement: Equatable {
        /// 모두 한 줄.
        case oneRow(chipWidth: CGFloat)
        /// 윗줄: 왼쪽 묶음 · 칩, 아랫줄: 오른쪽 원들.
        case chipOnTop(chipWidth: CGFloat)
        /// 윗줄: 왼쪽 묶음, 아랫줄: 칩 · 오른쪽 원들.
        case chipBelow(chipWidth: CGFloat)
        /// 세 줄: 왼쪽 묶음, 칩 혼자, 오른쪽 원들(두 줄 어디에도 칩의 최소 너비가 남지 않을 때: 좁은 화면·큰 글씨).
        case chipAlone(chipWidth: CGFloat)
    }

    /// 한 줄에 들어가는지(순수 판정).
    static func fitsOneRow(leading: CGFloat, trailing: CGFloat, width: CGFloat) -> Bool {
        leading + gap + trailing <= width
    }

    /// 배치 판정(순수). squeezed는 왼쪽 묶음에 남는 너비를 줬을 때의 크기(줄어들지 않는 묶음이면 nil).
    static func arrangement(leading: CGSize, squeezed: CGSize?, trailing: CGFloat, width: CGFloat) -> Arrangement {
        if fitsOneRow(leading: leading.width, trailing: trailing, width: width) { return .oneRow(leadingWidth: leading.width) }
        let available = width - gap - trailing
        if let squeezed, squeezed.width <= available + 0.5, squeezed.height <= leading.height + 0.5 {
            return .oneRow(leadingWidth: available)
        }
        return .twoRows
    }

    /// 따로 놓는 칩의 배치(순수). 모두 본래 너비로 한 줄 → 칩을 왼쪽 묶음 옆(윗줄)에 본래 너비로 → 칩을 오른쪽 원들 왼쪽(아랫줄)에
    /// 본래 너비로 → 둘 다 모자라면 더 넓은 줄에 그 줄 너비만큼(칩이 모델 이름 가운데를 `…`로 줄인다). 왼쪽 묶음은 늘 제 너비다.
    /// 더 넓은 줄도 칩의 최소 너비(minimumChip: 줄일 수 있는 데까지 줄인 너비)보다 좁으면 칩을 혼자 한 줄에 둔다(원들과 겹치지 않게).
    static func chipArrangement(leading: CGFloat, chip: CGFloat, minimumChip: CGFloat, trailing: CGFloat,
                                width: CGFloat) -> ChipArrangement {
        if fitsOneRow(leading: leading + chipGap + chip, trailing: trailing, width: width) { return .oneRow(chipWidth: chip) }
        let top = width - leading - chipGap
        let below = width - gap - trailing
        if chip <= top { return .chipOnTop(chipWidth: chip) }
        if chip <= below { return .chipBelow(chipWidth: chip) }
        let minimum = min(chip, minimumChip)
        if max(top, below) < minimum { return .chipAlone(chipWidth: min(chip, max(0, width))) }
        return top >= below ? .chipOnTop(chipWidth: top) : .chipBelow(chipWidth: below)
    }

    private func arrangement(_ subviews: Subviews, width: CGFloat) -> (Arrangement, CGSize, CGSize) {
        let lead = subviews[0].sizeThatFits(.unspecified)
        let trail = subviews[1].sizeThatFits(.unspecified)
        let available = max(0, width - Self.gap - trail.width)
        let squeezed = compressLeading ? subviews[0].sizeThatFits(ProposedViewSize(width: available, height: nil)) : nil
        return (Self.arrangement(leading: lead, squeezed: squeezed, trailing: trail.width, width: width), lead, trail)
    }

    /// 칩이 있는 배치의 크기들: 왼쪽 묶음(줄 너비를 넘으면 그 너비로 접은 크기), 칩(받은 너비에서), 오른쪽 원들, 두 줄의 높이.
    private struct ChipPlan {
        let arrangement: ChipArrangement
        let lead: CGSize
        let chip: CGSize
        let trail: CGSize
        var height: CGFloat {
            switch arrangement {
            case .oneRow: max(lead.height, chip.height, trail.height)
            case .chipOnTop: max(lead.height, chip.height) + trail.height
            case .chipBelow: lead.height + max(chip.height, trail.height)
            case .chipAlone: lead.height + chip.height + trail.height
            }
        }
    }

    private func chipPlan(_ subviews: Subviews, width: CGFloat) -> ChipPlan {
        let natural = subviews[0].sizeThatFits(.unspecified)
        let lead = natural.width <= width ? natural : subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        let chip = subviews[1].sizeThatFits(.unspecified)
        let trail = subviews[2].sizeThatFits(.unspecified)
        let minimumChip = subviews[1].sizeThatFits(ProposedViewSize(width: 0, height: nil)).width
        let arrangement = Self.chipArrangement(leading: lead.width, chip: chip.width, minimumChip: minimumChip,
                                               trailing: trail.width, width: width)
        let chipWidth: CGFloat
        switch arrangement {
        case .oneRow(let w), .chipOnTop(let w), .chipBelow(let w), .chipAlone(let w): chipWidth = w
        }
        let shown = chipWidth < chip.width ? subviews[1].sizeThatFits(ProposedViewSize(width: chipWidth, height: nil)) : chip
        return ChipPlan(arrangement: arrangement, lead: lead, chip: CGSize(width: min(shown.width, chipWidth), height: shown.height),
                        trail: trail)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        if subviews.count == 3 {
            let natural = subviews.map { $0.sizeThatFits(.unspecified).width }
            let width = proposal.width ?? (natural[0] + Self.chipGap + natural[1] + Self.gap + natural[2])
            return CGSize(width: width, height: chipPlan(subviews, width: width).height)
        }
        guard subviews.count == 2 else { return .zero }
        let lead = subviews[0].sizeThatFits(.unspecified)
        let trail = subviews[1].sizeThatFits(.unspecified)
        let width = proposal.width ?? (lead.width + Self.gap + trail.width)
        switch arrangement(subviews, width: width).0 {
        case .oneRow:
            return CGSize(width: width, height: max(lead.height, trail.height))
        case .twoRows:
            let wrapped = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
            return CGSize(width: width, height: wrapped.height + trail.height)
        }
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        if subviews.count == 3 {
            placeWithChip(in: bounds, subviews: subviews)
            return
        }
        guard subviews.count == 2 else { return }
        let (arrangement, lead, trail) = arrangement(subviews, width: bounds.width)
        switch arrangement {
        case .oneRow(let leadingWidth):
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading,
                              proposal: ProposedViewSize(width: leadingWidth, height: lead.height))
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing,
                              proposal: ProposedViewSize(width: trail.width, height: trail.height))
        case .twoRows:
            let wrapped = subviews[0].sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading,
                              proposal: ProposedViewSize(width: bounds.width, height: wrapped.height))
            subviews[1].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing,
                              proposal: ProposedViewSize(width: trail.width, height: trail.height))
        }
    }

    private func placeWithChip(in bounds: CGRect, subviews: Subviews) {
        let plan = chipPlan(subviews, width: bounds.width)
        let lead = ProposedViewSize(plan.lead), chip = ProposedViewSize(plan.chip), trail = ProposedViewSize(plan.trail)
        let chipX = bounds.minX + plan.lead.width + Self.chipGap
        switch plan.arrangement {
        case .oneRow:
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.midY), anchor: .leading, proposal: lead)
            subviews[1].place(at: CGPoint(x: chipX, y: bounds.midY), anchor: .leading, proposal: chip)
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.midY), anchor: .trailing, proposal: trail)
        case .chipOnTop:
            let top = bounds.minY + max(plan.lead.height, plan.chip.height) / 2
            subviews[0].place(at: CGPoint(x: bounds.minX, y: top), anchor: .leading, proposal: lead)
            subviews[1].place(at: CGPoint(x: chipX, y: top), anchor: .leading, proposal: chip)
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: trail)
        case .chipBelow:
            let below = bounds.minY + plan.lead.height + max(plan.chip.height, plan.trail.height) / 2
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: lead)
            subviews[1].place(at: CGPoint(x: bounds.minX, y: below), anchor: .leading, proposal: chip)
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: below), anchor: .trailing, proposal: trail)
        case .chipAlone:
            subviews[0].place(at: CGPoint(x: bounds.minX, y: bounds.minY), anchor: .topLeading, proposal: lead)
            subviews[1].place(at: CGPoint(x: bounds.minX, y: bounds.minY + plan.lead.height), anchor: .topLeading, proposal: chip)
            subviews[2].place(at: CGPoint(x: bounds.maxX, y: bounds.maxY), anchor: .bottomTrailing, proposal: trail)
        }
    }
}

/// 글 칸이 자라는 높이 상한. 보이는 영역(내비게이션 바 아래 ~ 키보드·하단 안전 영역 위)의 60%까지, 넘으면 안에서 스크롤한다.
enum ComposerGrowth {
    static let fraction: CGFloat = 0.6
    static let minLines = 6

    /// `available`: 화면 안 채팅 영역 높이(측정값, 이미 키보드·안전 영역을 뺀 값이면 insets는 0).
    static func maxTextHeight(available: CGFloat, keyboardInset: CGFloat = 0, safeBottomInset: CGFloat = 0) -> CGFloat {
        max(0, (available - max(keyboardInset, safeBottomInset)) * fraction)
    }

    /// 상한 높이에 들어가는 줄 수. 예전 6줄보다 줄지 않는다.
    static func maxLines(maxTextHeight: CGFloat, lineHeight: CGFloat) -> Int {
        guard lineHeight > 0 else { return minLines }
        return max(minLines, Int((maxTextHeight / lineHeight).rounded(.down)))
    }
}

/// 외부 키보드의 Return 키(사용자 요청 2026-11-25): Enter는 보내기, Shift+Enter는 줄바꿈.
/// 화면 키보드의 Return은 키 이벤트로 오지 않아 지금처럼 줄바꿈이다.
enum ComposerReturnKey: Equatable {
    case send, newline, ignore

    /// 보낼 게 없을 때의 Enter는 줄바꿈도 하지 않는다(빈 줄이 생기지 않게).
    static func action(shift: Bool, canSend: Bool) -> ComposerReturnKey {
        if shift { return .newline }
        return canSend ? .send : .ignore
    }
}

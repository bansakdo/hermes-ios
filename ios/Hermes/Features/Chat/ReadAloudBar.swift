// 구현 목적: 입력창 위에 뜨는 읽기 막대(시안 7). 읽는 중 표시, 일시정지/다시, 정지, 속도 칩.
import SwiftUI

struct ReadAloudBar: View {
    let reader: SpeechReader

    private var paused: Bool {
        if case .paused = reader.state { return true }
        return false
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "speaker.wave.2.fill")
                .foregroundStyle(Theme.accent)
                .padding(.leading, 12)
                .accessibilityHidden(true)
            Text(paused ? "일시정지" : "읽는 중")
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.strong)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button { reader.cycleRate() } label: {
                Text(Self.rateLabel(reader.rate))
                    .font(.footnote.weight(.semibold).monospacedDigit())
                    .foregroundStyle(Theme.strong)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("속도 \(Self.rateLabel(reader.rate))")
            .accessibilityIdentifier("readAloud.rate")
            Button { paused ? reader.resume() : reader.pause() } label: {
                Image(systemName: paused ? "play.fill" : "pause.fill")
                    .foregroundStyle(Theme.strong)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel(paused ? "다시" : "일시정지")
            .accessibilityIdentifier("readAloud.pause")
            Button { reader.stop() } label: {
                Image(systemName: "stop.fill")
                    .foregroundStyle(Theme.strong)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("정지")
            .accessibilityIdentifier("readAloud.stop")
        }
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.surfaceBorder, lineWidth: 1))
        .padding(.bottom, 6)
        .accessibilityIdentifier("readAloud.bar")
    }

    /// 0.8× · 1.0× · 1.25× · 1.5×
    static func rateLabel(_ rate: Double) -> String {
        let text = rate == 1.25 ? "1.25" : String(format: "%.1f", rate)
        return text + "×"
    }
}

// 구현 목적: 통화 화면의 막대 파형. 가운데 선을 기준으로 위(무채색)는 Hermes 목소리, 아래(강조색)는 내 목소리 크기를 따른다.
// 확인 중에는 막대가 낮게 눕고 빛이 왼쪽에서 오른쪽으로 훑는다. 동작 줄이기면 움직이지 않는 막대와 옅기로만 상태를 보인다.
// 디자인 패턴: 막대 높이·빛 세기는 순수 함수(테스트 대상)이고, 뷰는 엔진 크기 값이 바뀔 때 그 샘플 간격만큼 선형으로 따라간다.
import SwiftUI

struct CallWaveform: View {
    let phase: VoiceCallPhase
    /// 0...1, 아래 막대(내 목소리).
    let micLevel: Double
    /// 0...1, 위 막대(Hermes 목소리).
    let speakLevel: Double
    /// 엔진이 크기를 내는 간격. 막대는 이 시간 동안 새 높이로 미끄러진다.
    let sampleInterval: TimeInterval
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let barCount = 11
    static let barWidth: CGFloat = 6
    static let barGap: CGFloat = 9
    static let height: CGFloat = 130
    /// 위·아래 막대 사이(가운데 선) 간격.
    static let centerGap: CGFloat = 4
    static let minBar: CGFloat = 4
    static var maxBar: CGFloat { (height - centerGap) / 2 }
    /// 동작 줄이기에서 말하는 쪽 막대의 고정 높이.
    static let staticBar: CGFloat = 18
    /// 확인 중 빛이 한 번 훑는 시간.
    static let sweepPeriod: TimeInterval = 1.6

    var body: some View {
        Group {
            if phase == .thinking || phase == .sending {
                if reduceMotion {
                    bars(up: Self.flat, down: Self.flat, upOpacity: Self.flatOpacity, downOpacity: Self.flatOpacity, thinking: true)
                } else {
                    TimelineView(.animation) { context in
                        let t = context.date.timeIntervalSinceReferenceDate
                        let glow = (0..<Self.barCount).map { Self.sweepIntensity(bar: $0, time: t) }
                        let heights = glow.map { Self.minBar + 6 * CGFloat($0) }
                        let opacity = glow.map { 0.35 + 0.65 * $0 }
                        bars(up: heights, down: heights, upOpacity: opacity, downOpacity: opacity, thinking: true)
                    }
                }
            } else if reduceMotion {
                let (up, down) = Self.staticHeights(phase: phase, micLevel: micLevel)
                let dim = phase == .idle || phase == .ended
                let opacity = Array(repeating: dim ? Self.flatOpacity.first ?? 0.5 : 1, count: Self.barCount)
                bars(up: up, down: down, upOpacity: opacity, downOpacity: opacity, thinking: false)
            } else {
                let t = Date().timeIntervalSinceReferenceDate
                let full = Array(repeating: 1.0, count: Self.barCount)
                bars(up: Self.heights(level: speakLevel, time: t, seed: 0), down: Self.heights(level: micLevel, time: t, seed: 1),
                     upOpacity: full, downOpacity: full, thinking: false)
                    .animation(.linear(duration: sampleInterval), value: micLevel)
                    .animation(.linear(duration: sampleInterval), value: speakLevel)
            }
        }
        .frame(height: Self.height)
        .frame(maxWidth: .infinity)
        .accessibilityElement()
        .accessibilityLabel(phase.accessibilityText)
        .accessibilityAddTraits(.updatesFrequently)
        .accessibilityIdentifier("call.waveform")
    }

    private func bars(up: [CGFloat], down: [CGFloat], upOpacity: [Double], downOpacity: [Double], thinking: Bool) -> some View {
        HStack(spacing: Self.barGap) {
            ForEach(0..<Self.barCount, id: \.self) { k in
                VStack(spacing: Self.centerGap) {
                    Capsule()
                        .fill(thinking ? Theme.muted : Theme.strong)
                        .frame(width: Self.barWidth, height: up[k])
                        .opacity(upOpacity[k])
                        .frame(height: Self.maxBar, alignment: .bottom)
                    Capsule()
                        .fill(thinking ? Theme.muted : Theme.accent)
                        .frame(width: Self.barWidth, height: down[k])
                        .opacity(downOpacity[k])
                        .frame(height: Self.maxBar, alignment: .top)
                }
            }
        }
    }

    // MARK: 순수 계산

    private static let flat = Array(repeating: minBar, count: barCount)
    /// 동작 줄이기의 확인 중: 막대는 그대로 눕고 옅기만 바뀐다.
    static let flatOpacity = Array(repeating: 0.5, count: barCount)

    /// 가운데가 높고 양 끝이 낮은 모양(가운데 1, 끝 약 0.35).
    static func envelope(_ bar: Int) -> Double {
        1 - 0.13 * Double(abs(bar - barCount / 2))
    }

    /// 크기(0...1)를 막대 높이로. 막대마다 다른 속도로 조금씩 흔들어 한 덩어리로 오르내리지 않게 한다.
    /// seed는 위·아래를 서로 다르게 흔든다. 크기 0이면 모두 최소 높이.
    static func heights(level: Double, time: TimeInterval, seed: Int) -> [CGFloat] {
        let level = min(max(level.isFinite ? level : 0, 0), 1)
        return (0..<barCount).map { k in
            let speed = 5.0 + Double((k * 7 + seed * 3) % 5)
            let wobble = 0.7 + 0.3 * sin(time * speed + Double(k) * 1.7 + Double(seed) * 0.9)
            return minBar + (maxBar - minBar) * CGFloat(level * envelope(k) * wobble)
        }
    }

    /// 확인 중 빛의 세기(0...1): 한 주기 동안 빛이 왼쪽 밖에서 오른쪽 밖으로 지나간다. 빛 가까운 막대일수록 세다.
    static func sweepIntensity(bar: Int, time: TimeInterval) -> Double {
        let progress = time.truncatingRemainder(dividingBy: sweepPeriod) / sweepPeriod
        let position = progress * Double(barCount + 3) - 1.5
        return max(0, 1 - abs(Double(bar) - position) / 1.5)
    }

    /// 동작 줄이기: 말하는 쪽만 고정 높이(듣는 중은 아래, 말하는 중은 위, 동시에 말하면 둘 다), 나머지는 최소.
    static func staticHeights(phase: VoiceCallPhase, micLevel: Double) -> (up: [CGFloat], down: [CGFloat]) {
        let raised = Array(repeating: staticBar, count: barCount)
        switch phase {
        case .listening: return (flat, raised)
        case .speaking: return (raised, micLevel > 0.05 ? raised : flat)
        case .idle, .sending, .thinking, .ended: return (flat, flat)
        }
    }
}

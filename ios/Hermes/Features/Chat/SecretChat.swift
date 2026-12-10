// 구현 목적: 시크릿 대화의 화면 조각(마스크 아이콘, 새 대화 화면의 `시크릿` 전환 단추, 화면 위 점선 안내, 나간 뒤 화면 아래 알림).
// 설계: 시안 2026-12-08(Main·SecretChat·AfterLeave). 색은 Theme 토큰만 쓰고 빨강은 쓰지 않는다. 떠남 감지·삭제는
// AppNavigation(secretScreen)과 ChatStore(purgeSecret)가 맡고, 여기는 보이는 것만 둔다.
import SwiftUI

/// 시크릿 마스크 아이콘(모자 + 안경). 시안의 24pt 선 그림을 그대로 옮겼다(SF Symbols에 맞는 기호가 없다).
struct SecretMaskIcon: View {
    var size: CGFloat = 20
    /// 안경 사이 다리(새 대화 단추에만 있다).
    var bridge = true

    var body: some View {
        Canvas { context, canvas in
            let s = canvas.width / 24
            var path = Path()
            // 챙: M3 10 c3 -1 6 -1.5 9 -1.5 S18 9 21 10
            path.move(to: CGPoint(x: 3 * s, y: 10 * s))
            path.addCurve(to: CGPoint(x: 12 * s, y: 8.5 * s), control1: CGPoint(x: 6 * s, y: 9 * s), control2: CGPoint(x: 9 * s, y: 8.5 * s))
            path.addCurve(to: CGPoint(x: 21 * s, y: 10 * s), control1: CGPoint(x: 15 * s, y: 8.5 * s), control2: CGPoint(x: 18 * s, y: 9 * s))
            // 모자 몸통: M5 9.5 l1.5 -4 h11 L19 9.5
            path.move(to: CGPoint(x: 5 * s, y: 9.5 * s))
            path.addLine(to: CGPoint(x: 6.5 * s, y: 5.5 * s))
            path.addLine(to: CGPoint(x: 17.5 * s, y: 5.5 * s))
            path.addLine(to: CGPoint(x: 19 * s, y: 9.5 * s))
            // 안경 두 알(반지름 2.6)과 다리.
            for x in [8.0, 16.0] {
                path.addEllipse(in: CGRect(x: (x - 2.6) * s, y: (15.5 - 2.6) * s, width: 5.2 * s, height: 5.2 * s))
            }
            if bridge {
                path.move(to: CGPoint(x: 10.6 * s, y: 15.5 * s))
                path.addLine(to: CGPoint(x: 13.4 * s, y: 15.5 * s))
            }
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 1.8 * s, lineCap: .round, lineJoin: .round))
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 새 대화 화면 위쪽 막대 오른쪽의 `시크릿` 전환(첫 메시지 전까지만). 켜지면 반전색 알약으로 켜진 것을 보인다.
struct SecretToggleButton: View {
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            // 아이콘만 둔다(이름은 접근성 라벨이 말한다). 켜지면 반전 원으로 상태를 보인다.
            SecretMaskIcon(size: 20)
                .frame(width: 36, height: 36)
                .foregroundStyle(isOn ? Theme.inverseGlyph : Theme.strong)
                .background { if isOn { Circle().fill(Theme.inverseFill) } }
                .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isOn ? "일반 대화로 전환" : "시크릿 대화로 전환")
        .accessibilityIdentifier("chat.secretToggle")
    }
}

/// 시크릿 대화 제목 자리: 마스크 + `시크릿 대화`, 아래 줄 `시크릿 프로필`.
struct SecretChatTitle: View {
    var body: some View {
        VStack(spacing: 1) {
            HStack(spacing: 6) {
                SecretMaskIcon(size: 18, bridge: false)
                Text("시크릿 대화").font(.headline)
            }
            .foregroundStyle(Theme.strong)
            Text("시크릿 프로필")
                .font(.caption)
                .foregroundStyle(Theme.muted)
        }
        .lineLimit(1)
        .frame(minHeight: 44)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.secretTitle")
    }
}

/// 시크릿 대화 화면 위의 점선 안내.
struct SecretChatNoticeBar: View {
    static let text = "기록·기억에 남지 않음. 대화를 나가면 서버와 이 기기에서 모두 삭제."

    var body: some View {
        Text(Self.text)
            .font(.footnote)
            .foregroundStyle(Theme.text)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Theme.secretRule, style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
            .padding(.horizontal, 16)
            .padding(.top, 4)
            .padding(.bottom, 6)
            .accessibilityIdentifier("chat.secretNotice")
    }
}

/// 시크릿 새 대화의 빈 화면(최근 대화 대신).
struct SecretChatEmptyState: View {
    var body: some View {
        VStack(spacing: 10) {
            SecretMaskIcon(size: 44, bridge: false)
                .foregroundStyle(Theme.muted)
            Text("시크릿 대화")
                .font(.title3.weight(.semibold))
                .foregroundStyle(Theme.strong)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat.secretEmpty")
    }
}

/// 시크릿 대화를 나간 뒤 화면 아래 알림(`시크릿 대화 삭제됨`). 어느 탭에서든 탭 막대 위에 3초 보인다.
struct SecretNoticeToast: ViewModifier {
    let store: ChatStore
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content.overlay(alignment: .bottom) {
            if let notice = store.secretNotice {
                HStack(spacing: 10) {
                    Image(systemName: notice == .deleted ? "checkmark" : "exclamationmark.triangle")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(notice == .deleted ? Theme.strong : Theme.warn)
                        .accessibilityHidden(true)
                    Text(notice.text)
                        .font(.subheadline)
                        .foregroundStyle(Theme.strong)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(Theme.toast, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 16)
                .padding(.bottom, 64)
                .frame(maxWidth: 520)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("secretToast")
                .task(id: notice) {
                    UIAccessibility.post(notification: .announcement, argument: notice.text)
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    store.clearSecretNotice()
                }
            }
        }
        .animation(.easeInOut(duration: 0.25), value: store.secretNotice)
    }
}

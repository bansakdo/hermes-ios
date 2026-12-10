// 구현 목적: 프로필 저장 알림 한 줄(시안 6). 저장됨·꺼짐·켜짐은 accent, 충돌·실패는 warn. 충돌에는 `다시 불러오기`가 붙는다.
import SwiftUI

struct ProfileNoticeBanner: View {
    let notice: ProfileNotice
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: isSaved ? "checkmark" : "exclamationmark.triangle")
                .font(.system(size: 15, weight: .bold))
            Text(notice.text)
                .font(.system(size: 14, weight: .semibold))
                .accessibilityIdentifier("profile.notice")
            Spacer(minLength: 8)
            if notice == .conflict {
                Button("다시 불러오기", action: onReload)
                    .font(.system(size: 14, weight: .semibold))
                    .frame(minHeight: 44)
                    .accessibilityIdentifier("profile.notice.reload")
            }
        }
        .foregroundStyle(isSaved ? Theme.accent : Theme.warn)
        .padding(.horizontal, 14)
        .frame(minHeight: 44)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background((isSaved ? Theme.accent : Theme.warn).opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .accessibilityElement(children: .contain)
    }

    private var isSaved: Bool { notice.isSuccess }
}

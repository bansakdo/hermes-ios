// 구현 목적: 프로필 아이콘 하나를 그리는 공용 뷰(채팅 목록·홈 진행 중·검색·대화 제목·프로필 고르기 시트·설정 프로필 목록과 상세·
// 아이콘 편집 미리보기).
// 표시 우선순위(D8): 사진 → 이모지+배경색 → 이름 앞 2글자. 기본 프로필에 아이콘이 없으면 회색 말풍선(D9).
// 색: 사용자가 고른 배경색만 Theme 밖의 색이고, 그 위 글자는 대비가 큰 흰색/검은색 중 하나다. 나머지는 Theme 토큰.
import SwiftUI
import UIKit

/// 아이콘에 무엇을 그릴지. 사진이면 받기 전·실패했을 때 fallback을 그린다.
indirect enum ProfileAvatarContent: Equatable {
    case photo(name: String, etag: String, fallback: ProfileAvatarContent)
    case emoji(String, background: String?)
    case initials(String, background: String?)
    case defaultBubble

    /// name: 대화의 프로필(nil = 기본). summary: 목록에서 찾은 항목(지워진 프로필이면 nil).
    static func make(name: String?, summary: ProfileSummary?) -> ProfileAvatarContent {
        let isDefault = name == nil || name == "default" || summary?.isDefault == true
        let icon = summary?.icon
        let color = icon?.color.flatMap { ProfileAvatarColor.rgb($0) == nil ? nil : $0 }
        let base: ProfileAvatarContent
        if let emoji = icon?.emoji, !emoji.isEmpty {
            base = .emoji(emoji, background: color)
        } else if isDefault, color == nil {
            base = .defaultBubble
        } else {
            let title = summary.map(ProfilePresentation.title) ?? (isDefault ? "기본" : name ?? "")
            base = .initials(initials(title), background: color)
        }
        if let etag = icon?.avatarEtag, !etag.isEmpty, let profileName = summary?.name {
            return .photo(name: profileName, etag: etag, fallback: base)
        }
        return base
    }

    /// 이름 앞 2글자(공백 제외). 영문은 대문자로.
    static func initials(_ title: String) -> String {
        let letters = title.filter { !$0.isWhitespace }.prefix(2)
        return letters.isEmpty ? "?" : String(letters).uppercased()
    }
}

/// `#RRGGBB` 배경색과 그 위 글자색(흰/검은색 중 대비가 큰 쪽).
enum ProfileAvatarColor {
    static func rgb(_ hex: String) -> (r: Double, g: Double, b: Double)? {
        guard hex.count == 7, hex.hasPrefix("#"), let value = UInt32(hex.dropFirst(), radix: 16) else { return nil }
        return (Double((value >> 16) & 255) / 255, Double((value >> 8) & 255) / 255, Double(value & 255) / 255)
    }

    /// WCAG 상대 휘도로 흰 글자와 검은 글자의 대비를 비교한다.
    static func prefersWhiteText(_ hex: String) -> Bool {
        guard let (r, g, b) = rgb(hex) else { return false }
        func linear(_ c: Double) -> Double { c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
        let whiteContrast = 1.05 / (luminance + 0.05)
        let blackContrast = (luminance + 0.05) / 0.05
        return whiteContrast >= blackContrast
    }

    static func color(_ hex: String) -> Color? {
        rgb(hex).map { Color(red: $0.r, green: $0.g, blue: $0.b) }
    }
}

struct ProfileAvatarView: View {
    @Environment(ChatStore.self) private var store
    /// 대화의 프로필 이름(nil = 기본).
    let name: String?
    var size: CGFloat = 28
    /// 프로필 목록·상세처럼 항목을 이미 들고 있으면 그 값을 그린다(ChatStore 목록보다 새 값일 수 있다).
    private let given: ProfileSummary?
    /// 받아 온 사진과 그 etag. 다른 etag의 사진은 그리지 않는다(바뀐 사진 자리에 옛 사진이 남지 않게).
    @State private var photo: (etag: String, image: UIImage)?

    init(name: String?, size: CGFloat = 28) {
        self.name = name
        self.size = size
        given = nil
    }

    init(profile: ProfileSummary, size: CGFloat = 28) {
        name = profile.name
        self.size = size
        given = profile
    }

    private var summary: ProfileSummary? { given ?? store.profile(named: name) }
    private var content: ProfileAvatarContent { .make(name: name, summary: summary) }

    var body: some View {
        let content = content
        ProfileAvatarFace(content: content, size: size, image: image(for: content))
            .task(id: content) {
                guard case let .photo(name, etag, _) = content else { photo = nil; return }
                if let image = await store.avatars.image(name: name, etag: etag) { photo = (etag, image) }
            }
    }

    private func image(for content: ProfileAvatarContent) -> UIImage? {
        guard case let .photo(name, etag, _) = content else { return nil }
        if let photo, photo.etag == etag { return photo.image }
        return store.avatars.cached(name: name, etag: etag)
    }
}

/// 아이콘 그리기만 한다(서버 호출 없음). 사진 내용이면 image가 있을 때 그것을, 없으면 fallback을 그린다.
/// 아이콘 편집 시트의 미리보기도 이 뷰로 고른 사진·이모지·색을 그대로 그린다.
struct ProfileAvatarFace: View {
    let content: ProfileAvatarContent
    var size: CGFloat = 28
    var image: UIImage?

    var body: some View {
        ZStack {
            switch content {
            case let .photo(_, _, fallback):
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    plain(fallback)
                }
            default:
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    plain(content)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func plain(_ content: ProfileAvatarContent) -> some View {
        switch content {
        case let .emoji(emoji, background):
            fill(background)
            Text(emoji).font(.system(size: size * 0.56))
        case let .initials(text, background):
            fill(background)
            Text(text)
                .font(.system(size: size * (text.count > 1 ? 0.36 : 0.44), weight: .bold))
                .minimumScaleFactor(0.5)
                .lineLimit(1)
                .padding(.horizontal, size * 0.08)
                .foregroundStyle(textColor(on: background))
        case .defaultBubble, .photo:
            Theme.chip
            Image(systemName: "bubble.left.fill")
                .font(.system(size: size * 0.46))
                .foregroundStyle(Theme.muted)
        }
    }

    @ViewBuilder
    private func fill(_ hex: String?) -> some View {
        if let hex, let color = ProfileAvatarColor.color(hex) { color } else { Theme.chip }
    }

    private func textColor(on hex: String?) -> Color {
        guard let hex, ProfileAvatarColor.rgb(hex) != nil else { return Theme.strong }
        return ProfileAvatarColor.prefersWhiteText(hex) ? .white : .black
    }
}

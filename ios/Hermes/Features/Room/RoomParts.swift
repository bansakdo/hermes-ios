// 구현 목적: 단체방 화면들이 같이 쓰는 작은 조각(참여자 아이콘, 겹친 아이콘, `대장` 표, 내 글 말풍선, 큰 첫 문장).
import SwiftUI

extension RoomPresentation.Tone {
    var color: Color {
        switch self {
        case .accent: Theme.accent
        case .warn: Theme.warn
        case .muted: Theme.muted
        case .text: Theme.text
        }
    }
}

/// 참여자 아이콘: 프로필이 있으면 그 아이콘, 없으면(밖에서 온 참여자) 이름 앞 2글자.
struct RoomMemberAvatar: View {
    let member: RoomMember?
    var size: CGFloat = 34

    var body: some View {
        if let profile = member?.profile {
            ProfileAvatarView(name: profile, size: size)
        } else {
            ProfileAvatarFace(content: .initials(ProfileAvatarContent.initials(member?.name ?? ""), background: nil), size: size)
        }
    }
}

/// 목록 행 아이콘: 앞 두 참여자를 대각선으로 겹친 둥근 네모 둘. 1:1 대화의 하나짜리 아이콘과 갈린다.
struct RoomAvatarPair: View {
    let members: [RoomMember]
    var size: CGFloat = 40

    var body: some View {
        let tile = size * 0.68
        ZStack {
            RoomMemberAvatar(member: members.first, size: tile)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            RoomMemberAvatar(member: members.dropFirst().first, size: tile)
                .padding(2)
                .background(Theme.bg, in: RoundedRectangle(cornerRadius: tile * 0.28 + 2, style: .continuous))
                .offset(x: 2, y: 2)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// 한 줄로 겹친 작은 아이콘들(제목 아래, 접힌 토론 줄).
struct RoomAvatarStack: View {
    let members: [RoomMember]
    var size: CGFloat = 22
    /// 아이콘 사이 틈을 메우는 바탕색.
    var ring: Color = Theme.surface

    var body: some View {
        HStack(spacing: -size * 0.28) {
            ForEach(members) { member in
                RoomMemberAvatar(member: member, size: size)
                    .padding(1.5)
                    .background(ring, in: RoundedRectangle(cornerRadius: size * 0.28 + 1.5, style: .continuous))
            }
        }
        .accessibilityHidden(true)
    }
}

/// `대장` 표.
struct RoomLeadBadge: View {
    var body: some View {
        Text("대장")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Theme.chip, in: Capsule())
    }
}

/// 이름과 `대장` 표. 줄이 모자라면 이름부터 줄인다.
struct RoomMemberName: View {
    let member: RoomMember?
    let isLead: Bool
    var font: Font = .subheadline.weight(.semibold)

    var body: some View {
        HStack(spacing: 6) {
            Text(member?.name ?? "나간 참여자").font(font).foregroundStyle(Theme.strong).lineLimit(1)
            if isLead { RoomLeadBadge().fixedSize() }
        }
    }
}

/// 내가 쓴 글(질문·답). 채팅의 질문 말풍선과 같은 바탕이다.
struct RoomUserBubble: View {
    let text: String

    var body: some View {
        Text(text)
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .background(Theme.questionFill, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous).strokeBorder(Theme.questionBorder, lineWidth: 1))
            .contextMenu { RoomCopyButton(text: text) }
            .padding(.leading, 48)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .accessibilityIdentifier("room.userText")
    }
}

struct RoomCopyButton: View {
    let text: String
    var body: some View {
        Button("복사", systemImage: "doc.on.doc") { UIPasteboard.general.string = text }
    }
}

/// 에이전트 글: 첫 문장은 크게, 나머지는 채팅과 같은 마크다운. 글은 고치지 않는다. byline은 둘 사이에 선다(질문한 멤버).
struct RoomStatement<Byline: View>: View {
    let text: String
    var titleFont: Font = .title2.weight(.bold)
    @ViewBuilder var byline: Byline

    var body: some View {
        let parts = RoomPresentation.split(text)
        VStack(alignment: .leading, spacing: 10) {
            if let first = parts.first {
                Text(Self.inline(first))
                    .font(titleFont)
                    .foregroundStyle(Theme.strong)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityIdentifier("room.firstSentence")
            }
            byline
            if !parts.rest.isEmpty {
                AssistantMarkdown(text: parts.rest, streaming: false, identifier: "room.body")
                    .foregroundStyle(Theme.text)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contextMenu { RoomCopyButton(text: text) }
    }

    private static func inline(_ text: String) -> AttributedString {
        (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text)
    }
}

extension RoomStatement where Byline == EmptyView {
    init(text: String, titleFont: Font = .title2.weight(.bold)) { self.init(text: text, titleFont: titleFont) { EmptyView() } }
}

/// 채팅 목록의 단체방 한 줄: 이름과 시각, 지금 상태나 결론 첫 문장.
struct RoomRow: View {
    let room: Room

    var body: some View {
        let line = RoomPresentation.rowLine(room)
        HStack(alignment: .top, spacing: 12) {
            RoomAvatarPair(members: room.members).padding(.top, 2)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(room.name)
                        .font(.headline)
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                        .accessibilityIdentifier("room.name")
                    Spacer()
                    if let date = Date(serverTimestamp: room.updatedAt) {
                        Text(date, format: .relative(presentation: .named))
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                    }
                }
                Text(line.text)
                    .font(.subheadline.weight(line.tone == .muted ? .regular : .medium))
                    .foregroundStyle(line.tone.color)
                    .lineLimit(1)
                    .accessibilityIdentifier("room.statusLine")
            }
            .padding(.vertical, 2)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("단체방 \(room.name), \(line.text)")
    }
}

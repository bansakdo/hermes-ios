// 구현 목적: 다른 프로필로 이어 가기(넘기기). 대화의 ··· 메뉴 → 프로필 고르기(반 높이 시트) → 고르면 바로 넘기고 새 대화로 바뀐다.
// 새 대화 맨 위의 이어짐 카드(요약 만드는 중·요약·실패, 펼치면 넘긴 원문)와 원래 대화 끝의 넘김 표시도 여기 있다.
// 문구·메뉴 조건·시트 줄·카드 상태·링크는 ProfileHandoff의 순수 함수로 계산한다(테스트가 이 값을 본다).
// 디자인 패턴: 시트의 넘기기 상태(넘기는 중·실패 문구·client_handoff_id)는 HandoffPicker가 들고, 요청은 ChatStore.handoff가 한다.
import SwiftUI

enum ProfileHandoff {
    static let menuTitle = "다른 프로필로 이어 가기"
    static let sheetTitle = "이어 갈 프로필"
    /// 시트 안내 줄: 첫 줄은 목록 위, 나머지는 목록 아래.
    static let sheetNotes = ["지금 대화 내용을 요약해 새 대화로 넘김.",
                             "고르면 바로 새 대화로 이동, 원래 대화는 보관함으로.",
                             "첨부 파일은 이름만 넘김."]
    static let currentSubtitle = "지금 대화 중"
    static let sendingText = "넘기는 중"
    static let failedText = "넘기기 실패"
    static let answeringText = "응답 중 · 답이 끝난 뒤 다시"
    static let waitsForSummaryText = "요약 끝나면 전송"
    static let openSourceText = "원래 대화"
    static let continueText = "새 대화에서 계속"
    static let transcriptTitle = "넘긴 대화 원문"

    // MARK: 메뉴

    /// 대화에 사용자·Hermes 메시지가 있는지(서버가 받은 것만). 넘길 내용이 없는 대화에는 메뉴를 두지 않는다.
    static func hasTurns(_ messages: [ChatMessage]) -> Bool {
        messages.contains { ($0.role == .user || $0.role == .assistant) && !$0.isLocal }
    }

    /// ··· 메뉴에 `다른 프로필로 이어 가기`를 둘지. 새 대화(목록에 없음)·메시지 없음·그룹(레인 포함)·읽기 전용·통화 중·
    /// 고를 수 있는 다른 프로필이 없음이면 숨긴다. 보관한 대화(이미 넘긴 원래 대화)도 다시 넘길 수 있다.
    static func canHandOff(conversation: Conversation?, hasMessages: Bool, readOnly: Bool, inCall: Bool,
                           profiles: [ProfileSummary]) -> Bool {
        guard let conversation, hasMessages, conversation.kind == nil, !readOnly, !inCall else { return false }
        return choices(profiles: profiles, current: conversation.profile).contains { !$0.isCurrent }
    }

    // MARK: 프로필 시트

    /// 시트의 한 줄. name은 요청 이름(기본은 "default").
    struct Choice: Equatable, Identifiable {
        let name: String
        let title: String
        let subtitle: String?
        let isCurrent: Bool
        var id: String { name }
    }

    /// 고를 수 있는 프로필(새 대화 칩과 같은 판정) 중 지금 프로필을 뺀 것, 맨 뒤에 지금 프로필(`지금 대화 중`, 고를 수 없음).
    static func choices(profiles: [ProfileSummary], current: String?) -> [Choice] {
        let currentName = current ?? "default"
        let others = ProfileChat.selectable(profiles).filter { ProfileChat.requestName($0) != currentName }.map { p in
            Choice(name: ProfileChat.requestName(p), title: ProfilePresentation.title(p),
                   subtitle: p.description.isEmpty ? nil : p.description, isCurrent: false)
        }
        let mine = Choice(name: currentName, title: ProfileChat.displayName(currentName, profiles: profiles),
                          subtitle: currentSubtitle, isCurrent: true)
        return others + [mine]
    }

    /// 넘기기 실패 문구: 원래 대화의 답이 진행·대기 중(409 answering)이면 기다리라고, 그 밖에는 `넘기기 실패`.
    static func failureText(_ error: Error) -> String {
        if case .handoffConflict("answering") = error as? APIError { return answeringText }
        return failedText
    }

    // MARK: 이어짐 카드

    /// 카드 본문의 모양.
    enum Body: Equatable {
        /// 요약 대기: `요약 만드는 중 · N턴`(N = 원래 대화의 전체 턴 수).
        case summarizing(turns: Int)
        /// 요약 두 줄(펼치면 전부와 넘긴 원문).
        case summary(String)
        /// 짧은 대화: 원문 전체를 그대로 넘겼다.
        case whole(turns: Int)
        /// 요약할 앞부분 없이 일부(잘린 최근 원문)만 넘겼다.
        case recent(turns: Int)
        /// 요약 실패: 최근 원문만 넘겼다(warn).
        case failed(turns: Int)
    }

    /// 넘긴 내용이 없는 카드(옛 서버·깨진 값)는 nil: 머리줄만 보이고 넘긴 내용 줄은 없다.
    static func body(_ info: HandoffInfo?) -> Body? {
        guard let info else { return nil }
        switch info.state {
        case HandoffInfo.summarizing: return .summarizing(turns: info.turns)
        case HandoffInfo.failed: return .failed(turns: info.recentTurns.count)
        default:
            if let summary = info.summary, !summary.isEmpty { return .summary(summary) }
            return info.cut ? .recent(turns: info.recentTurns.count) : .whole(turns: info.recentTurns.count)
        }
    }

    /// 요약 대신 보일 한 줄(요약이 있으면 nil).
    static func statusText(_ body: Body) -> String? {
        switch body {
        case .summarizing(let n): "요약 만드는 중 · \(n)턴"
        case .summary: nil
        case .whole(let n): "대화 원문 \(n)턴 그대로 넘김"
        case .recent(let n): "최근 대화 원문 \(n)턴만 넘김"
        case .failed(let n): "요약 실패 · 최근 대화 원문 \(n)턴만 넘김"
        }
    }

    /// 요약을 만드는 동안에는 펼칠 것이 없다(끝나면 카드가 갱신된다).
    static func canExpand(_ body: Body) -> Bool {
        if case .summarizing = body { return false }
        return true
    }

    static func expandText(expanded: Bool) -> String { expanded ? "접기" : "넘긴 내용 전체 보기" }

    /// 카드·표시가 눌러서 갈 대화. 이어짐 카드는 원래 대화, 넘김 표시는 새 대화다. 대화를 알고 있는데 서버가 그쪽 링크를
    /// 비웠으면(연결된 대화가 지워짐) nil. 대화를 아직 모르면 메시지의 링크를 그대로 쓴다.
    static func link(_ message: ChatMessage, conversation: Conversation?) -> String? {
        guard let id = message.linkChatId, !id.isEmpty else { return nil }
        if message.isHandoffCard { return conversation == nil || conversation?.continuedFrom != nil ? id : nil }
        if message.isHandoffMarker { return conversation == nil || conversation?.continuedTo != nil ? id : nil }
        return nil
    }

    /// `<원래 프로필> 프로필 대화에서 이어짐`. 원래 대화의 프로필은 대화의 링크에서, 없으면(지워짐) 카드 글에서 읽는다.
    static func cardTitle(_ card: ChatMessage, conversation: Conversation?, profiles: [ProfileSummary]) -> String {
        let name = conversation?.continuedFrom.map { $0.profile ?? "default" } ?? profileName(card.content, suffix: " 대화에서 이어짐")
        return "\(ProfileChat.displayName(name, profiles: profiles)) 프로필 대화에서 이어짐"
    }

    /// `<대상 프로필> 프로필로 넘김`. 표시마다 넘긴 곳이 다를 수 있어(다시 넘기기) 그 표시의 글에서 읽는다.
    static func markerTitle(_ marker: ChatMessage, profiles: [ProfileSummary]) -> String {
        "\(ProfileChat.displayName(profileName(marker.content, suffix: " 프로필로 넘김"), profiles: profiles)) 프로필로 넘김"
    }

    /// 서버가 쓴 대체 글(`<이름> 대화에서 이어짐`, `<이름> 프로필로 넘김`)의 프로필 이름. 모양이 다르면 글 그대로.
    private static func profileName(_ content: String, suffix: String) -> String {
        content.hasSuffix(suffix) ? String(content.dropLast(suffix.count)) : content
    }

    // MARK: 요약 대기 중 보낸 메시지

    /// 창에 있는 이어짐 카드가 아직 요약을 만드는 중인지.
    static func summarizing(_ messages: [ChatMessage]) -> Bool {
        messages.first(where: \.isHandoffCard)?.handoff?.state == HandoffInfo.summarizing
    }

    /// 말풍선 아래 `요약 끝나면 전송`: 카드가 요약 중이고, 내 메시지가 아직 core로 가지 않았다(보내는 중이거나 서버가 붙든 pending).
    /// 대기열(queued)은 자기 안내가 있고, 실패는 다시 보내기가 있다.
    static func waitsForSummary(_ message: ChatMessage, summarizing: Bool) -> Bool {
        guard summarizing, message.role == .user, !message.isQueued, !message.needsRetry else { return false }
        return message.isLocal || message.dispatchState == "pending"
    }
}

// MARK: - 시트의 넘기기 상태

/// 시트 하나의 넘기기: client_handoff_id는 (시트, 고른 프로필)마다 하나다. 같은 프로필을 다시 시도하면 같은 값이라
/// 서버가 두 번 만들지 않고, 실패 뒤 다른 프로필을 고르면 새 값이라 앞 요청의 대화를 돌려받지 않는다.
/// 넘기는 중에는 다른 줄을 눌러도 요청하지 않는다.
@Observable @MainActor
final class HandoffPicker {
    let chatId: String
    @ObservationIgnored private let makeId: () -> String
    @ObservationIgnored private var ids: [String: String] = [:]
    /// 넘기는 중인 프로필(요청 이름).
    private(set) var sending: String?
    /// 마지막 실패 문구. 다시 고르면 지운다.
    private(set) var errorText: String?

    init(chatId: String, makeId: @escaping () -> String = { UUID().uuidString }) {
        self.chatId = chatId
        self.makeId = makeId
    }

    /// 이 시트에서 그 프로필로 넘길 때 보낼 id(처음 고를 때 만든다).
    func clientHandoffId(for profile: String) -> String {
        if let id = ids[profile] { return id }
        let id = makeId()
        ids[profile] = id
        return id
    }

    /// 성공하면 새 대화, 실패하거나 이미 넘기는 중이면 nil(시트는 그대로).
    func choose(_ profile: String, on store: ChatStore) async -> Conversation? {
        guard sending == nil else { return nil }
        sending = profile
        errorText = nil
        defer { sending = nil }
        switch await store.handoff(chatId, to: profile, clientHandoffId: clientHandoffId(for: profile)) {
        case .success(let conversation): return conversation
        case .failure(let failure):
            errorText = failure.text
            return nil
        }
    }
}

// MARK: - 프로필 시트

/// `이어 갈 프로필`: 고를 수 있는 프로필과 맨 아래 흐린 지금 프로필. 하나를 누르면 바로 넘기고, 성공하면 onHandedOff.
struct HandoffProfileSheet: View {
    @Environment(ChatStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var picker: HandoffPicker
    let currentProfile: String?
    let onHandedOff: (Conversation) -> Void

    init(chatId: String, currentProfile: String?, onHandedOff: @escaping (Conversation) -> Void) {
        _picker = State(initialValue: HandoffPicker(chatId: chatId))
        self.currentProfile = currentProfile
        self.onHandedOff = onHandedOff
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    note(ProfileHandoff.sheetNotes[0], font: .footnote)
                    rows.themeCard()
                    status
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(ProfileHandoff.sheetNotes.dropFirst(), id: \.self) { note($0, font: .caption) }
                    }
                }
                .padding(.horizontal)
                .padding(.top, 4)
            }
            .background(Theme.bg)
            .navigationTitle(ProfileHandoff.sheetTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(placement: .topBarLeading, label: "닫기", identifier: "handoff.close",
                                  disabled: picker.sending != nil) { dismiss() }
            }
        }
        .interactiveDismissDisabled(picker.sending != nil)
        // 열 때마다 목록을 새로 받는다(그 사이 꺼지거나 앱 대화를 허용한 프로필).
        .task { await store.loadProfiles() }
    }

    private var rows: some View {
        let choices = ProfileHandoff.choices(profiles: store.profiles, current: currentProfile)
        return VStack(spacing: 0) {
            ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                if index > 0 { Divider().overlay(Theme.hairline).padding(.leading, 62) }
                ProfileChoiceRow(title: choice.title, subtitle: choice.subtitle, identifier: "handoff.row.\(choice.name)") {
                    ProfileAvatarView(name: choice.name, size: 36)
                } action: { choose(choice.name) }
                .disabled(choice.isCurrent || picker.sending != nil)
                .opacity(choice.isCurrent ? 0.5 : 1)
                .accessibilityAddTraits(choice.isCurrent ? .isSelected : [])
            }
        }
    }

    @ViewBuilder
    private var status: some View {
        if picker.sending != nil {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text(ProfileHandoff.sendingText)
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 4)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("handoff.sending")
        } else if let error = picker.errorText {
            Label(error, systemImage: "exclamationmark.circle")
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.warn)
                .padding(.horizontal, 4)
                .accessibilityIdentifier("handoff.error")
        }
    }

    private func note(_ text: String, font: Font) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 4)
    }

    private func choose(_ profile: String) {
        Task {
            if let conversation = await picker.choose(profile, on: store) { onHandedOff(conversation) }
        }
    }
}

/// ChatView의 넘기기 시트. 본문 body가 너무 길어지지 않게 따로 둔다.
struct HandoffSheetModifier: ViewModifier {
    @Binding var isPresented: Bool
    let conversation: Conversation?
    let onHandedOff: (Conversation) -> Void

    func body(content: Content) -> some View {
        content.sheet(isPresented: $isPresented) {
            if let conversation {
                HandoffProfileSheet(chatId: conversation.chatId, currentProfile: conversation.profile, onHandedOff: onHandedOff)
                    .presentationDetents([.medium, .large])
                    .presentationBackground(Theme.bg)
            }
        }
    }
}

// MARK: - 이어짐 카드

/// 새 대화 맨 위: `<원래 프로필> 프로필 대화에서 이어짐 · 원래 대화 ›`와 요약(또는 상태 한 줄), `넘긴 내용 전체 보기`.
/// 요약이 끝나면 서버의 message.updated로 카드 메시지가 바뀌어 다시 그려진다.
struct HandoffCardView: View {
    let message: ChatMessage
    let onOpenLink: (String) -> Void
    @Environment(ChatStore.self) private var store
    /// 목록 셀 안이면 펼침을 화면(ChatRowMemory)이 든다: 셀을 다시 써도 남는다.
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var localExpanded = false

    private var key: String { ChatRowMemory.handoffKey(message.id) }
    private var expanded: Bool { memory?.isExpanded(key) ?? localExpanded }
    private var conversation: Conversation? { store.conversation(message.chatId) }
    private var link: String? { ProfileHandoff.link(message, conversation: conversation) }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let shape = ProfileHandoff.body(message.handoff) { detail(shape) }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("handoff.card")
    }

    /// 넘긴 내용 줄(상태·요약)과 펼치기.
    @ViewBuilder
    private func detail(_ shape: ProfileHandoff.Body) -> some View {
        switch shape {
        case .summarizing:
            HStack(spacing: 8) {
                ProgressView().controlSize(.small).tint(Theme.accent)
                Text(ProfileHandoff.statusText(shape) ?? "")
            }
            .font(.subheadline)
            .foregroundStyle(Theme.muted)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("handoff.status")
            placeholder(0.92)
            placeholder(0.64)
        case .summary(let summary):
            Text(summary)
                .font(.subheadline)
                .foregroundStyle(Theme.text)
                .lineLimit(expanded ? nil : 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("handoff.summary")
        case .failed:
            statusLine(shape, color: Theme.warn)
        case .whole, .recent:
            statusLine(shape, color: Theme.muted)
        }
        if expanded, ProfileHandoff.canExpand(shape) { transcript }
        if ProfileHandoff.canExpand(shape) {
            Button { toggle() } label: {
                Text(ProfileHandoff.expandText(expanded: expanded))
                    .font(.footnote.weight(.medium))
                    .foregroundStyle(Theme.muted)
                    .frame(minHeight: 32)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("handoff.toggle")
        }
    }

    @ViewBuilder
    private var header: some View {
        let title = ProfileHandoff.cardTitle(message, conversation: conversation, profiles: store.profiles)
        let label = HStack(spacing: 8) {
            Image(systemName: "arrow.left").imageScale(.small).accessibilityHidden(true)
            Text(title).frame(maxWidth: .infinity, alignment: .leading)
            if link != nil {
                HStack(spacing: 2) {
                    Text(ProfileHandoff.openSourceText)
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
                .font(.footnote)
                .foregroundStyle(Theme.muted)
            }
        }
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(Theme.accent)
        .frame(minHeight: 32)
        .contentShape(Rectangle())
        if let link {
            Button { onOpenLink(link) } label: { label }
                .buttonStyle(.plain)
                .accessibilityHint("원래 대화 열기")
                .accessibilityIdentifier("handoff.source")
        } else {
            label
        }
    }

    private func statusLine(_ body: ProfileHandoff.Body, color: Color) -> some View {
        Text(ProfileHandoff.statusText(body) ?? "")
            .font(.subheadline)
            .foregroundStyle(color)
            .accessibilityIdentifier("handoff.status")
    }

    /// 요약을 만드는 동안의 빈 줄 자리.
    private func placeholder(_ fraction: CGFloat) -> some View {
        Capsule()
            .fill(Theme.chip)
            .frame(height: 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .scaleEffect(x: fraction, y: 1, anchor: .leading)
            .accessibilityHidden(true)
    }

    /// 펼친 원문(읽기 전용): 원문으로 넘긴 턴. 요약은 위 본문에 전부 보인다.
    private var transcript: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(ProfileHandoff.transcriptTitle)
                .font(.caption.weight(.semibold))
                .foregroundStyle(Theme.muted)
            ForEach(Array((message.handoff?.recentTurns ?? []).enumerated()), id: \.offset) { _, turn in
                if let text = turn.user { turnLine("사용자", text) }
                if let text = turn.assistant { turnLine("Hermes", text) }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chip, in: .rect(cornerRadius: 8))
        .accessibilityIdentifier("handoff.transcript")
    }

    private func turnLine(_ who: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(who).font(.caption2.weight(.semibold)).foregroundStyle(Theme.muted)
            Text(text).font(.footnote).foregroundStyle(Theme.text)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func toggle() {
        if let memory { memory.toggle(key) } else { localExpanded.toggle() }
    }
}

// MARK: - 넘김 표시

/// 원래 대화 끝: `<대상 프로필> 프로필로 넘김` / `새 대화에서 계속 ›`. 누르면 새 대화를 연다.
struct HandoffMarkerView: View {
    let message: ChatMessage
    let onOpenLink: (String) -> Void
    @Environment(ChatStore.self) private var store

    var body: some View {
        let link = ProfileHandoff.link(message, conversation: store.conversation(message.chatId))
        Button { if let link { onOpenLink(link) } } label: {
            HStack(spacing: 10) {
                Image(systemName: "arrow.right").foregroundStyle(Theme.accent).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(ProfileHandoff.markerTitle(message, profiles: store.profiles))
                        .font(.subheadline)
                        .foregroundStyle(Theme.strong)
                    if link != nil {
                        Text(ProfileHandoff.continueText).font(.caption).foregroundStyle(Theme.muted)
                    }
                }
                Spacer(minLength: 8)
                if link != nil {
                    Image(systemName: "chevron.right").imageScale(.small).foregroundStyle(Theme.muted).accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .leading)
            .themeCard()
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(link == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(link != nil ? "새 대화 열기" : "")
        .accessibilityIdentifier("handoff.marker")
    }
}

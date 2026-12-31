// 구현 목적: 질문 하나의 카드. 내 질문, 상태나 결론을 크게 보이는 카드, 접힌 토론 줄, 보낸·대기 중인 답을 위에서 아래로 둔다.
// 버튼은 서버가 허락한 것(card.actions, pending.cancellable)만 보인다.
import SwiftUI

struct RoomCardView: View {
    @Environment(RoomStore.self) private var store
    let room: Room
    let card: RoomCard
    /// 토론 줄을 눌렀을 때. nil이면 토론이 이미 옆에 열려 있어 줄을 두지 않는다.
    let onOpenDiscussion: (() -> Void)?
    @State private var retrying: RoomCard.UncertainTask?

    private var leadId: String? { card.leadMemberId ?? room.leadMemberId }
    private var leadName: String { room.member(leadId)?.name ?? "대장" }
    private func isLead(_ id: String) -> Bool { id == leadId }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let waiting = card.questionPending {
                RoomPendingList(pending: [waiting], cardId: nil, roomId: room.roomId)  // 아직 전달 전이라 보일 토론이 없다
            } else {
                RoomUserBubble(text: card.question.text)
                surface
            }
            ForEach(Array(card.replies.enumerated()), id: \.offset) { _, reply in RoomUserBubble(text: reply.text) }
            RoomPendingList(pending: card.replyPending, cardId: card.cardId, roomId: room.roomId)
        }
        .confirmationDialog("다시 실행 확인", isPresented: Binding(get: { retrying != nil }, set: { if !$0 { retrying = nil } }),
                            titleVisibility: .visible, presenting: retrying) { task in
            Button("다시 시도") { Task { await store.resolve(task, retry: true, in: room.roomId) } }
            Button("취소", role: .cancel) {}
        } message: { _ in
            Text(RoomPresentation.runTwiceWarning)
        }
    }

    private var surface: some View {
        VStack(alignment: .leading, spacing: 14) {
            head
            members
            buttons
            if RoomPresentation.showsPreviousConclusion(card), let conclusion = card.conclusion {
                hairline
                speaker(conclusion.memberId, label: "이전 결론").accessibilityIdentifier("room.previousConclusion")
                RoomStatement(text: conclusion.text, titleFont: .headline)  // 카드 제목(지금 상태)보다 작게
            }
            discussionRow
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(Theme.surfaceBorder, lineWidth: 1))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("room.card.\(card.state.rawValue)")
    }

    // MARK: - 머리

    @ViewBuilder private var head: some View {
        switch card.state {
        case .question:
            attention
            if let ask = card.ask {
                RoomStatement(text: ask.text) { speaker(ask.memberId) }
            }
            if let conclusion = card.conclusion {  // 결론이 난 뒤에도 질문은 답할 때까지 남는다
                hairline
                speaker(conclusion.memberId, label: "결론")
                RoomStatement(text: conclusion.text)
            }
        case .approval:
            attention
            if let approval = card.approval {
                Text(RoomPresentation.approvalTitle(approval)).modifier(BigTitle())
                speaker(approval.memberId)
                if let command = approval.command, !command.isEmpty {
                    Text(command)
                        .font(.footnote.monospaced())
                        .foregroundStyle(Theme.text)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .contextMenu { RoomCopyButton(text: command) }
                        .accessibilityLabel("명령 \(command)")
                        .accessibilityIdentifier("room.command")
                }
            }
        case .conclusion:
            if let conclusion = card.conclusion {
                speaker(conclusion.memberId, label: "결론")
                RoomStatement(text: conclusion.text)
            }
        case .answer:
            if let answer = card.answer {
                speaker(answer.memberId, label: "답변 1명")
                RoomStatement(text: answer.text)
            }
        case .collecting, .concluding, .stopping, .uncertain, .noConclusion, .idle:
            VStack(alignment: .leading, spacing: 4) {
                if let title = RoomPresentation.title(card) { Text(title).modifier(BigTitle()) }
                if card.uncertain.contains(where: RoomPresentation.mayRunTwice) { sub(RoomPresentation.runTwiceWarning, .warn) }
                if card.state == .noConclusion, let reason = RoomPresentation.reasonText(card.reason) { sub(reason, .muted) }
            }
        }
        if let text = RoomPresentation.provisionalText(card) {
            VStack(alignment: .leading, spacing: 4) {
                Text("임시 결론").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                Text(text).font(.body.weight(.semibold)).foregroundStyle(Theme.strong).fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("room.provisional")
        }
        if let note = RoomPresentation.noteText(card) {
            sub(note, .muted).accessibilityIdentifier("room.note")
        }
    }

    private var attention: some View {
        Label("확인 필요", systemImage: "exclamationmark.circle")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(Theme.warn)
            .accessibilityIdentifier("room.attention")
    }

    private func sub(_ text: String, _ tone: RoomPresentation.Tone) -> some View {
        Text(text).font(.subheadline).foregroundStyle(tone.color)
    }

    private func speaker(_ memberId: String, label: String? = nil) -> some View {
        HStack(spacing: 10) {
            RoomMemberAvatar(member: room.member(memberId), size: 30)
            RoomMemberName(member: room.member(memberId), isLead: isLead(memberId))
            Spacer(minLength: 8)
            if let label { Text(label).font(.footnote).foregroundStyle(Theme.muted) }
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: - 참여자

    @ViewBuilder private var members: some View {
        let list = RoomPresentation.shownMembers(card)
        if !list.isEmpty {
            if card.state == .answer { hairline }
            VStack(alignment: .leading, spacing: 14) {
                ForEach(list) { member in
                    HStack(alignment: .top, spacing: 12) {
                        RoomMemberAvatar(member: room.member(member.memberId), size: 34)
                        VStack(alignment: .leading, spacing: 3) {
                            RoomMemberName(member: room.member(member.memberId), isLead: isLead(member.memberId))
                            memberLine(member)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("room.member.\(member.state.rawValue)")
                }
            }
        }
    }

    @ViewBuilder private func memberLine(_ member: RoomCard.Member) -> some View {
        if member.state == .writing || member.state == .slow {
            TimelineView(.periodic(from: .now, by: 1)) { context in lineText(member, now: context.date) }
        } else {
            lineText(member, now: .now)
        }
    }

    private func lineText(_ member: RoomCard.Member, now: Date) -> some View {
        let line = RoomPresentation.memberLine(member, card: card, now: now)
        return Text(line.tone == .text ? MarkdownPlain.text(line.text) : line.text)
            .font(.subheadline)
            .monospacedDigit()
            .foregroundStyle(line.tone.color)
            .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - 버튼

    @ViewBuilder private var buttons: some View {
        if card.state == .approval, let approval = card.approval {
            HStack(spacing: 10) {
                Button { Task { await store.approve(approval, once: false, in: room.roomId) } } label: { wide("거부") }
                    .buttonStyle(SecondaryCapsuleButtonStyle())
                    .accessibilityIdentifier("room.deny")
                Button { Task { await store.approve(approval, once: true, in: room.roomId) } } label: { wide("이번만 허용") }
                    .buttonStyle(PrimaryCapsuleButtonStyle())
                    .accessibilityIdentifier("room.approve")
            }
            .disabled(store.busy.contains(approval.requestId))
        }
        ForEach(card.uncertain.filter { !$0.actions.isEmpty }) { task in
            VStack(alignment: .leading, spacing: 8) {
                if RoomPresentation.namesTasks(card) {
                    sub("\(room.member(task.memberId)?.name ?? "나간 참여자")  \(RoomPresentation.taskText(task))", .warn)
                }
                HStack(spacing: 10) {
                    if task.actions.contains(.discard) {
                        Button { Task { await store.resolve(task, retry: false, in: room.roomId) } } label: { wide("그대로 두기") }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                            .accessibilityIdentifier("room.discard")
                    }
                    if task.actions.contains(.retry) {
                        Button {
                            if RoomPresentation.mayRunTwice(task) { retrying = task }
                            else { Task { await store.resolve(task, retry: true, in: room.roomId) } }
                        } label: { wide("다시 시도") }
                            .buttonStyle(SecondaryCapsuleButtonStyle())
                            .accessibilityHint(RoomPresentation.mayRunTwice(task) ? RoomPresentation.runTwiceWarning : "")
                            .accessibilityIdentifier("room.retryTask")
                    }
                }
            }
            .disabled(store.busy.contains(task.id))
        }
        if card.actions.conclude || card.actions.continue {
            VStack(spacing: 10) {
                if card.actions.conclude { concludeButton }
                if card.actions.continue {
                    Button { Task { await store.continueDiscussion(card, in: room.roomId) } } label: { wide("토론 더 하기") }
                        .buttonStyle(SecondaryCapsuleButtonStyle())
                        .accessibilityIdentifier("room.continue")
                }
            }
            .disabled(store.busy.contains(card.cardId))
        }
    }

    /// 결론이 없을 때는 주 버튼, 이미 있으면 덜 튀는 버튼.
    @ViewBuilder private var concludeButton: some View {
        let title = RoomPresentation.concludeTitle(card, leadName: leadName)
        let action = { _ = Task { await store.conclude(card, in: room.roomId) } }
        Group {
            if card.conclusion == nil {
                Button(action: action) { wide(title) }.buttonStyle(PrimaryCapsuleButtonStyle())
            } else {
                Button(action: action) { wide(title) }.buttonStyle(SecondaryCapsuleButtonStyle())
            }
        }
        .accessibilityIdentifier("room.conclude")
    }

    private func wide(_ title: String) -> some View { Text(title).frame(maxWidth: .infinity) }

    // MARK: - 토론 줄

    @ViewBuilder private var discussionRow: some View {
        if let onOpenDiscussion, let label = RoomPresentation.discussionLabel(card) {
            VStack(spacing: 0) {
                hairline
                Button(action: onOpenDiscussion) {
                    HStack(spacing: 10) {
                        RoomAvatarStack(members: speakers)
                        Text(label).font(.subheadline).foregroundStyle(Theme.muted)
                        Spacer(minLength: 8)
                        Image(systemName: "chevron.right").font(.footnote.weight(.semibold)).foregroundStyle(Theme.muted)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("토론 열기")
                .accessibilityIdentifier("room.discussion")
            }
            .padding(.bottom, -10)
        }
    }

    /// 의견을 남긴 참여자(방 순서).
    private var speakers: [RoomMember] {
        let ids = Set(card.opinions.map(\.memberId))
        return room.members.filter { ids.contains($0.memberId) }
    }

    private var hairline: some View { Rectangle().fill(Theme.hairline).frame(height: 1) }
}

private struct BigTitle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.title2.weight(.bold))
            .foregroundStyle(Theme.strong)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("room.title")
    }
}

/// 카드에 붙어 서버의 보낼 글 상자에 있는 내 글들.
struct RoomPendingList: View {
    @Environment(RoomStore.self) private var store
    let pending: [RoomPending]
    /// 답이 붙을 카드. 전달되지 않은 질문이면 nil.
    let cardId: String?
    let roomId: String

    var body: some View {
        ForEach(pending) { item in
            RoomPendingBubble(pending: item, cardId: cardId, roomId: roomId, store: store)
        }
    }
}

/// 아직 전달되지 않은 내 글: 말풍선 아래 상태와 `취소`·`다시 보내기`.
struct RoomPendingBubble: View {
    let text: String
    let caption: String
    var failed = false
    var onRetry: (() -> Void)?
    var onCancel: (() -> Void)?

    var body: some View {
        VStack(alignment: .trailing, spacing: 0) {
            RoomUserBubble(text: text)
            HStack(spacing: 4) {
                Text(caption)
                    .font(.footnote)
                    .foregroundStyle(failed ? Theme.warn : Theme.muted)
                    .accessibilityIdentifier("room.pendingState")
                if let onRetry { button("다시 보내기", "room.resend", onRetry) }
                if let onCancel { button("취소", "room.cancelSend", onCancel) }
            }
            .frame(minHeight: 32)
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    private func button(_ title: String, _ id: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.strong)
                .fixedSize()  // 좁으면 상태 글이 먼저 줄을 바꾼다
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }
}

extension RoomPendingBubble {
    /// 서버의 보낼 글 상자에 있는 글. 거절된 글만 새 번호로 다시 보낼 수 있다.
    init(pending: RoomPending, cardId: String?, roomId: String, store: RoomStore) {
        self.init(text: pending.text, caption: RoomPresentation.pendingText(pending.state), failed: pending.state == .refused)
        if pending.state == .refused {
            onRetry = { Task { await store.resend(pending, cardId: cardId, in: roomId) } }
        }
        if pending.cancellable {
            onCancel = { Task { await store.cancel(pending.clientId, in: roomId) } }
        }
    }
}

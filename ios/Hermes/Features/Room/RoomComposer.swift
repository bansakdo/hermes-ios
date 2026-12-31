// 구현 목적: 단체방 입력창. 채팅 입력창과 같은 부품(ComposerToolbar·받아쓰기)을 쓰고, 받는 사람만 더 고른다.
// 초안은 RoomStore가 들고 있어 배치가 바뀌거나 토론을 열고 닫아도 이어진다.
import SwiftUI

struct RoomComposer: View {
    @Environment(RoomStore.self) private var store
    @Environment(VoiceCallController.self) private var calls
    @Environment(SpeechReader.self) private var speech
    @Environment(\.chatReadableWidth) private var readableWidth
    @Environment(\.openURL) private var openURL
    @Environment(AppNavigation.self) private var navigation
    let room: Room
    let cards: [RoomCard]
    /// 토론 화면이면 그 카드: 받는 사람을 칩 줄로 고르고, 쓴 글은 그 카드에 붙는다.
    var discussion: RoomCard?
    @State private var dictation = Dictation()
    @State private var dictationBase: String?
    @State private var lastDictated = ""
    @State private var showMicDenied = false
    @FocusState private var focused: Bool

    /// 방과 토론의 초안은 따로다: 방에서 적던 글이 토론을 열었다고 그 카드로 가지 않는다.
    private var draftKey: String { discussion.map { "\(room.roomId)/\($0.cardId)" } ?? room.roomId }
    private var draft: RoomDraft { store.drafts[draftKey] ?? RoomDraft() }
    private func edit(_ change: (inout RoomDraft) -> Void) {
        var value = draft
        change(&value)
        store.drafts[draftKey] = value
    }
    private func write(_ text: String) {
        let current = destination
        edit { $0.write(text, to: current) }
    }

    private var destination: RoomPresentation.Destination {
        RoomPresentation.destination(draft, cards: cards, inCard: discussion)
    }
    private var canSend: Bool { !draft.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var canStop: Bool { cards.contains(where: \.actions.stop) }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if discussion != nil { recipientChips }
            VStack(alignment: .leading, spacing: 0) {
                if discussion == nil, !draft.text.isEmpty {
                    Text(RoomPresentation.destinationText(destination, cards: cards, room: room))
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .padding(.horizontal, 8)
                        .padding(.top, 10)
                        .accessibilityIdentifier("room.destination")
                }
                input
                ComposerToolbar(
                    buttons: ComposerTrailing.buttons(hasContent: canSend, isRecording: dictation.isRecording,
                                                      answering: canStop, voiceCall: false),
                    canSend: canSend, canStop: !store.busy.contains(room.roomId),
                    onSend: { focused = false; send() },
                    onStop: { Task { await store.stop(room.roomId) } },
                    onMic: toggleDictation,
                    micEnabled: !calls.locksAudioFeatures,
                    onStartCall: {}
                ) {
                    if discussion == nil { recipientMenu }
                }
                .padding(.bottom, 4)
            }
            .padding(.horizontal, 8)
            .composerContainer()
        }
        .padding(.horizontal)
        .chatReadableWidth(readableWidth)
        .padding(.vertical, 8)
        .background(Theme.bg)
        .onChange(of: dictation.transcript) { _, text in
            guard let dictationBase else { return }
            lastDictated = Dictation.merge(dictationBase, text)
            write(lastDictated)
        }
        .onChange(of: draft.text) { _, text in
            // 녹음 중 직접 고치면 받아쓰기를 멈추고 고친 글을 지킨다.
            guard dictation.isRecording, dictationBase != nil, text != lastDictated else { return }
            endDictation()
        }
        .onChange(of: dictation.failureCount) { _, _ in store.onReport?("받아쓰기 중단됨") }
        .onDisappear { endDictation() }
        // 토론을 여닫을 때 키보드를 내린다: 그대로 두면 돌아올 때 저절로 다시 올라와 카드를 가린다.
        .onChange(of: navigation.chatPath) { focused = false }
        .alert("마이크 권한 필요", isPresented: $showMicDenied) {
            Button("설정 열기") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("설정에서 마이크와 음성 인식 허용 필요")
        }
    }

    private var input: some View {
        TextField("", text: Binding(get: { draft.text }, set: { write($0) }),
                  prompt: Text(RoomPresentation.placeholder(destination, cards: cards, room: room)).foregroundStyle(Theme.placeholder),
                  axis: .vertical)
            .lineLimit(1...8)
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 8)
            .padding(.top, 12)
            .padding(.bottom, 4)
            .focused($focused)
            .onKeyPress(.return, phases: .down) { press in
                switch ComposerReturnKey.action(shift: press.modifiers.contains(.shift), canSend: canSend) {
                case .newline: return .ignored
                case .ignore: return .handled
                case .send:
                    DispatchQueue.main.async { if canSend { send() } }  // 조합 중이던 마지막 한글이 들어온 뒤에 읽는다
                    return .handled
                }
            }
            .accessibilityLabel("메시지")
            .accessibilityIdentifier("composer.input")
    }

    // MARK: - 받는 사람

    /// 방 화면: `모두에게`나 한 참여자. 진행 중인 카드가 있으면 답 대신 새 질문으로도 보낼 수 있다.
    private var recipientMenu: some View {
        Menu {
            Picker("받는 사람", selection: Binding(get: { shownRecipient }, set: { value in edit { $0.choose(value) } })) {
                Text("모두에게").tag(RoomDraft.Recipient.everyone)
                ForEach(room.members) { Text($0.name).tag(RoomDraft.Recipient.member($0.memberId)) }
            }
            if RoomPresentation.offersNewQuestion(destination, cards: cards) {
                Toggle("새 질문으로 보내기", isOn: Binding(get: { isNewQuestion }, set: { value in edit { $0.sendAsNewQuestion(value, cards: cards) } }))
            }
        } label: {
            Group {
                if let member = room.member(destination.to) {
                    RoomMemberAvatar(member: member, size: 28)
                } else {
                    Image(systemName: isNewQuestion ? "plus.bubble" : "person.2.fill")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(Theme.text)
                        .frame(width: 36, height: 36)
                        .background(Theme.chip, in: Circle())
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .accessibilityLabel("받는 사람")
        .accessibilityValue(room.member(destination.to)?.name ?? "모두")
        .accessibilityIdentifier("room.recipient")
    }

    /// 이어 쓸 카드가 있는데도 새 질문으로 간다.
    private var isNewQuestion: Bool { destination.cardId == nil && RoomPresentation.replyTarget(cards) != nil }
    private var shownRecipient: RoomDraft.Recipient { destination.to.map { .member($0) } ?? .everyone }

    private var recipientChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("모두", .everyone)
                ForEach(room.members) { chip($0.name, .member($0.memberId)) }
            }
        }
        .scrollClipDisabled()
        .accessibilityIdentifier("room.recipientChips")
    }

    private func chip(_ title: String, _ recipient: RoomDraft.Recipient) -> some View {
        let selected = shownRecipient == recipient
        return Button { edit { $0.choose(recipient) } } label: {
            InboxChipLabel(selected: selected) { Text(title).lineLimit(1) }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(title)에게")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: - 보내기와 받아쓰기

    private func send() {
        let text = draft.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let target = destination
        endDictation()
        store.drafts[draftKey] = nil
        Task { await store.send(text, to: target.to, cardId: target.cardId, in: room.roomId) }
    }

    private func endDictation() {
        dictationBase = nil
        dictation.cancel()
    }

    private func toggleDictation() {
        if dictation.isRecording {
            dictation.stop()
            return
        }
        speech.stop()  // 받아쓰기가 오디오 세션을 녹음용으로 바꾼다
        dictationBase = draft.text
        lastDictated = draft.text
        Task {
            do {
                try await dictation.start()
                // 권한을 묻는 동안 적은 글이 있으면 그 뒤에 이어 붙인다.
                if dictationBase != nil, draft.text != lastDictated {
                    dictationBase = draft.text
                    lastDictated = draft.text
                }
            } catch DictationError.permissionDenied {
                dictationBase = nil
                showMicDenied = true
            } catch {
                dictationBase = nil
                store.onReport?("받아쓰기 시작 실패")
            }
        }
    }
}

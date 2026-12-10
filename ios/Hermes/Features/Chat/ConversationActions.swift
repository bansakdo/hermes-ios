// 구현 목적: 대화 한 건에 대한 동작(고정·보관·이름 바꾸기·삭제)을 목록·보관함이 같은 모양으로 쓰도록 묶는다.
// 스와이프·길게 누르기 메뉴는 행에, 이름 알림·삭제 확인은 목록 전체에 붙인다. 삭제 동작은 빨강(Theme.destructive)이고, 경고·실패 안내는 Theme.warn. 메뉴(contextMenu·Menu) 안의 삭제만 사용자 지정 색이 안 먹어 시스템 destructive 역할(시스템 빨강)을 쓴다.
import SwiftUI

enum ConversationListPresentation {
    /// 제목 편집 칸 너비. ✕/✓가 위 막대에 같이 있으면 양쪽 버튼(가장자리 12 + 버튼 44 + 간격 4)을 뺀 폭이라 375pt 이상에서 화면의 2/3 이상이다.
    /// iPhone Duo처럼 도구 막대 버튼이 옆 레일로 가면 위 막대에 버튼이 없으므로 본문 폭에서 가장자리 여백만 뺀다.
    static let titleEditSideWidth: CGFloat = 12 + 44 + 4
    static let titleEditRailMargin: CGFloat = 16
    /// 안전 영역이 좌우 비대칭으로 이만큼 크면 옆 레일 레이아웃으로 본다(가로 방향 iPhone은 좌우가 비슷해 해당하지 않는다).
    static let railAsymmetry: CGFloat = 64
    static func hasSideRail(leadingInset: CGFloat, trailingInset: CGFloat) -> Bool {
        abs(trailingInset - leadingInset) >= railAsymmetry
    }
    static func titleEditFieldWidth(viewWidth: CGFloat, leadingInset: CGFloat = 0, trailingInset: CGFloat = 0) -> CGFloat {
        if hasSideRail(leadingInset: leadingInset, trailingInset: trailingInset) {
            return max(160, viewWidth - 2 * titleEditRailMargin)
        }
        return max(160, viewWidth - 2 * titleEditSideWidth)
    }

    /// 고정된 대화와 나머지로 나눈다(입력 순서 유지).
    static func sections(_ list: [Conversation]) -> (pinned: [Conversation], recent: [Conversation]) {
        (list.filter(\.pinned), list.filter { !$0.pinned })
    }

    /// 앞뒤 공백을 자른 값이 1~80자면 그 값, 아니면 nil. 서버(파이썬 len)와 같게 유니코드 스칼라 수로 센다.
    static func validTitle(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return (1...80).contains(trimmed.unicodeScalars.count) ? trimmed : nil
    }

    /// 대화 화면 제목 편집을 ✓로 끝낼 때 저장할 제목. 편집을 시작할 때의 제목(started)에서 고치지 않았으면 nil:
    /// 편집 중 서버가 요약 제목을 보내 지금 제목(current)이 바뀌었어도, 옛 제목을 직접 지은 이름으로 저장하지 않는다.
    static func editedTitle(draft: String, started: String, current: String?) -> String? {
        guard let valid = validTitle(draft), valid != (validTitle(started) ?? started), valid != current else { return nil }
        return valid
    }

    static let deleteTitle = "이 대화를 삭제할까요?"

    static func bulkDeleteTitle(_ count: Int) -> String { "대화 \(count)개를 삭제할까요?" }
    static let bulkDeleteMessage = "선택한 대화의 메시지가 모두 지워지고 되돌릴 수 없어요. Hermes가 기억한 내용은 지워지지 않아요."

    static let deleteMessage = "메시지가 모두 지워지고 되돌릴 수 없어요. Hermes가 기억한 내용은 지워지지 않아요."
    static let archiveDescription = "보관한 대화는 목록과 자동 연결 후보에서 빠져요. 새 메시지를 보내면 다시 목록으로 돌아와요."
}

/// 이름 바꾸기 알림과 삭제 확인에 쓰는 화면 상태.
struct ConversationActionState {
    var renaming: Conversation?
    var renameText = ""
    var deleting: Conversation?

    mutating func beginRename(_ c: Conversation) {
        renameText = c.title ?? ""
        renaming = c
    }
}

enum ConversationRowMode { case active, archive }

private struct ConversationRowActions: ViewModifier {
    @Environment(ChatStore.self) private var store
    let conversation: Conversation
    let mode: ConversationRowMode
    @Binding var state: ConversationActionState
    let onChanged: (Conversation) -> Void
    let onSelect: ((Conversation) -> Void)?

    func body(content: Content) -> some View {
        switch mode {
        case .active:
            content
                .swipeActions(edge: .leading, allowsFullSwipe: true) {
                    pinButton.tint(Theme.accent)
                }
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button { state.deleting = conversation } label: { Label("삭제", systemImage: "trash") }
                        .tint(Theme.destructive)
                        .accessibilityIdentifier("conversation.delete")
                    Button { archive() } label: { Label("보관", systemImage: "archivebox") }
                        .tint(Theme.muted)
                        .accessibilityIdentifier("conversation.archive")
                }
                .contextMenu {
                    Button { state.beginRename(conversation) } label: { Label("이름 바꾸기", systemImage: "pencil") }
                        .accessibilityIdentifier("conversation.rename")
                    pinButton
                    Button { archive() } label: { Label("보관", systemImage: "archivebox") }
                    if let onSelect {
                        Button { onSelect(conversation) } label: { Label("선택", systemImage: "checkmark.circle") }
                            .accessibilityIdentifier("conversation.select")
                    }
                    Button(role: .destructive) { state.deleting = conversation } label: { Label("삭제", systemImage: "trash") }
                }
        case .archive:
            content
                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                    Button { state.deleting = conversation } label: { Label("삭제", systemImage: "trash") }
                        .tint(Theme.destructive)
                        .accessibilityIdentifier("conversation.delete")
                    Button { unarchive() } label: { Label("보관 해제", systemImage: "tray.and.arrow.up") }
                        .tint(Theme.accent)
                        .accessibilityIdentifier("conversation.archive")
                }
        }
    }

    private var pinButton: some View {
        Button {
            Task { _ = await store.setPinned(conversation.chatId, !conversation.pinned) }
        } label: {
            Label(conversation.pinned ? "고정 해제" : "고정", systemImage: conversation.pinned ? "pin.slash" : "pin")
        }
        .accessibilityIdentifier("conversation.pin")
    }

    private func archive() {
        Task { _ = await store.setArchived(conversation.chatId, true) }
    }

    private func unarchive() {
        Task { if await store.setArchived(conversation.chatId, false) { onChanged(conversation) } }
    }
}

private struct ConversationDialogs: ViewModifier {
    @Environment(ChatStore.self) private var store
    @Binding var state: ConversationActionState
    let fromArchive: Bool
    let onDeleted: (Conversation) -> Void

    func body(content: Content) -> some View {
        content
            .alert("대화 이름 바꾸기", isPresented: Binding(
                get: { state.renaming != nil },
                set: { if !$0 { state.renaming = nil } }
            ), presenting: state.renaming) { target in
                TextField("제목", text: $state.renameText)
                Button("취소", role: .cancel) {}
                Button("저장") {
                    if let title = ConversationListPresentation.validTitle(state.renameText) {
                        Task { _ = await store.rename(target.chatId, to: title) }
                    }
                }
                .disabled(ConversationListPresentation.validTitle(state.renameText) == nil)
            }
            .deleteConfirmation($state.deleting) { target in
                Task { if await store.delete(target.chatId, fromArchive: fromArchive) { onDeleted(target) } }
            }
    }
}

/// 삭제 확인 바텀 시트(삭제 버튼은 Theme.destructive). 시스템 확인 대화상자는 tint를 무시해 삭제가 primary(테라코타)로 보이므로 직접 그린다.
struct DeleteConfirmationSheet: View {
    let title: String
    /// 대화 한 건이면 그 이름, 여러 건이면 nil.
    let name: String?
    let message: String
    let onDelete: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var height: CGFloat = 320

    var body: some View {
        VStack(spacing: 20) {
            VStack(spacing: 8) {
                Text(title)
                    .font(.headline)
                    .foregroundStyle(Theme.strong)
                if let name {
                    Text(name)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.strong)
                        .lineLimit(2)
                        .accessibilityIdentifier("conversation.deleteTarget")
                }
                Text(message)
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 10) {
                Button {
                    dismiss()
                    onDelete()
                } label: {
                    Text("삭제").frame(maxWidth: .infinity)
                }
                .buttonStyle(DestructiveCapsuleButtonStyle())
                .accessibilityIdentifier("conversation.delete")
                Button { dismiss() } label: {
                    Text("취소").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .accessibilityIdentifier("conversation.deleteCancel")
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 28)
        .padding(.bottom, 12)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.hidden)
        .presentationBackground(Theme.surface)
    }
}

extension View {
    /// target이 정해지면 삭제 확인 시트를 띄운다. 삭제를 누르면 시트를 닫고 onDelete를 부른다.
    func deleteConfirmation(_ target: Binding<Conversation?>,
                            onDelete: @escaping (Conversation) -> Void) -> some View {
        sheet(item: target) { conversation in
            DeleteConfirmationSheet(title: ConversationListPresentation.deleteTitle,
                                    name: conversation.title ?? "새 대화",
                                    message: ConversationListPresentation.deleteMessage) { onDelete(conversation) }
        }
    }

    /// 선택한 대화 여러 개를 지울 때의 확인 시트(대화 이름 줄 없음).
    func bulkDeleteConfirmation(isPresented: Binding<Bool>, count: Int,
                                onDelete: @escaping () -> Void) -> some View {
        sheet(isPresented: isPresented) {
            DeleteConfirmationSheet(title: ConversationListPresentation.bulkDeleteTitle(count), name: nil,
                                    message: ConversationListPresentation.bulkDeleteMessage, onDelete: onDelete)
        }
    }
}

extension View {
    func conversationRowActions(_ conversation: Conversation, mode: ConversationRowMode,
                                state: Binding<ConversationActionState>,
                                onChanged: @escaping (Conversation) -> Void = { _ in },
                                onSelect: ((Conversation) -> Void)? = nil) -> some View {
        modifier(ConversationRowActions(conversation: conversation, mode: mode, state: state,
                                        onChanged: onChanged, onSelect: onSelect))
    }

    func conversationDialogs(_ state: Binding<ConversationActionState>, fromArchive: Bool = false,
                             onDeleted: @escaping (Conversation) -> Void = { _ in }) -> some View {
        modifier(ConversationDialogs(state: state, fromArchive: fromArchive, onDeleted: onDeleted))
    }
}

/// 변경(이름·고정·보관·삭제) 실패 안내. 3초 보이고 사라진다.
struct MutationErrorBanner: View {
    @Environment(ChatStore.self) private var store

    var body: some View {
        if let message = store.lastMutationError {
            Label(message, systemImage: "exclamationmark.triangle")
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .foregroundStyle(Theme.warn)
                .background(Theme.warn.opacity(0.15))
                .accessibilityIdentifier("mutationErrorBanner")
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    store.clearMutationError()
                }
        } else if let message = store.lastSuccessNotice {
            Label(message, systemImage: "checkmark.circle")
                .font(.footnote.weight(.medium))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .foregroundStyle(Theme.accent)
                .background(Theme.surface)
                .accessibilityIdentifier("mutationSuccessBanner")
                .task(id: message) {
                    try? await Task.sleep(for: .seconds(3))
                    guard !Task.isCancelled else { return }
                    store.clearMutationError()
                }
        }
    }
}

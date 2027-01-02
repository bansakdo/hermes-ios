// 구현 목적: 한 대화의 말풍선 화면과 입력창. chatId가 nil이면 새 대화이고, 첫 메시지가 성공하면 서버가 준 chat_id로 바뀐다.
import QuickLook
import SwiftUI

struct ChatView: View {
    @Environment(ChatStore.self) private var store
    @State private var chatId: String?
    @State private var draft = ""
    @State private var attachments: [DraftAttachment] = []
    @State private var preparingAttachments = 0
    @State private var editingPhoto: PhotoEditRequest?
    /// QuickLook으로 열 첨부(임시 폴더로 받은 파일).
    @State private var previewURL: URL?
    @State private var dictation = Dictation()
    @State private var draftBeforeDictation: String?
    @State private var showMicDenied = false
    @State private var dictationAlert: String?
    /// 받아쓰기가 draft에 마지막으로 쓴 값. 이것과 다른 draft는 사용자가 직접 고친 것이다.
    @State private var lastDictatedDraft: String?
    @State private var routeBanner: (notice: RouteNotice, messageId: String)?
    @State private var routeUndoing = false
    @State private var routeBannerDismissal: Task<Void, Never>?
    /// 방금 답한 ask: 스토어가 지우기 전까지 알림이 다시 뜨지 않게 한다.
    @State private var answeringAsk: String?
    /// 새 대화에서 고른 프로필과 모델·추론 강도. 첫 메시지와 함께 가서 그 대화에 고정된다.
    @State private var newChat = NewChatChoice()
    /// 이 화면이 지켜본 마지막 턴의 접기 단계(최종 답변이 나오기 시작할 때 묶음을 접고 답을 보인다).
    @State private var liveFold: TurnGrouping.LiveFold?
    @State private var foldTask: Task<Void, Never>?
    /// 직전 화면의 liveTurnShape. 같은 턴 안에서 접힘 모양이 바뀔 때(Bool→Bool)만 애니메이션한다.
    @State private var previousLiveShape: Bool?
    /// 직전 화면의 liveFold·expandedTurns: 같은 턴의 접기 단계가 바뀌거나 묶음을 손으로 펼치고 접을 때 애니메이션한다.
    @State private var previousFold: TurnGrouping.LiveFold?
    @State private var previousExpanded: Set<String> = []
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var typeSize
    /// 넓은 화면 두 칸의 오른쪽 칸이면 대화 내용·입력창 최대 폭(가운데 맞춤). 한 칸 화면은 nil(제한 없음).
    @Environment(\.chatReadableWidth) private var readableWidth
    /// Duo 안쪽 화면 세로의 오른쪽 칸 맨 아래 화면이면 제목 줄 왼쪽의 `채팅 목록` 원 동작(ChatListTitleRow).
    @Environment(\.chatListButtonAction) private var listButtonAction
    @Environment(InboxStore.self) private var inbox
    @Environment(RoomStore.self) private var rooms
    @Environment(AppSettings.self) private var settings
    @Environment(AppNavigation.self) private var navigation
    @Environment(SpeechReader.self) private var speech
    @Environment(VoiceCallController.self) private var calls
    /// 이 화면이 연 통화를 알아보는 표. 새 대화에서 연 통화가 대화를 만들면 이 화면이 그 대화로 바뀐다.
    @State private var callToken = UUID()
    @Environment(\.openURL) private var openURL
    /// 셀 안 행에 다시 넣는 환경(ToolCallCard의 터미널 메뉴).
    @Environment(TerminalPresenter.self) private var terminal: TerminalPresenter?
    @State private var editingTitle = false
    @State private var titleDraft = ""
    /// 편집을 시작할 때의 제목. ✓에서 초안이 이것과 같으면(고치지 않았으면) 저장하지 않는다.
    @State private var titleAtEditStart = ""
    @State private var deleting: Conversation?
    @State private var showGroupInfo = false
    /// `다른 프로필로 이어 가기` 시트.
    @State private var showHandoff = false
    /// `고치기`를 눌러 입력창에서 수정 의견을 받는 계획 카드(prompt id).
    @State private var revisingPlan: String?
    /// 화면 너비. 제목 편집칸 너비를 정한다(.principal 항목은 maxWidth: .infinity로 늘어나지 않는다).
    @State private var viewWidth: CGFloat = 0
    /// 좌우 안전 영역(가로 여백). 세로 옆 레일 레이아웃(iPhone Duo) 판별에 쓴다.
    @State private var sideInsets = (leading: CGFloat(0), trailing: CGFloat(0))
    @State private var viewHeight: CGFloat = 0
    @State private var frozenTitle: String?
    @FocusState private var titleFocused: Bool
    @FocusState private var composerFocused: Bool
    /// 새 대화 화면이 한 번 나타났는지(처음 나타날 때만 저절로 키보드를 연다).
    @State private var didEnterNewChat = false
    /// 화면에 보이는 동안만 `손대지 않은 새 대화` 상태를 AppNavigation에 알린다(아래 깔린 화면이 덮어쓰지 않게).
    @State private var visible = false
    /// 검색 결과에서 열었을 때 이동할 메시지. 한 번만 이동한다.
    private let focusMessageId: String?
    @State private var focusHandled = false
    /// 검색 이동이 창을 정했다(loadAround가 끝났다: 찾음·못 찾음·취소). 그 전에는 이 화면이 대화를 따로 열지 않는다.
    @State private var focusSettled = false
    /// 떠날 때 창을 줄이며 보던 메시지가 잘려 나갔거나 창을 지웠는데, 검색 이동이 아직 창을 정하지 않아 그 자리에서
    /// 목록을 맨 아래로 세우지 못했다: 돌아와 이동을 마친 뒤 여는 자리에서 세운다.
    @State private var reopensAtLatest = false
    /// 떠나는 자리에서 이미 목록을 맨 아래로 세웠다(opened). 돌아와 .task의 await들을 지난 뒤 다시 부르지 않는다:
    /// 그 사이 사용자가 올려 본 자리를 끌어내리지 않게.
    @State private var openedOnLeave = false
    /// `↓`로 창을 최신 페이지로 바꾸는 중(다시 눌러도 또 받지 않는다).
    @State private var jumpingToLatest = false
    @State private var highlightedId: String?
    /// 펼친 턴 묶음(TurnActivity.id). 화면이 떠 있는 동안만 기억한다(다시 열면 접힘).
    @State private var expandedTurns: Set<String> = []
    /// 펼친 편지함 리포트 카드(메시지 id). LazyVStack이 행을 다시 만들어도 펼침이 유지되게 화면이 들고 있다.
    @State private var expandedReports: Set<String> = []
    /// 셀 안 카드의 펼침·적던 글(도구 카드·생각 과정·승인 카드). 목록이 셀을 다시 써도 남게 화면이 든다.
    @State private var rowMemory = ChatRowMemory()
    @State private var focusNotice: String?
    /// 텍스트 선택 시트에 띄운 메시지(말풍선 길게 누르기 메뉴의 `텍스트 선택`).
    @State private var selectingMessage: ChatMessage?
    @State private var showScrollToBottom = false
    /// 목록(UICollectionView)으로 가는 명령: 보내기·`맨 아래로`·검색 이동.
    @State private var listCommands = ChatListCommands()
    /// 목록 위·아래에 얹힌 SwiftUI 막대 높이(위 알림 띠, 아래 입력창). 목록이 인셋에 더한다.
    @State private var listBars = EdgeInsets()
    /// 음성 통화 버튼을 눌렀을 때(통화를 여는 쪽이 넘긴다).
    private let onStartCall: (VoiceCallStart) -> Void
    /// 홈 알약·마이크가 연 화면: 보관·삭제 뒤 나가면 홈 탭으로 간다(뒤로는 AppNavigation이 경로를 보고 홈으로 보낸다).
    private let backGoesHome: Bool

    init(chatId: String?, focusMessageId: String? = nil, backGoesHome: Bool = false,
         onStartCall: @escaping (VoiceCallStart) -> Void) {
        _chatId = State(initialValue: chatId)
        self.focusMessageId = focusMessageId
        self.backGoesHome = backGoesHome
        self.onStartCall = onStartCall
    }

    private var items: [ChatMessage] { store.messages[chatId ?? ChatStore.draftChatId] ?? [] }

    /// 입력창 초안의 자리(AppNavigation이 든다): 폭이 바뀌어 이 화면을 새로 만들어도 글·첨부가 남는다.
    private var draftKey: ComposerDraftKey { chatId.map { .chat($0) } ?? .newChat(fromHome: backGoesHome) }
    private var composerDraft: ComposerDraft {
        ComposerDraft(text: draft, attachments: attachments, choice: chatId == nil ? newChat : NewChatChoice())
    }

    private var title: String {
        if isSecret { return "시크릿 대화" }
        return frozenTitle ?? conversation?.title ?? chatId.flatMap { store.searchTitles[$0] } ?? "새 대화"
    }

    /// 새 대화 화면의 경로 값(채팅 탭에서 열었으면 `.new`, 홈에서 열었으면 `.fromHome(.new)`).
    private var newChatRoute: ChatRoute { backGoesHome ? .fromHome(.new) : .new }

    /// 시크릿 대화이거나 시크릿으로 켠 새 대화 화면. 어둡게, 안내를 붙이고, 대화를 남기거나 옮기는 메뉴를 숨긴다.
    private var isSecret: Bool {
        chatId.map { store.isSecret($0) } ?? navigation.isSecretNewChat(newChatRoute)
    }

    /// `시크릿` 전환은 첫 메시지를 보내기 전까지만 둔다(보낸 뒤에는 ✕로 끝낸다).
    private var canToggleSecret: Bool { chatId == nil && items.isEmpty }

    /// 화면 바탕: 시크릿은 한 단계 어둡다.
    private var screenBackground: Color { isSecret ? Theme.secretBg : Theme.bg }

    /// 목록에 있는 이 대화. 새 대화나 보관함에서 연 대화는 없어서 제목 편집·메뉴를 숨긴다.
    private var conversation: Conversation? {
        chatId.flatMap { store.conversation($0) }
    }

    /// 그룹 대화면 그 구성(아니면 nil).
    private var groupInfo: GroupInfo? { conversation?.isGroup == true ? conversation?.group : nil }
    private var isGroup: Bool { groupInfo != nil }
    private var groupNames: [String: String] { GroupPresentation.names(store.profiles) }

    /// 답을 기다리는 ask(스토어가 들고 있다). 보낸 화면을 떠났어도 새 대화 화면이면 어디서든 띄운다.
    private var pendingAsk: (candidate: RouteCandidate, localId: String)? {
        guard chatId == nil else { return nil }
        for m in items where m.id != answeringAsk {
            if let candidate = store.pendingAsks[m.id] { return (candidate, m.id) }
        }
        return nil
    }

    /// 답을 기다리는 프로필 질문(스토어가 들고 있다). 주제 질문과 같이 새 대화 화면이면 어디서든 띄운다.
    private var pendingProfileAsk: (candidates: [String], localId: String)? {
        guard chatId == nil else { return nil }
        for m in items where m.id != answeringAsk {
            if let names = store.pendingProfileAsks[m.id] { return (names, m.id) }
        }
        return nil
    }

    /// 이 대화의 프로필(기본이 아닐 때만). 옛 서버는 보내지 않아 nil이다.
    private var conversationProfile: String? {
        guard let profile = conversation?.profile, profile != "default" else { return nil }
        return profile
    }

    /// 프로필을 쓸 수 없는 대화(꺼짐·없음)의 안내 문구. 쓸 수 있으면 nil(읽기 전용 아님).
    private var unavailableText: String? {
        guard let chatId else { return nil }
        return ProfileChat.unavailableText(store.profileAvailability(chatId))
    }

    /// 음성 통화 버튼을 둘 수 있는 프로필인지(모르면 숨김). 새 대화는 고른 프로필을 지금 고를 수 있을 때.
    private var callProfileAvailable: Bool {
        guard let chatId else { return ProfileChat.canCall(newChatSelection: newChat.profile, profiles: store.profiles) }
        let conversation = store.conversation(chatId)
        return ProfileChat.canCall(conversationKnown: conversation != nil, profile: conversation?.profile,
                                   profiles: store.profiles, loaded: store.profilesLoaded)
    }

    /// 새 대화의 첫 메시지가 아직 가는 중이면 두 번째 대화가 생기지 않게 막는다.
    private var canSend: Bool {
        let draftInFlight = chatId == nil && items.contains { $0.isLocal && $0.status != .failed }
        return hasContent && !draftInFlight
    }

    /// 그룹은 요청 상태(진행 중·계획 확인 대기·실행 중)가 곧 답변 중이다: 입력창에 멈추기가 나온다.
    private var answering: Bool { GroupPresentation.isActive(groupInfo) || (chatId.map { store.isAnswering($0) } ?? false) }
    private var canStop: Bool { GroupPresentation.isActive(groupInfo) || (chatId.map { store.canStop($0) } ?? false) }

    /// 턴 묶음 목록. 방금 보낸 내 메시지 때문이 아니라 앞 턴이 아직 진행 중일 때만 마지막 턴을 펼쳐 둔다.
    /// 잇단 도구 메시지는 한 줄(ToolRun)로 모은다: 답변 중 맨 아래 묶음은 지금 하는 일, 그 밖에는 `도구 N개` 요약.
    private var listItems: [ChatListItem] {
        // 그룹은 작성자가 여럿이라 한 턴으로 접지 않는다: 진행자·멤버의 줄이 모두 보인다.
        let turns = isGroup ? items.map { ChatListItem.message($0, hideReasoning: false) }
            : TurnGrouping.items(messages: items, answering: turnAnswering, waiting: turnWaiting, live: liveFold)
        let typing = chatId.map { store.showsTyping($0) } ?? false
        // 그룹은 요청이 진행 중이면(멤버가 도구 사이에서 일하는 동안) 답변 중이다.
        let groupActive = isGroup && GroupPresentation.isActive(groupInfo)
        return ToolActivity.items(turns, active: turnAnswering || typing || groupActive, isGroup: isGroup)
    }

    /// 창이 최신에 붙지 않았으면(hasNewer) 창의 마지막 턴은 진행 중인 턴이 아니다(진행 중인 답은 창 아래 밖에 있다).
    private var turnAnswering: Bool {
        chatId.map { !store.hasNewer($0) && store.isAnswering($0, ignoringLocal: true) } ?? false
    }

    /// 서버가 지금 이 대화의 턴을 처리 중이라고 알린다(입력 중 틱·열린 턴). 첫 도구 전 `생각 중` 줄은 이때만 보인다.
    private var turnWaiting: Bool { chatId.map { store.showsTyping($0) || store.isTurnOpen($0) } ?? false }

    private var lastTurn: TurnGrouping.LastTurn? {
        TurnGrouping.lastTurn(messages: items, answering: turnAnswering, waiting: turnWaiting)
    }

    /// 접기 애니메이션 길이. 이만큼 지난 뒤 최종 답변을 보인다(그동안 온 글은 스토어에 쌓여 있다).
    private static let foldDuration: Double = 0.35

    /// 지켜본 마지막 턴이 접히는 모양인지(그 외 턴·기록에서 읽은 턴은 nil). 같은 턴 안에서 이 값이 바뀌는 갱신만
    /// 애니메이션한다: 답이 나오기 시작할 때(접기 전 단계라 화면은 그대로)와, 중간 답 뒤 도구가 시작돼 다시 펼칠 때.
    /// 내 메시지가 들어와 턴이 바뀌는 갱신(nil이 끼는 변화)은 애니메이션하지 않는다.
    private var liveTurnShape: Bool? {
        guard let lastTurn, liveFold?.turnId == lastTurn.id else { return nil }
        return lastTurn.collapses
    }

    /// 이번 칸 목록을 목록이 0.35초 easeInOut으로 적용할지(§3.7): 같은 턴 안에서 접힘 모양이나 접기 단계가 바뀌었거나,
    /// 묶음을 손으로 펼치거나 접었다. 턴이 바뀌는 갱신(nil이 끼는 변화)·검색 이동의 펼침은 애니메이션하지 않는다.
    /// 직전 값(previous*)은 onChange가 다음 차례에 맞추므로, 바뀐 그 화면에서만 true다.
    private var animatesFold: Bool {
        guard !reduceMotion else { return false }
        let shape = previousLiveShape != nil && liveTurnShape != nil && previousLiveShape != liveTurnShape
        let step = previousFold != nil && liveFold?.turnId == previousFold?.turnId && liveFold != previousFold
        return shape || step || expandedTurns != previousExpanded
    }

    /// 마지막 턴의 모양이 바뀔 때: 펼친 턴은 지켜보고(접기 단계 처음으로), 지켜보던 턴이 접히는 모양이 되면
    /// 묶음을 접은 뒤 최종 답변을 보인다. 처음부터 접힌 턴(기록)은 애니메이션 없이 그대로 둔다.
    private func followLastTurn(_ turn: TurnGrouping.LastTurn?) {
        guard let turn else { foldTask?.cancel(); liveFold = nil; return }
        guard turn.collapses else {
            foldTask?.cancel()
            liveFold = TurnGrouping.LiveFold(turnId: turn.id, shownFinalId: turn.finalId)  // 펼친 모양: 마지막 답이 보인다
            return
        }
        guard var fold = liveFold, fold.turnId == turn.id, !fold.folded else { return }
        fold.folded = true
        foldTask?.cancel()
        // 단계마다 칸 목록이 바뀌고, 목록이 그 적용을 애니메이션한다(animatesFold).
        if reduceMotion || fold.shownFinalId == turn.finalId {
            // 이미 보이던 답은 숨기지 않고 묶음만 접는다. Reduce Motion이면 애니메이션 없이 바로 끝 상태로 간다.
            fold.revealed = true
            liveFold = fold
            return
        }
        liveFold = fold
        foldTask = Task {
            try? await Task.sleep(for: .seconds(Self.foldDuration))
            guard !Task.isCancelled, liveFold?.turnId == turn.id else { return }
            liveFold?.revealed = true
        }
    }

    private func stopFollowing() {
        foldTask?.cancel()
        liveFold = nil
    }

    var body: some View {
        messageArea
        .safeAreaInset(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                OfflineBanner(connection: store.connection)
                MutationErrorBanner()
                if isSecret { SecretChatNoticeBar() }
                if let notice = calls.notice { focusNoticePill(notice) }
                if let notice = focusNotice { focusNoticePill(notice) }
                if let banner = routeBanner {
                    switch banner.notice {
                    case .topic(let candidate): routeBannerView(candidate, messageId: banner.messageId)
                    case .profile(let profile):
                        ProfileRouteBanner(profile: profile, undoing: routeUndoing) { undoRoute(banner.messageId) }
                    }
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if listBars.top != $0 { listBars.top = $0 } }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            Group {
                if let unavailableText { ProfileUnavailableBar(text: unavailableText) } else { composer }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { if listBars.bottom != $0 { listBars.bottom = $0 } }
        }
        .quickLookPreview($previewURL)
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(editingTitle)
        .toolbar { titleToolbar }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewWidth = $0 }
        .onGeometryChange(for: [CGFloat].self) { [$0.safeAreaInsets.leading, $0.safeAreaInsets.trailing] } action: {
            sideInsets = (leading: $0[0], trailing: $0[1])
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { viewHeight = $0 }
        .deleteConfirmation($deleting) { _ in deleteConversation() }
        .modifier(GroupChatSheets(showInfo: $showGroupInfo, revisingPlan: $revisingPlan,
                                  conversation: conversation, onDeleted: { popToList() }))
        .modifier(HandoffSheetModifier(isPresented: $showHandoff, conversation: conversation) { handedOff($0) })
        .task(id: chatId) {
            // 홈에서 온 보내기 요청은 대상 화면이 한 번만, 대화를 열기 전에 바로 가져가 보낸다(화면 수명과 무관하게 끝까지 간다).
            navigation.startPendingSend(forChat: chatId, on: store) { handle($0) }
            // 새 대화 화면은 나타날 때마다 홈의 요청을 꺼내 비운다: 홈 마이크면 받아쓰기, 알약이나 처음 열림이면 키보드.
            if chatId == nil {
                let entry = navigation.enterNewChat(firstAppear: !didEnterNewChat,
                                                    asking: pendingAsk != nil || pendingProfileAsk != nil)
                didEnterNewChat = true
                navigation.newChatPristine = pristineNewChat
                switch entry {
                case .dictate: startDictation(focusOnDenied: true)
                case .focus: composerFocused = true
                case .none: break
                }
            }
            // 새 대화 칩·대화의 프로필 표시와 꺼짐·없음 판단에 쓴다(프로필 대화는 열 때마다 새로 받는다).
            if !store.profilesLoaded || conversationProfile != nil { await store.loadProfiles() }
            guard let chatId else { return }
            // 검색·편지함에서 연 보관 대화는 목록에 없다: 보관 목록을 받아 제목과 ··· 메뉴를 보인다.
            if store.conversation(chatId) == nil, !store.isSecret(chatId) { _ = await store.archived() }
            // 검색 결과로 이동할 때는 focusIfNeeded(loadAround)가 대화를 연다: 그것이 창을 정하기 전에 여기서 열면
            // 늦게 온 최신 페이지가 찾아 둔 창을 덮는다. 이동을 마친 뒤 떠났다 돌아오면(떠날 때 최신에 붙지 않은 창은
            // 지워진다) 여느 대화처럼 최신부터 연다. 창이 없거나 보던 메시지가 잘려 나갔으면 목록도 맨 아래부터 선다
            // (남은 행이 없으면 목록이 옛 자리를 몰라 아무 데나 선다).
            if focusMessageId == nil || focusSettled {
                // 처음 열기(창 없음)와, 떠날 때 세우지 못한 경우만 여기서 세운다.
                if !openedOnLeave && (store.window(for: chatId) == nil || reopensAtLatest) { listCommands.opened() }
                reopensAtLatest = false
                openedOnLeave = false
                await store.open(chatId)
            }
        }
        .onAppear {
            visible = true
            // 폭이 바뀌어(한 칸 ⇄ 두 칸) 새로 만든 화면이면 앞 화면이 남긴 초안을 이어 쓴다.
            // 이 화면에 이미 있으면 그것을 다시 남긴다: 위에 열었던 다른 새 대화 화면이 같은 자리를 비웠거나 바꿨을 수 있다.
            if !composerDraft.isEmpty {
                navigation.saveComposerDraft(composerDraft, for: draftKey)
            } else if let saved = navigation.composerDraft(for: draftKey) {
                draft = saved.text
                attachments = saved.attachments
                if chatId == nil { newChat = saved.choice }
            }
        }
        // 시크릿 초안도 메모리(AppNavigation)에만 두고, 떠나면 AppNavigation이 함께 버린다(디스크에 쓰지 않는다).
        .onChange(of: composerDraft) { _, value in navigation.saveComposerDraft(value, for: draftKey) }
        // 새 대화 화면이 대화가 됐거나(첫 메시지·통화) 되돌리기로 대화가 바뀌면 경로도 그 대화를 가리키게 한다(두 칸 선택 표시·＋).
        .onChange(of: chatId) { old, new in
            // 고른 프로필·모델은 이 대화에 고정됐다: 다음 새 대화가 물려받지 않게 새 대화 자리의 초안을 비운다.
            if old == nil { navigation.saveComposerDraft(ComposerDraft(text: ""), for: .newChat(fromHome: backGoesHome)) }
            if let new, old != new { navigation.screenChatChanged(from: old, to: new, backGoesHome: backGoesHome) }
        }
        .onDisappear {
            visible = false
            // 떠나면 창을 최신 한 페이지로 줄인다(최신에 붙지 않은 창은 지운다: 다음에 열면 최신부터).
            // 음성 통화가 이 대화를 쓰는 중이면 스토어가 그대로 둔다.
            // 창을 지웠거나 보던 메시지가 잘렸으면 목록을 바로 맨 아래로 세운다: 다시 보일 때 첫 화면이 이미 최신 끝이다.
            // 검색 이동이 아직 창을 정하지 않았으면(.opened가 고정한 이동을 풀므로) 돌아와 이동을 마친 뒤 세운다.
            if let chatId, store.shrinkOnLeave(chatId, seen: listCommands.trimAnchor()?.anchorId) {
                if focusMessageId == nil || focusSettled {
                    listCommands.opened()
                    openedOnLeave = true
                } else {
                    reopensAtLatest = true
                }
            }
        }
        .onChange(of: pristineNewChat) { _, pristine in if visible { navigation.newChatPristine = pristine } }
        .onChange(of: lastTurn) { _, turn in followLastTurn(turn) }
        .onChange(of: liveTurnShape) { _, shape in previousLiveShape = shape }
        .onChange(of: liveFold) { _, fold in previousFold = fold }
        .onChange(of: expandedTurns) { _, turns in previousExpanded = turns }
        // 이 새 대화 화면에서 연 통화의 첫 말이 대화를 만들었다(자동 연결이면 기존 대화): 이 화면이 그 대화가 된다.
        // 끝난 통화도 shownSession에 남으므로, 첫 말이 가는 중에 끝내도 대화가 생기면 이 화면이 그 대화로 바뀐다.
        .onChange(of: calls.shownSession?.chatId) { _, newId in
            guard chatId == nil, let newId, calls.shownSession?.request.origin == callToken else { return }
            chatId = newId
        }
        .onAppear { followLastTurn(lastTurn) }
        .onDisappear { stopFollowing() }
        .onChange(of: chatId) { _, _ in stopFollowing(); followLastTurn(lastTurn) }
        .onChange(of: dictation.transcript) { _, text in
            // 녹음이 자동으로 끝난 뒤 도착한 마지막 결과도 반영한다. 전송·화면 이탈 후에는 base가 nil이라 무시된다.
            guard let base = draftBeforeDictation else { return }
            let merged = Dictation.merge(base, text)
            lastDictatedDraft = merged
            draft = merged
        }
        .onChange(of: draft) { _, text in
            // 녹음 중 사용자가 직접 고치면 받아쓰기를 멈추고 고친 내용을 지킨다(받아쓰기 자신이 쓴 값은 제외).
            guard dictation.isRecording, draftBeforeDictation != nil, text != lastDictatedDraft else { return }
            draftBeforeDictation = nil
            dictation.cancel()
        }
        .onChange(of: dictation.failureCount) { _, _ in
            dictationAlert = "받아쓰기 중단됨"
        }
        // 받아쓰기 알림(권한 없음·시작 실패·중단)을 닫으면 키보드로 이어 쓰게 입력창에 초점을 둔다.
        .onChange(of: showMicDenied) { _, shown in if !shown { composerFocused = true } }
        .onChange(of: dictationAlert) { old, new in if old != nil, new == nil { composerFocused = true } }
        .onDisappear {
            draftBeforeDictation = nil
            dictation.cancel()
        }
        .alert("'\(pendingAsk.map { routeTitle($0.candidate) } ?? "이전 대화")' 대화로 이어갈까요?",
               // 닫기는 버튼(confirm)만: 취소가 없고, 답하기 전에 지우면 draft가 잠긴 채 남는다.
               isPresented: Binding(get: { pendingAsk != nil }, set: { _ in }),
               presenting: pendingAsk?.localId) { localId in
            if let candidate = pendingAsk?.candidate {
                Button("이어가기") { confirm(localId, continueIn: candidate.chatId) }
                Button("새 대화") { confirm(localId, continueIn: nil) }
            }
        }
        .sheet(item: $selectingMessage) { message in
            MessageTextSheet(message: message).presentationBackground(Theme.bg)
        }
        .sheet(isPresented: Binding(get: { pendingProfileAsk != nil }, set: { _ in })) {
            if let ask = pendingProfileAsk {
                ProfileAskSheet(candidates: ask.candidates) { confirmProfile(ask.localId, profile: $0) }
                    .presentationDetents([.height(ProfileAskSheet.height(for: ask.candidates.count))])
                    .presentationBackground(Theme.bg)
            }
        }
        .alert(dictationAlert ?? "", isPresented: Binding(
            get: { dictationAlert != nil },
            set: { if !$0 { dictationAlert = nil } }
        )) {
            Button("확인", role: .cancel) {}
        } message: {
            Text("잠시 후 다시 시도 필요")
        }
        .alert("마이크 권한 필요", isPresented: $showMicDenied) {
            Button("설정 열기") {
                if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("설정에서 마이크·음성 인식 허용 필요")
        }
    }

    /// 대화 목록과 그 위에 뜨는 `맨 아래로`·새 대화 빈 상태.
    private var messageArea: some View {
        // 목록은 내비 막대·입력창 밑까지 깔리고(인셋은 목록이 직접 정한다), 버튼·빈 상태는 안전 영역 안에 둔다.
        Color.clear
        .overlay {
            ChatMessageList(rows: rowModels, rowContent: { AnyView(ChatRowView(model: $0, actions: rowActions)) },
                            environment: rowEnvironment, commands: listCommands, bars: listBars,
                            hasNewer: chatId.map { store.hasNewer($0) } ?? false,
                            maxContentWidth: readableWidth,
                            animateNextApply: animatesFold,
                            onFollowChange: { setScrollToBottom($0) },
                            onNearTop: { loadOlder() },
                            onNearBottom: { loadNewer() },
                            onSettled: { anchorId, following in
                                // 사용자가 둔 자리인데 보던 행을 모르면 자르지 않는다.
                                guard let chatId, following || anchorId != nil else { return }
                                store.trim(chatId, keepingAround: anchorId, following: following)
                            })
                .ignoresSafeArea(.container, edges: .vertical)
        }
        .background(screenBackground)
        #if DEBUG
        .overlay(alignment: .topLeading) { if Self.showsWindowInfo { windowInfo } }
        #endif
        .overlay(alignment: .bottom) {
            if showScrollToBottom {
                ScrollToBottomButton { scrollToBottom() }
                    .padding(.bottom, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.8)))
            }
        }
        .overlay {
            // 새 대화의 빈 상태: 최근 대화가 있으면 입력창 바로 위에 `이어서 하기` 목록, 없으면 안내.
            if items.isEmpty && chatId == nil {
                let recents = NewChatRecents.pick(store.conversations)
                if isSecret {
                    SecretChatEmptyState()
                } else if recents.isEmpty {
                    ContentUnavailableView("새 대화", systemImage: "bubble.left",
                                           description: Text("Hermes에게 보낼 메시지를 적어 보세요.\n\(NewChatRecents.secretHint)"))
                        .foregroundStyle(Theme.muted)
                } else {
                    NewChatRecentsView(recents: recents) { id in
                        // 글·첨부(준비 중 포함)·고른 프로필·모델이 있으면 새 대화 화면을 아래에 남긴다.
                        navigation.continueConversation(id, keepingDraft: hasContent || preparingAttachments > 0 || newChat != NewChatChoice())
                    }
                    .chatReadableWidth(readableWidth)
                }
            }
        }
        .task(id: chatId) { await focusIfNeeded() }
    }

    /// 목록 칸 값: 턴 묶음 목록 + 맨 위 `이전 메시지 더 보기` + 입력 중 표시 + 칸별 화면 상태(강조·펼침·고치기).
    private var rowModels: [ChatRowModel] {
        let context = ChatRowContext(isGroup: isGroup, groupNames: isGroup ? groupNames : [:],
                                     canRetry: unavailableText == nil, canReadAloud: !calls.locksAudioFeatures,
                                     handoffSummarizing: ProfileHandoff.summarizing(items))
        return ChatRowModel.rows(items: listItems,
                                 hasOlder: chatId.map { store.hasOlder($0) } ?? false,
                                 loadingOlder: chatId.map { store.loadingOlder.contains($0) } ?? false,
                                 hasNewer: chatId.map { store.hasNewer($0) } ?? false,
                                 loadingNewer: chatId.map { store.loadingNewer.contains($0) } ?? false,
                                 typing: chatId.map { store.showsTyping($0) } ?? false,
                                 highlightedId: highlightedId, expandedTurns: expandedTurns, expandedReports: expandedReports,
                                 revisingPlan: revisingPlan, context: context)
    }

    private var rowEnvironment: ChatRowEnvironment {
        ChatRowEnvironment(store: store, inbox: inbox, navigation: navigation, terminal: terminal, speech: speech,
                           calls: calls, memory: rowMemory, openURL: openURL)
    }

    /// 행이 부르는 동작. 화면 상태(@State)를 바꾸는 것도 여기서만 한다.
    private var rowActions: ChatRowActions {
        ChatRowActions(
            retry: { retry($0) },
            toggleReport: { id in
                if expandedReports.contains(id) { expandedReports.remove(id) } else { expandedReports.insert(id) }
            },
            cancelQueued: { id in Task { _ = await store.cancelQueued(id) } },
            openAttachment: openAttachment,
            copy: { copyMessage($0) },
            select: { selectingMessage = $0 },
            read: { read($0) },
            toggleTurn: { toggleTurn($0) },
            openWaitingPrompt: { openWaitingPrompt($0) },
            revisePlan: { id in
                revisingPlan = id
                composerFocused = true
            },
            openLink: { navigation.openChat($0) },
            loadOlder: { loadOlder() },
            loadNewer: { loadNewer() })
    }

    /// 창 위·아래 한 페이지(목록의 미리 받기와 맨 위·아래 버튼). 붙인 같은 차례에 목록이 보는 메시지를 기준으로 먼 쪽을 자른다.
    private func loadOlder() {
        guard let chatId else { return }
        let commands = listCommands
        Task { await store.loadOlder(chatId, trimmingAround: { commands.trimAnchor() }) }
    }

    private func loadNewer() {
        guard let chatId else { return }
        let commands = listCommands
        Task { await store.loadNewer(chatId, trimmingAround: { commands.trimAnchor() }) }
    }

    /// `맨 아래로`(§3.6): 창이 최신에 붙어 있으면 목록이 맨 아래로 내려간다. 아니면(hasNewer) 창을 최신 페이지로 바꾸고,
    /// 바뀐 그 차례에 목록에 따라가라고 해 새 창이 처음부터 맨 아래에 보인다. 받는 사이 사용자가 끌기 시작했으면 따라가지
    /// 않고, 최신 페이지를 받지 못하면 보던 자리에 그대로 둔다. 받는 중에 다시 눌러도 또 받지 않는다.
    private func scrollToBottom() {
        guard let chatId, store.hasNewer(chatId) else {
            listCommands.scrollToBottom(animated: !reduceMotion)
            return
        }
        guard !jumpingToLatest else { return }
        jumpingToLatest = true
        let commands = listCommands
        commands.armFollow()
        Task {
            if await !store.jumpToLatest(chatId, onReplaced: { commands.followNextRows() }) { commands.cancelFollow() }
            jumpingToLatest = false
        }
    }

    #if DEBUG
    /// UI 테스트 전용(가짜 서버로 띄운 DEBUG 앱): 창에 든 메시지 수. 값 `n=<개수>`.
    private static let showsWindowInfo = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] != nil

    private var windowInfo: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .accessibilityElement()
            .accessibilityLabel("창")
            .accessibilityValue("n=\(items.count)")
            .accessibilityIdentifier("chat.windowInfo")
            .allowsHitTesting(false)
    }
    #endif

    /// `<멤버> 승인 대기` 줄을 누르면 그 승인 카드의 편지함 항목으로 간다(레인 대화는 숨겨져 있다).
    private func openWaitingPrompt(_ promptId: String) {
        guard let item = inbox.items.first(where: { $0.prompt?.id == promptId }) else { return }
        navigation.openInboxItem(item.id)
    }

    /// 묶음을 손으로 펼치거나 접는다(목록이 그 적용을 애니메이션한다: animatesFold).
    private func toggleTurn(_ id: String) {
        if expandedTurns.contains(id) { expandedTurns.remove(id) } else { expandedTurns.insert(id) }
    }

    private func setScrollToBottom(_ shows: Bool) {
        guard shows != showScrollToBottom else { return }
        if reduceMotion { showScrollToBottom = shows } else { withAnimation(.easeOut(duration: 0.2)) { showScrollToBottom = shows } }
    }

    // MARK: - 검색 결과로 이동

    /// 검색 결과에서 열렸으면(§3.8): 따라가기를 멈추고 → 창을 그 메시지 주변으로 바꾸고(loadAround) → 접힌 묶음 안이면 펼치고 →
    /// 목록이 그 칸을 가운데로 둔다(최대 2번 맞춤, 화면보다 큰 묶음은 위끝 맞춤) → 1.5초 강조. 못 찾으면 최신 끝으로 돌아간다.
    private func focusIfNeeded() async {
        guard let target = focusMessageId, let chatId, !focusHandled else { return }
        focusHandled = true
        listCommands.beginJump()
        let found = await store.loadAround(messageId: target, in: chatId)
        focusSettled = true
        guard !Task.isCancelled else { return }
        guard found else {
            listCommands.scrollToBottom(animated: false)
            await showNotice("메시지 찾을 수 없음")
            return
        }
        let list = listItems
        let group = list.lazy.compactMap { item -> TurnActivity? in
            if case let .activity(a) = item, a.messages.contains(where: { $0.id == target }) { return a }
            return nil
        }.first
        // 도구 묶음 줄 안이면 그 목록을 펼친다(목록 줄이 강조된다).
        for case let .tools(run) in list where run.messages.contains(where: { $0.id == target }) {
            rowMemory.expand(ChatRowMemory.runKey(run.id))
        }
        if let group, !expandedTurns.contains(group.id) {
            expandedTurns.insert(group.id)
            previousExpanded = expandedTurns  // 창을 바꾸며 바로 펼친다(애니메이션 없음)
        }
        highlightedId = target
        listCommands.jump(to: target)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1500))
            if highlightedId == target { highlightedId = nil }
        }
        await showNotice("검색 결과로 이동")
    }

    private func showNotice(_ text: String) async {
        withAnimation { focusNotice = text }
        try? await Task.sleep(for: .seconds(2))
        withAnimation { focusNotice = nil }
    }

    /// 받아쓰기 중이면 먼저 멈춘다: 읽기가 오디오 세션을 재생용으로 바꾸면 녹음이 깨진다.
    private func read(_ message: ChatMessage) {
        guard !calls.locksAudioFeatures else { return }  // 통화 중에는 오디오 세션을 바꾸지 않는다
        if dictation.isRecording { dictation.stop() }
        speech.read(message.content, id: message.id)
    }

    /// 원문(마크다운)을 복사한다: 코드·표 구조를 잃지 않는다. 읽기·공유는 기호를 뺀 글을 쓴다.
    private func copyMessage(_ message: ChatMessage) {
        UIPasteboard.general.string = message.content
        Task { await showNotice("복사됨") }
    }

    private func focusNoticePill(_ text: String) -> some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(Theme.chip, in: Capsule())
            .padding(.top, 6)
            .frame(maxWidth: .infinity)
            .transition(.opacity)
            .accessibilityIdentifier("chat.focusNotice")
    }

    // MARK: - 제목 편집과 ··· 메뉴

    @ToolbarContentBuilder
    private var titleToolbar: some ToolbarContent {
        ToolbarItem(placement: .principal) {
            ChatListTitleRow(width: viewWidth, action: editingTitle ? nil : listButtonAction) { principalTitle }
        }
        titleActions
    }

    /// 막대 가운데 제목(편집 칸·눌러서 편집하는 제목·새 대화 제목).
    @ViewBuilder
    private var principalTitle: some View {
            if isSecret {
                SecretChatTitle()
            } else if editingTitle {
                titleField
            } else if conversation != nil {
                Button { if isGroup { showGroupInfo = true } else { beginTitleEdit() } } label: {
                    VStack(spacing: 1) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(Theme.strong)
                            .lineLimit(1)
                        if let groupInfo {
                            Text(GroupPresentation.memberLine(groupInfo, names: groupNames))
                                .font(.caption)
                                .foregroundStyle(Theme.muted)
                                .lineLimit(1)
                        } else if let line = ProfileChat.titleLineProfile(conversation?.profile, supported: store.profileChatSupported,
                                                                   kind: conversation?.kind) {
                            ProfileTitleLine(profile: line, archived: conversation?.isArchived == true)
                        }
                    }
                    .frame(minHeight: 44)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("chat.title")
            } else {
                Text(title).font(.headline).foregroundStyle(Theme.strong).lineLimit(1)
            }
    }

    @ToolbarContentBuilder
    private var titleActions: some ToolbarContent {
        if canToggleSecret {
            ToolbarItem(placement: .topBarTrailing) {
                SecretToggleButton(isOn: isSecret) { toggleSecret() }
            }
            .sharedBackgroundVisibility(isSecret ? .hidden : .automatic)
        } else if isSecret {
            ToolbarItem(placement: .topBarTrailing) {
                CancelToolbarButton(label: "시크릿 대화 끝내기") { endSecret() }
                    .accessibilityIdentifier("chat.secretEnd")
            }
        }
        if let conversation {
            if editingTitle {
                ToolbarItem(placement: .topBarLeading) {
                    CancelToolbarButton(label: "취소") { cancelTitleEdit() }
                        .accessibilityIdentifier("chat.titleCancel")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    ConfirmToolbarButton(label: "완료") { commitTitleEdit() }
                        .accessibilityIdentifier("chat.titleDone")
                }
            } else {
                // ··· 메뉴는 iOS 26 유리 원 바탕 없이 아이콘만 둔다(사용자 결정 2026-11-20). 뒤로 버튼은 그대로.
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        if conversation.isArchived {
                            Button { unarchiveConversation() } label: {
                                Label("보관 해제", systemImage: "tray.and.arrow.up")
                            }
                            handoffMenuItem(conversation)
                        } else {
                            Button {
                                Task { _ = await store.setPinned(conversation.chatId, !conversation.pinned) }
                            } label: {
                                Label(conversation.pinned ? "고정 해제" : "고정",
                                      systemImage: conversation.pinned ? "pin.slash" : "pin")
                            }
                            handoffMenuItem(conversation)
                            Button { archiveConversation() } label: { Label("보관", systemImage: "archivebox") }
                        }
                        Button(role: .destructive) { deleting = conversation } label: { Label("삭제", systemImage: "trash") }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Theme.strong)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("더 보기")
                    .accessibilityIdentifier("chat.moreMenu")
                }
                // 위쪽 막대에서는 바탕 없는 ···(사용자 결정 2026-11-20). Duo 바깥 화면처럼 막대 버튼이 옆 레일로 가면 레일의 뒤로 버튼은
                // 둥근 유리 바탕인데 ···만 점 세 개로 떠 보여서, 레일에서는 시스템 바탕을 그대로 둔다.
                .sharedBackgroundVisibility(ConversationListPresentation.hasSideRail(leadingInset: sideInsets.leading,
                                                                                   trailingInset: sideInsets.trailing)
                                            ? .automatic : .hidden)
            }
        }
    }

    /// ··· 메뉴의 `다른 프로필로 이어 가기`(넘길 수 없는 대화면 없음).
    @ViewBuilder
    private func handoffMenuItem(_ conversation: Conversation) -> some View {
        if ProfileHandoff.canHandOff(conversation: conversation,
                                     hasMessages: conversation.lastMessage != nil || ProfileHandoff.hasTurns(items),
                                     readOnly: unavailableText != nil, inCall: calls.locksAudioFeatures,
                                     profiles: store.profiles) {
            Button { showHandoff = true } label: { Label(ProfileHandoff.menuTitle, systemImage: "arrow.right") }
                .accessibilityIdentifier("chat.handoff")
        }
    }

    /// 넘기기 성공: 시트를 닫고 이 화면을 새 대화로 바꾼다(원래 대화는 보관함으로 갔다).
    private func handedOff(_ created: Conversation) {
        showHandoff = false
        guard let chatId else { return }
        frozenTitle = title
        navigation.replaceChat(chatId, with: created.chatId)
    }

    private var titleField: some View {
        HStack(spacing: 4) {
            TextField("", text: $titleDraft, prompt: Text("제목").foregroundStyle(Theme.placeholder))
                .focused($titleFocused)
                .submitLabel(.done)
                .multilineTextAlignment(.leading)
                .foregroundStyle(Theme.strong)
                .onSubmit { commitTitleEdit() }
                .accessibilityIdentifier("chat.titleField")
            if !titleDraft.isEmpty {
                Button { titleDraft = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("지우기")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 8)
        .frame(width: titleFieldWidth, height: 40)
        .background(Theme.chip, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onChange(of: titleFocused) { _, focused in
            // 바깥을 눌러 포커스를 잃으면 취소. 완료 버튼과 겹치지 않게 잠깐 뒤에 본다.
            guard !focused else { return }
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                if editingTitle, !titleFocused { editingTitle = false }
            }
        }
    }

    /// ✕와 ✓ 사이를 채우는 너비(규칙은 ConversationListPresentation.titleEditFieldWidth).
    private var titleFieldWidth: CGFloat {
        // 넓은 화면 오른쪽 칸은 읽기 폭까지만(막대 가운데 칸이 가장자리 버튼과 겹치지 않게).
        ConversationListPresentation.titleEditFieldWidth(viewWidth: min(viewWidth, readableWidth ?? viewWidth),
                                                         leadingInset: sideInsets.leading, trailingInset: sideInsets.trailing)
    }

    private func beginTitleEdit() {
        titleDraft = conversation?.title ?? ""
        titleAtEditStart = titleDraft
        editingTitle = true
        Task { @MainActor in titleFocused = true }
    }

    /// ✕: 저장하지 않고 편집을 끝낸다(초안은 다음 편집 시작에 다시 채운다).
    private func cancelTitleEdit() {
        editingTitle = false
        titleFocused = false
        titleDraft = conversation?.title ?? ""
    }

    /// 고친 제목이 통과하면 저장하고, 비었거나 80자를 넘거나 고치지 않았으면 저장하지 않는다.
    private func commitTitleEdit() {
        editingTitle = false
        titleFocused = false
        guard let id = chatId, let valid = ConversationListPresentation.editedTitle(
            draft: titleDraft, started: titleAtEditStart, current: conversation?.title) else { return }
        Task { _ = await store.rename(id, to: valid) }
    }

    private func archiveConversation() {
        leaveAfter { await $0.setArchived($1, true) }
    }

    private func unarchiveConversation() {
        leaveAfter { await $0.setArchived($1, false) }
    }

    private func deleteConversation() {
        let fromArchive = conversation?.isArchived == true
        leaveAfter { await $0.delete($1, fromArchive: fromArchive) }
    }

    /// 변경이 성공하면 목록으로 돌아간다. 그 사이 제목이 "새 대화"로 바뀌어 보이지 않게 제목을 붙들어 둔다.
    private func leaveAfter(_ operation: @escaping (ChatStore, String) async -> Bool) {
        guard let id = chatId else { return }
        frozenTitle = title
        Task {
            if await operation(store, id) { popToList() } else { frozenTitle = nil }
        }
    }

    /// 보관·삭제가 끝나면 이 화면을 닫는다. 그사이 이 화면을 떠났으면(뒤로·탭 이동) 아래 화면을 빼지 않게 아무것도 하지 않는다.
    /// 홈에서 연 화면이면 닫은 뒤 홈 탭으로 간다(뒤로와 같다).
    private func popToList() {
        guard visible else { return }
        // 두 칸: 보관·삭제는 서버 확인 때 AppNavigation.conversationRemoved가 이미 이 화면을 뺐다. 맨 위가 아직 이 대화일 때만
        // (보관 해제 등) 닫는다(두 번 빼지 않게).
        if navigation.isSplit, navigation.chatPath.last?.chatId != chatId { return }
        if backGoesHome {
            navigation.backToHome()
        } else if !navigation.chatPath.isEmpty {
            navigation.chatPath.removeLast()
        }
    }

    private var composer: some View {
        VStack(alignment: .leading, spacing: 0) {
            if showsNewChatChips { newChatChips }
            composerBox
        }
        .padding(.horizontal)
        .chatReadableWidth(readableWidth)  // 넓은 화면: 목록 행(좌우 여백 16 포함)과 같은 폭으로 가운데
        .padding(.top, showsNewChatChips ? 0 : 8)  // 칩 줄은 눌림 영역(44pt)의 위아래 빈 곳이 여백을 대신한다
        .padding(.bottom, 8)
        .background(screenBackground)
    }

    /// 새 대화(아직 chat_id 없음)의 프로필·모델 칩 줄을 보일지: 프로필을 지원하는 서버만.
    /// 시크릿은 서버가 시크릿 프로필로 고정하고, 그룹은 각 프로필의 모델을 쓴다.
    private var showsNewChatChips: Bool {
        chatId == nil && !isGroup && NewChatModel.showsChip(supported: store.profileChatSupported, secret: isSecret)
    }

    /// 입력창 바로 위 한 줄: 프로필 칩 · 모델 칩. 줄을 바꾸지 않는다: 모자라면 모델 이름부터 줄이고(최소 너비까지),
    /// 그래도 모자랄 때만 프로필 이름을 줄인다(layoutPriority).
    private var newChatChips: some View {
        // 사용자가 고른 값은 프로필이 거절돼 남은 메시지에도 쓴다(`다시 보내기`가 다시 고른 프로필로 가게).
        let profile = Binding { newChat.profile } set: { newChat.choose(profile: $0); store.rechooseProfile(newChat) }
        let model = Binding { newChat.settings } set: { newChat.settings = $0; store.rechooseModel(newChat) }
        return HStack(spacing: 8) {
            ProfileChipButton(selection: profile, hasAttachments: !attachments.isEmpty || preparingAttachments > 0) { room in
                // 적던 글은 새 방의 입력창으로 옮긴다.
                if !draft.isEmpty { rooms.drafts[room.roomId] = RoomDraft(text: draft, fixed: .init()) }
                settings.chatProfileFilter = ConversationProfileFilter.Selection.all.raw  // 돌아왔을 때 새 방이 보이게
                navigation.openRoom(room.roomId)
            }
            .layoutPriority(1)
            NewChatModelChipButton(profile: newChat.profile, selection: model)
        }
        .padding(.bottom, typeSize.isAccessibilitySize ? 6 : 0)  // 큰 글씨는 칩이 눌림 영역을 거의 채워 입력창에 붙는다
    }

    private var composerBox: some View {
        VStack(alignment: .leading, spacing: 0) {
            if speech.state != .idle { ReadAloudBar(reader: speech).frame(maxWidth: .infinity) }
            if !attachments.isEmpty || preparingAttachments > 0 {
                AttachmentPreviewRow(drafts: attachments, preparing: preparingAttachments, onRemove: { id in attachments.removeAll { $0.id == id } },
                                     onEdit: { editingPhoto = PhotoEditRequest(id: $0) })
                    .padding(.top, 4)
            }
            if revisingPlan != nil { reviseBar }
            composerRow
        }
        .padding(.horizontal, 8)
        .composerContainer()
        .photoEditing($attachments, request: $editingPhoto, onError: { store.report($0) })
        #if DEBUG
        .task {
            if let spec = UITestDrafts.spec, attachments.isEmpty { attachments = await UITestDrafts.make(spec) }
        }
        #endif
    }

    /// 아직 손대지 않은 새 대화 화면(대화·글·첨부 없음). 홈 알약이 하나 더 쌓지 않고 이 화면을 다시 쓴다.
    private var pristineNewChat: Bool {
        chatId == nil && items.isEmpty && !hasContent && preparingAttachments == 0 && newChat == NewChatChoice()
    }

    private var hasContent: Bool {
        ComposerTrailing.hasContent(draft: draft, attachmentCount: attachments.count)
    }

    /// 위: 글 칸이 전체 폭. 아래: `+` · 모델 칩(기존 대화만) · 오른쪽 원.
    private var composerRow: some View {
        VStack(alignment: .leading, spacing: 0) {
            TextField("", text: $draft,
                      prompt: Text(composerPrompt)
                          .foregroundStyle(Theme.placeholder),
                      axis: .vertical)
                .lineLimit(1...ComposerGrowth.maxLines(maxTextHeight: ComposerGrowth.maxTextHeight(available: viewHeight),
                                                      lineHeight: UIFont.preferredFont(forTextStyle: .body).lineHeight))
                .foregroundStyle(Theme.strong)
                .padding(.horizontal, 8)
                .padding(.top, 12)
                .padding(.bottom, 4)
                .focused($composerFocused)
                .onKeyPress(.return, phases: .down) { press in
                    switch ComposerReturnKey.action(shift: press.modifiers.contains(.shift), canSend: canSend) {
                    case .newline: return .ignored
                    case .ignore: return .handled
                    case .send:
                        // 다음 차례에 보낸다: 한글 조합 중이던 마지막 글자가 draft에 들어온 뒤에 읽게.
                        DispatchQueue.main.async { if canSend { send() } }
                        return .handled
                    }
                }
                .accessibilityLabel("메시지")
                .accessibilityIdentifier("composer.input")
                // 사진을 붙여넣으면 `+`로 고른 것처럼 첨부로 담는다(글은 그대로 글 칸에).
                .composerImagePaste(room: max(0, maxAttachmentCount - attachments.count - preparingAttachments),
                                    onPaste: { items in Task { await addPasted(items) } },
                                    onReject: { _ in store.report("첨부 최대 \(maxAttachmentCount)개") })
            ComposerToolbar(
                // 준비 중인 첨부도 내용으로 본다: 그동안 통화 버튼이 보내기 자리에 나오지 않게(보내기는 첨부가 준비될 때까지 꺼짐).
                buttons: ComposerTrailing.buttons(
                    hasContent: ComposerTrailing.hasContent(draft: draft, attachmentCount: attachments.count,
                                                            preparingCount: preparingAttachments),
                    isRecording: dictation.isRecording, answering: answering,
                    profileAvailable: callProfileAvailable && !isGroup && !isSecret),
                canSend: canSend, canStop: canStop,
                // 화면의 보내기 버튼은 키보드를 내린다(하드웨어 Return으로 보내면 이어서 칠 수 있게 그대로 둔다).
                onSend: { composerFocused = false; send() }, onStop: stopAnswer, onMic: toggleDictation,
                micEnabled: !calls.locksAudioFeatures,
                onStartCall: startCall,
                compressLeading: chatId != nil
            ) {
                AttachButton(count: attachments.count, preparing: $preparingAttachments,
                             onAdd: { if !attachments.appendCapped($0) { store.report("첨부 최대 \(maxAttachmentCount)개") } },
                             onError: { store.report($0) })
                // 기존 대화의 모델 칩. 새 대화의 칩은 입력창 위 줄(newChatChips)에 있고, 그룹은 각 프로필의 모델을 쓴다.
                if let chatId, !isGroup { ModelChipButton(chatId: chatId) }
            }
            .padding(.bottom, 4)
        }
    }

    /// 붙여넣은 사진을 첨부로 만든다. 만드는 동안 자리표시를 보이고, 실패하면 이유를 알린다(AttachButton과 같은 흐름).
    private func addPasted(_ items: [(NSItemProvider, ComposerPaste.Action)]) async {
        preparingAttachments += items.count
        var drafts: [DraftAttachment] = []
        for (provider, action) in items {
            switch await ComposerPaste.load(provider, action: action) {
            case .attach(let draft): drafts.append(draft)
            case .failed(let message): store.report(message)
            case .ignore: break
            }
        }
        preparingAttachments -= items.count
        if !drafts.isEmpty, !attachments.appendCapped(drafts) { store.report("첨부 최대 \(maxAttachmentCount)개") }
    }

    private var composerPrompt: String {
        if revisingPlan != nil { return GroupPresentation.revisePlaceholder }
        if isGroup { return GroupPresentation.composerPlaceholder }
        return answering && !hasContent ? "답변 중 · 보내면 대기열에 추가" : "메시지"
    }

    /// `고치기`를 누른 동안 입력창 위에 붙는 줄: 이 입력은 계획 수정 의견으로 간다.
    private var reviseBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "pencil").imageScale(.small).accessibilityHidden(true)
            Text(GroupPresentation.reviseTitle).font(.footnote.weight(.semibold))
            Spacer()
            Button { revisingPlan = nil } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(Theme.muted).frame(width: 44, height: 32)
            }
            .accessibilityLabel("고치기 취소")
            .accessibilityIdentifier("groupPlan.reviseCancel")
        }
        .foregroundStyle(Theme.accent)
        .padding(.leading, 8)
        .padding(.top, 4)
    }

    /// 통화를 연다. 소리 내어 읽기와 받아쓰기는 통화와 오디오 세션을 다투므로 먼저 멈춘다.
    private func startCall() {
        speech.stop()
        draftBeforeDictation = nil
        dictation.cancel()
        composerFocused = false
        onStartCall(VoiceCallStart(chatId: chatId, profile: chatId == nil ? newChat.profile : nil, origin: callToken))
    }

    private func openAttachment(_ attachment: Attachment) {
        Task { previewURL = await store.localFile(for: attachment) }
    }

    private func toggleDictation() {
        if dictation.isRecording {
            dictation.stop()
            return
        }
        startDictation(focusOnDenied: false)
    }

    /// 받아쓰기를 시작한다. 이미 쓴 글 뒤에 이어 붙인다(Dictation.merge).
    /// focusOnDenied: 홈 마이크로 열었을 때처럼 권한이 없으면 알림 없이 키보드를 연다.
    private func startDictation(focusOnDenied: Bool) {
        guard !dictation.isRecording else { return }
        // 통화 중에는 받아쓰기가 통화의 오디오 세션을 깨뜨린다(홈 마이크로 연 새 대화 포함): 키보드로 쓴다.
        guard !calls.locksAudioFeatures else { composerFocused = true; return }
        speech.stop()  // 받아쓰기가 오디오 세션을 녹음용으로 바꾼다
        draftBeforeDictation = draft
        lastDictatedDraft = draft
        Task {
            do {
                try await dictation.start()
                // 권한을 묻는 동안 직접 적은 글이 있으면 그 글을 바탕으로 이어 붙인다(받아쓰기가 덮어쓰지 않게).
                if draftBeforeDictation != nil, draft != lastDictatedDraft {
                    draftBeforeDictation = draft
                    lastDictatedDraft = draft
                }
            } catch DictationError.permissionDenied {
                draftBeforeDictation = nil
                if focusOnDenied { composerFocused = true } else { showMicDenied = true }
            } catch {
                // 인식기를 쓸 수 없는 경우 등: 입력창은 그대로 두고 알린다.
                draftBeforeDictation = nil
                dictationAlert = "받아쓰기 시작 실패"
            }
        }
    }

    private func routeTitle(_ candidate: RouteCandidate) -> String {
        candidate.title
            ?? store.conversations.first { $0.chatId == candidate.chatId }?.title
            ?? "이전 대화"
    }

    private func routeBannerView(_ candidate: RouteCandidate, messageId: String) -> some View {
        HStack(spacing: 8) {
            Text("💡 '\(routeTitle(candidate))' 대화로 연결됨")
                .font(.footnote)
                .foregroundStyle(Theme.accent)
                .lineLimit(2)
            Spacer(minLength: 8)
            Button("새 대화로 유지") { undoRoute(messageId) }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Theme.accent)
                .disabled(routeUndoing)
                .accessibilityIdentifier("route.keepNew")
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(Theme.accent.opacity(0.12))
        .accessibilityIdentifier("route.banner")
    }

    private func handle(_ outcome: SendOutcome) {
        switch outcome {
        case let .sent(id, messageId, autoRouted, profileAuto):
            chatId = id
            if let autoRouted {
                showRouteBanner(.topic(autoRouted), messageId: messageId)
            } else if let profileAuto {
                showRouteBanner(.profile(profileAuto), messageId: messageId)
            }
        case .ask, .askProfile, .failed:
            break  // 질문은 스토어가 들고 있고 pendingAsk·pendingProfileAsk가 띄운다.
        case let .secretUnavailable(text, returned):
            // 시크릿 프로필 없음(배너는 스토어가 띄운다): 일반으로 되돌리고 보낸 글·첨부를 입력창에 돌려준다.
            navigation.setSecretNewChat(false, route: newChatRoute)
            if draft.isEmpty { draft = text }
            if attachments.isEmpty { attachments = returned }
        case let .settingsRejected(text, returned, profile):
            // 고른 모델·강도 거절(배너는 스토어가 띄운다): 보낸 글·첨부를 돌려주고 칩은 그 메시지의 프로필로 두어 모델을 다시 고르게 한다
            // (다른 화면에서 남은 메시지를 다시 보냈으면 칩이 다를 수 있다). 새로 적던 글이 있으면 그 글의 칩이라 그대로 둔다.
            if !hasContent, newChat.profile != profile { newChat.choose(profile: profile) }
            if draft.isEmpty { draft = text }
            if attachments.isEmpty { attachments = returned }
        }
    }

    /// 새 대화 자리에서 보낸 결과가 시크릿 대화를 만들었으면 화면 쪽에 알린다(보낸 화면이 이미 떠났으면 바로 지운다).
    private func noteSecretStarted(_ outcome: SendOutcome, token: UUID?) {
        guard case let .sent(id, _, _, _) = outcome, store.isSecret(id) else { return }
        navigation.secretStarted(id, token: token)
    }

    private func toggleSecret() {
        navigation.setSecretNewChat(!isSecret, route: newChatRoute)
    }

    /// ✕: 시크릿 대화 화면을 닫는다. 떠남은 AppNavigation이 알아채 확인 없이 지운다(뒤로와 같다).
    private func endSecret() {
        guard visible else { return }
        if backGoesHome {
            navigation.backToHome()
        } else if !navigation.chatPath.isEmpty {
            navigation.chatPath.removeLast()
        }
    }

    private func showRouteBanner(_ notice: RouteNotice, messageId: String) {
        routeUndoing = false
        routeBanner = (notice, messageId)
        scheduleRouteBannerDismissal(messageId)
    }

    /// 5초 뒤 배너를 닫는다. 다시 걸면 앞의 타이머는 취소된다.
    private func scheduleRouteBannerDismissal(_ messageId: String) {
        routeBannerDismissal?.cancel()
        routeBannerDismissal = Task {
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled else { return }
            if routeBanner?.messageId == messageId { routeBanner = nil }
        }
    }

    /// 되돌리는 동안에는 배너를 닫지 않고, 실패하면 배너를 남긴 채 5초를 다시 센다(다시 누를 수 있게).
    private func undoRoute(_ messageId: String) {
        guard !routeUndoing else { return }
        routeUndoing = true
        routeBannerDismissal?.cancel()
        Task {
            if let newId = await store.undoRoute(messageId) {
                chatId = newId
                routeBanner = nil
            } else {
                routeUndoing = false
                scheduleRouteBannerDismissal(messageId)
            }
        }
    }

    private func confirm(_ localId: String, continueIn target: String?) {
        answeringAsk = localId
        Task {
            let outcome = await store.confirmRoute(localId, continueIn: target)
            answeringAsk = nil
            handle(outcome)
        }
    }

    private func confirmProfile(_ localId: String, profile: String) {
        answeringAsk = localId
        Task {
            let outcome = await store.confirmProfile(localId, profile: profile)
            answeringAsk = nil
            handle(outcome)
        }
    }

    private func send() {
        draftBeforeDictation = nil
        dictation.cancel()
        if let promptId = revisingPlan {
            sendRevision(promptId)
            return
        }
        let text = draft
        let sending = attachments
        draft = ""
        attachments = []
        listCommands.didSend()
        let secret = chatId == nil && isSecret
        let choice = chatId == nil && !secret ? newChat : NewChatChoice()
        let token = secret ? navigation.secretScreen?.id : nil
        Task {
            let outcome = await store.send(text: text, attachments: sending, in: chatId,
                                           profile: choice.profile,
                                           settings: NewChatModel.requestSettings(choice.settings),
                                           secret: secret)
            noteSecretStarted(outcome, token: token)
            // 늦게 온 거절이 그사이 새로 켠 시크릿 화면을 끄지 않게, 보낸 화면이 아직 그대로일 때만 되돌린다.
            if case .secretUnavailable = outcome, token != navigation.secretScreen?.id { return }
            handle(outcome)
        }
    }

    /// 계획 카드의 `고치기`: 입력창 글을 수정 의견(choice revise + text)으로 보낸다. 실패하면 글을 되돌린다.
    private func sendRevision(_ promptId: String) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        draft = ""
        Task {
            if await inbox.answer(promptId, choice: "revise", text: text) {
                revisingPlan = nil
            } else if GroupPresentation.reviseFailure(promptStillOpen: inbox.prompt(promptId)?.isOpen == true) == .closed {
                // 이미 닫힌 카드(409): 입력 줄을 거두고 연결 오류가 아닌 안내만 낸다.
                revisingPlan = nil
                store.report(GroupPresentation.planClosedText)
            } else {
                if draft.isEmpty { draft = text }
                store.report(GroupPresentation.reviseSendFailed)
            }
        }
    }

    private func stopAnswer() {
        guard let chatId else { return }
        Task { _ = await store.stop(chatId) }
    }

    private func retry(_ messageId: String) {
        let token = chatId == nil ? navigation.secretScreen?.id : nil
        Task {
            let outcome = await store.retry(messageId)
            if token != nil { noteSecretStarted(outcome, token: token) }
            if case .secretUnavailable = outcome, token == nil || token != navigation.secretScreen?.id { return }
            handle(outcome)
        }
    }
}

/// 목록 칸이 부르는 동작(ChatView가 채운다).
struct ChatRowActions {
    var retry: (String) -> Void = { _ in }
    var toggleReport: (String) -> Void = { _ in }
    var cancelQueued: (String) -> Void = { _ in }
    var openAttachment: (Attachment) -> Void = { _ in }
    var copy: (ChatMessage) -> Void = { _ in }
    /// 텍스트 선택 시트를 연다.
    var select: (ChatMessage) -> Void = { _ in }
    var read: (ChatMessage) -> Void = { _ in }
    var toggleTurn: (String) -> Void = { _ in }
    var openWaitingPrompt: (String) -> Void = { _ in }
    var revisePlan: (String) -> Void = { _ in }
    /// `그룹으로 이어감` 줄·이어짐 카드·넘김 표시: 그 대화를 연다.
    var openLink: (String) -> Void = { _ in }
    var loadOlder: () -> Void = {}
    var loadNewer: () -> Void = {}
}

/// 목록 한 칸의 SwiftUI 뷰(셀 안에서 그린다). 계획·승인 카드는 편지함의 prompt를 이 뷰가 직접 읽어(관찰) 바뀌면 셀 안에서 다시 그린다.
struct ChatRowView: View {
    let model: ChatRowModel
    let actions: ChatRowActions
    @Environment(InboxStore.self) private var inbox

    var body: some View {
        switch model.content {
        case let .message(message, hideReasoning):
            row(message, hideReasoning: hideReasoning)
                .padding(.top, model.isTurnStart ? ChatTurnSpacing.extraBeforeQuestion : 0)
        case let .activity(activity):
            let expanded = model.expanded
            TurnActivityGroup(activity: activity, expanded: expanded, highlightedId: model.highlightedId,
                              onToggle: { actions.toggleTurn(activity.id) }) {
                // 잇단 도구는 목록 하나(줄을 누르면 카드), 중간 답은 그대로.
                ForEach(ToolActivity.segments(activity.messages), id: \.id) { segment in
                    switch segment {
                    case let .tools(run): ToolRunList(run: run, highlightedId: model.highlightedId, boxed: false)
                    case let .message(m): row(m, hideReasoning: false)
                    }
                }
            }
            .equatable()
        case let .tools(run):
            authored(run.author) { ToolRunView(run: run, highlightedId: model.highlightedId) }
        case let .loadOlder(loading):
            Button(action: actions.loadOlder) {
                if loading {
                    ProgressView()
                } else {
                    Label("이전 메시지 더 보기", systemImage: "arrow.up.circle")
                }
            }
            .font(.footnote)
            .foregroundStyle(Theme.accent)
            .buttonStyle(.borderless)
            .disabled(loading)
            // 받는 중(진행 표시)이든 아니든 같은 높이(셀 위아래 여백 10을 더해 44): 맨 위에서 높이가 바뀌면 보던 행이 밀린다.
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .accessibilityIdentifier("chat.loadOlder")
        case let .loadNewer(loading):
            Button(action: actions.loadNewer) {
                if loading {
                    ProgressView()
                } else {
                    Label("이후 메시지 더 보기", systemImage: "arrow.down.circle")
                }
            }
            .font(.footnote)
            .foregroundStyle(Theme.accent)
            .buttonStyle(.borderless)
            .disabled(loading)
            .frame(maxWidth: .infinity, minHeight: 34, maxHeight: 34)
            .accessibilityIdentifier("chat.loadNewer")
        case .typing:
            ThinkingLine()
                .accessibilityIdentifier("chat.typing")
        }
    }

    private var context: ChatRowContext { model.context }

    @ViewBuilder
    private func row(_ message: ChatMessage, hideReasoning: Bool) -> some View {
        let prompt = message.promptId.flatMap { inbox.prompt($0) }
        switch GroupPresentation.card(isGroup: context.isGroup, role: message.role, promptId: message.promptId,
                                      promptKind: prompt?.kind) {
        case .plan:
            if let prompt {
                GroupPlanCard(prompt: prompt, names: context.groupNames, revising: model.revisingPlan == prompt.id) {
                    actions.revisePlan(prompt.id)
                }
            }
        case .waitLine:
            if let promptId = message.promptId {
                GroupWaitLine(text: message.content, prompt: prompt) { actions.openWaitingPrompt(promptId) }
            }
        case .prompt:
            if let prompt { PromptCard(prompt: prompt) }
        case .message:
            MessageRow(message: message, highlighted: message.id == model.highlightedId, hideReasoning: hideReasoning,
                       canRetry: context.canRetry,
                       canReadAloud: context.canReadAloud,
                       reportExpanded: model.expandedReports.contains(message.id),
                       onRetry: { actions.retry(message.id) },
                       onToggleReport: { actions.toggleReport(message.id) },
                       onCancelQueued: { actions.cancelQueued(message.id) },
                       onOpenAttachment: actions.openAttachment,
                       onCopy: { actions.copy(message) },
                       onSelect: { actions.select(message) },
                       onRead: { actions.read(message) },
                       onOpenLink: actions.openLink,
                       author: authorBadge(message),
                       askTarget: askTarget(message),
                       waitsForSummary: ProfileHandoff.waitsForSummary(message, summarizing: context.handoffSummarizing))
                .equatable()
        }
    }

    /// 그룹에서 진행자·멤버가 쓴 줄의 작성자 표시.
    private func authorBadge(_ message: ChatMessage) -> GroupAuthor? {
        guard context.isGroup, message.role == .assistant || message.role == .tool,
              let profile = message.authorProfile else { return nil }
        return GroupAuthor(profile: profile, name: context.groupNames[profile] ?? profile)
    }

    /// 그룹에서 멤버가 쓴 도구 묶음: 왼쪽 아바타, 위에 이름(MessageRow와 같은 모양).
    @ViewBuilder
    private func authored(_ profile: String?, @ViewBuilder content: () -> some View) -> some View {
        if context.isGroup, let profile {
            HStack(alignment: .top, spacing: 8) {
                ProfileAvatarView(name: profile, size: 28).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(context.groupNames[profile] ?? profile)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                    content()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        } else {
            content()
        }
    }

    /// 진행자의 `group_ask` 줄이 가리키는 멤버 표시 이름.
    private func askTarget(_ message: ChatMessage) -> String? {
        guard context.isGroup, let call = message.tool, let member = GroupPresentation.askMember(call) else { return nil }
        return context.groupNames[member] ?? member
    }
}

/// 자동 연결 알림의 종류: 주제 라우터가 고른 기존 대화, 또는 자동 연결된 프로필.
private enum RouteNotice {
    case topic(RouteCandidate)
    case profile(String)
}

/// Equatable: 스트리밍 토큰마다 목록이 다시 계산돼도 바뀌지 않은 행(도구 카드의 diff·JSON 파싱 등)은 다시 그리지 않는다.
/// 비교는 메시지·강조·생각 과정 숨김만 본다(콜백은 같은 화면 상태를 가리키므로 비교하지 않는다).
private struct MessageRow: View, Equatable {
    nonisolated static func == (lhs: MessageRow, rhs: MessageRow) -> Bool {
        lhs.message == rhs.message && lhs.highlighted == rhs.highlighted && lhs.hideReasoning == rhs.hideReasoning
            && lhs.canRetry == rhs.canRetry && lhs.reportExpanded == rhs.reportExpanded
            && lhs.canReadAloud == rhs.canReadAloud && lhs.author == rhs.author && lhs.askTarget == rhs.askTarget
            && lhs.waitsForSummary == rhs.waitsForSummary
    }

    let message: ChatMessage
    var highlighted = false
    /// 최종 답변의 생각 과정이 턴 묶음으로 옮겨갔다.
    var hideReasoning = false
    /// 프로필을 쓸 수 없는 대화(읽기 전용)에서는 다시 보내기를 숨긴다.
    var canRetry = true
    /// 소리 내어 읽기를 쓸 수 있는지(음성 통화 중에는 꺼진다).
    var canReadAloud = true
    /// 편지함 리포트 카드가 펼쳐져 있는지(시스템 리포트 메시지에만 쓴다).
    var reportExpanded = false
    let onRetry: () -> Void
    var onToggleReport: () -> Void = {}
    var onCancelQueued: () -> Void = {}
    var onOpenAttachment: (Attachment) -> Void = { _ in }
    var onCopy: () -> Void = {}
    /// 텍스트 선택 시트를 연다.
    var onSelect: () -> Void = {}
    var onRead: () -> Void = {}
    /// `그룹으로 이어감` 줄을 눌렀을 때(링크 줄에만 쓴다).
    var onOpenLink: (String) -> Void = { _ in }
    /// 그룹 대화에서 이 줄을 쓴 멤버(없으면 작성자 표시 없음).
    var author: GroupAuthor?
    /// 진행자의 `group_ask` 줄이 가리키는 멤버 표시 이름.
    var askTarget: String?
    /// 이어짐 카드의 요약을 기다리는 내 메시지(말풍선 아래 `요약 끝나면 전송`).
    var waitsForSummary = false
    /// 질문 말풍선 줄 높이 약 1.45배(17pt 글 → 약 24.5pt 줄).
    @ScaledMetric(relativeTo: .body) private var userLineSpacing: CGFloat = 4.5

    var body: some View {
        authored
            .background(highlighted ? Theme.accent.opacity(0.15) : .clear, in: .rect(cornerRadius: 12))
    }

    /// 그룹의 진행자·멤버 줄은 왼쪽에 아바타, 위에 이름을 붙인다.
    @ViewBuilder
    private var authored: some View {
        if let author {
            HStack(alignment: .top, spacing: 8) {
                ProfileAvatarView(name: author.profile, size: 28).padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(author.name)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                    content
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .contain)
        } else {
            content
        }
    }

    @ViewBuilder
    private var content: some View {
        switch message.role {
        case .user: userBubble
        case .assistant: assistantBubble
        case .tool:
            if let askTarget {
                Text(GroupPresentation.askLine(member: askTarget))
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityIdentifier("group.askLine")
            } else if let call = message.tool {
                ToolCallCard(call: call, memoryKey: ChatRowMemory.toolKey(message.id))
            } else { legacyToolRow }
        case .system:
            // 이어짐 카드·넘김 표시, 편지함 리포트로 시작한 대화의 첫 줄은 왼쪽 정렬 카드, 나머지 시스템 줄은 가운데 작은 알림.
            if message.isHandoffCard {
                HandoffCardView(message: message, onOpenLink: onOpenLink)
            } else if message.isHandoffMarker {
                HandoffMarkerView(message: message, onOpenLink: onOpenLink)
            } else if case .report(let report) = SystemMessageStyle.of(message) {
                InboxReportCard(report: report, expanded: reportExpanded, onToggle: onToggleReport)
            } else {
                systemNotice
            }
        }
    }

    @ViewBuilder
    private var systemNotice: some View {
        if let target = GroupProposalText.linkTarget(message) {
            Button { onOpenLink(target) } label: {
                HStack(spacing: 4) {
                    Text(message.content)
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(Theme.accent)
                .frame(maxWidth: .infinity, minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("그룹 대화 열기")
            .accessibilityIdentifier("chat.linkLine")
        } else {
            plainSystemNotice
        }
    }

    private var plainSystemNotice: some View {
        HStack(spacing: 4) {
            if message.isStopLine {
                Image(systemName: "stop.circle").imageScale(.small).accessibilityHidden(true)
            } else if message.isCallMarker {
                CallWaveShape().fill(Theme.accent).frame(width: 12, height: 12).accessibilityHidden(true)
            }
            Text(message.content)
        }
        .font(.caption)
        .foregroundStyle(Theme.muted)
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
    }

    private var legacyToolRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "wrench.and.screwdriver.fill")
                .font(.caption)
                .foregroundStyle(Theme.accent)
                .accessibilityHidden(true)
            Text(message.content)
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("🔧 \(message.content)")
        .accessibilityAddTraits(.isStaticText)
        .accessibilityIdentifier("message.tool")
    }

    private var userBubble: some View {
        VStack(alignment: .trailing, spacing: 4) {
            if !message.attachments.isEmpty {
                BubbleAttachments(message: message, onOpen: onOpenAttachment)
                    .opacity(message.isQueued ? 0.55 : 1)
            }
            if !message.content.isEmpty {
                Text(message.content)
                    .foregroundStyle(Theme.strong)
                    .lineSpacing(userLineSpacing)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    // 질문은 accent를 살짝 띤 바탕과 테두리로 답변·도구 줄과 구별한다.
                    .background(Theme.questionFill, in: .rect(cornerRadius: 20))
                    .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                        .strokeBorder(Theme.questionBorder, lineWidth: 1))
                    .opacity(message.isQueued ? 0.55 : message.isLocal && message.status != .failed ? 0.6 : 1)
                    // 길게 누르기 메뉴(복사·텍스트 선택·공유). 미리보기는 말풍선 모양 그대로.
                    .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: 20, style: .continuous))
                    .contextMenu { MessageMenuButtons(message: message, onCopy: onCopy, onSelect: onSelect) }
                    .accessibilityActions { accessibilityMenuActions }
                    .accessibilityIdentifier("message.user")
            }
            if message.isVoice {
                // 음성 통화에서 말로 보낸 질문.
                HStack(spacing: 3) {
                    Image(systemName: "mic").imageScale(.small).accessibilityHidden(true)
                    Text("음성")
                }
                .font(.system(size: 11))
                .foregroundStyle(Theme.muted)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("message.voiceTag")
            }
            if waitsForSummary {
                Text(ProfileHandoff.waitsForSummaryText)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("message.waitsForSummary")
            }
            if message.isQueued {
                HStack(spacing: 0) {
                    Text("대기 중 · 답변 후 전송")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.muted)
                    Button(action: onCancelQueued) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                            .frame(width: 44, height: 20)
                            // 보이는 크기는 작게, 누르는 영역만 44pt로 넓힌다.
                            .contentShape(Rectangle().inset(by: -12))
                    }
                    .accessibilityLabel("대기 취소")
                    .accessibilityIdentifier("message.cancelQueued")
                }
            }
            if message.needsRetry, canRetry {
                Button(action: onRetry) {
                    Label("전송 실패 · 다시 보내기", systemImage: "exclamationmark.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Theme.warn)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .overlay(Capsule().strokeBorder(Theme.warn, lineWidth: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("message.retry")
            }
        }
        .padding(.leading, 48)
        .frame(maxWidth: .infinity, alignment: .trailing)
    }

    /// 메뉴 항목의 동작(공유는 메뉴의 ShareLink만).
    private func run(_ item: MessageMenuItem) -> () -> Void {
        switch item {
        case .copy: onCopy
        case .select: onSelect
        case .readAloud: onRead
        case .share: {}
        }
    }

    /// 질문 말풍선의 VoiceOver 동작(길게 누르기 메뉴와 같은 항목).
    @ViewBuilder
    private var accessibilityMenuActions: some View {
        ForEach(MessageMenu.accessibilityItems(for: message, canReadAloud: canReadAloud), id: \.title) { item in
            Button(item.title, action: run(item))
        }
    }

    private var assistantBubble: some View {
        VStack(alignment: .leading, spacing: 0) {
            ReasoningSection(text: hideReasoning ? nil : message.reasoning, reasoningMs: message.reasoningMs,
                             streaming: message.status == .streaming && message.content.isEmpty,
                             memoryKey: ChatRowMemory.reasoningKey(message.id))
            // 길게 누르기 메뉴와 같은 동작(VoiceOver에서는 메뉴 대신 동작 목록으로 쓴다). 식별자 message.assistant는 본문 요소에 붙는다.
            AssistantMarkdown(text: message.content, streaming: message.status == .streaming,
                              actions: MessageMenu.accessibilityItems(for: message, canReadAloud: canReadAloud)
                                  .map { AnswerAction(name: $0.title, run: run($0)) })
                .foregroundStyle(Theme.text)
        }
        // 스트리밍 중·빈 글에는 항목이 없어 메뉴가 뜨지 않는다(MessageMenu.items).
        .contextMenu {
            MessageMenuButtons(message: message, canReadAloud: canReadAloud, onCopy: onCopy, onSelect: onSelect, onRead: onRead)
        }
        .padding(.vertical, 4)
        .padding(.trailing, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 그룹 대화에서 줄을 쓴 멤버: 프로필 id와 표시 이름.
struct GroupAuthor: Equatable {
    let profile: String
    let name: String
}

/// `<멤버> 승인 대기` 줄. 그 승인이 아직 열려 있으면 눌러서 편지함의 카드로 간다.
private struct GroupWaitLine: View {
    let text: String
    let prompt: Prompt?
    let onOpen: () -> Void

    private var actionable: Bool { prompt?.isOpen == true }

    var body: some View {
        Button(action: onOpen) {
            HStack(spacing: 4) {
                Image(systemName: "hourglass").imageScale(.small).accessibilityHidden(true)
                Text(text)
                if actionable { Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true) }
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(actionable ? Theme.accent : Theme.muted)
            .frame(maxWidth: .infinity, minHeight: 36)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!actionable)
        .accessibilityHint(actionable ? "승인 카드 열기" : "")
        .accessibilityIdentifier("group.waitLine")
    }
}

/// 그룹 화면의 정보 시트와, 계획이 닫히면 수정 의견 입력을 거두는 감시. 본문 body가 너무 길어지지 않게 따로 둔다.
private struct GroupChatSheets: ViewModifier {
    @Binding var showInfo: Bool
    @Binding var revisingPlan: String?
    let conversation: Conversation?
    let onDeleted: () -> Void
    @Environment(InboxStore.self) private var inbox

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showInfo) {
                if let conversation {
                    GroupInfoView(conversation: conversation, onDeleted: onDeleted).presentationBackground(Theme.bg)
                }
            }
            .onChange(of: revisingPlan.map { inbox.prompt($0)?.isOpen == true }) { _, open in
                if open == false { revisingPlan = nil }
            }
    }
}

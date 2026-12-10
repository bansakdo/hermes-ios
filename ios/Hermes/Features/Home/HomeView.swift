// 구현 목적: 홈 탭. 날짜·연결 상태, 인사말, 요약 칩, 확인 필요·답변 중·최근 대화 세 섹션, 탭 막대 위에 떠 있는 입력 알약을 한 화면에 모은다.
// 새로 고침: 보일 때와 당겨서 새로 고칠 때 대화·편지함·작업을 한 번씩 받는다. 답변 중인 대화가 있는 동안만 3초마다 resync한다.
// 입력 알약: 누르면 채팅 탭의 새 대화 화면(키보드가 열린 채), 마이크를 누르면 받아쓰기가 바로 시작된 새 대화 화면. 보내기는 사용자가 한다.
import SwiftUI

struct HomeView: View {
    @Environment(ChatStore.self) private var store
    @Environment(InboxStore.self) private var inbox
    @Environment(JobsStore.self) private var jobs
    @Environment(AppSettings.self) private var settings
    @Environment(AppNavigation.self) private var navigation
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var summary: HomeSummary {
        HomeSummary.make(conversations: store.conversations, inboxItems: inbox.openItems, unread: inbox.unread,
                         jobs: jobs.jobs, tickerStale: jobs.tickerStale,
                         isAnswering: { store.isAnswering($0.chatId) })
    }

    /// 답변 중인 대화가 있는 동안만 3초마다 resync(목록 + 열어 둔 대화 따라잡기)한다. 홈이 사라지면 .task가 취소한다.
    /// 연결이 안 된 동안은 요청하지 않는다(오프라인에서 3초마다 실패를 쌓지 않게).
    private func pollWhileAnswering(_ active: Bool) async {
        guard active else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            guard store.connection == .connected else { continue }
            await store.resync()
        }
    }

    var body: some View {
        let summary = summary
        let pill = HomePresentation.connectionPill(store.connection)
        let sections = HomePresentation.sections(summary, showWaiting: settings.showWaiting,
                                                 showRecent: settings.showRecent, showJobs: settings.showJobs)
        let counts = HomePresentation.chipCounts(summary, showWaiting: settings.showWaiting)
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        header(pill)
                        if settings.showSummary, counts.total > 0 {
                            chips(counts) { chip in
                                go(HomePresentation.destination(chip, sections: sections, summary: summary), proxy: proxy)
                            }
                        }
                        ForEach(sections.visible, id: \.self) { section in
                            sectionView(section, sections)
                                .id(section)
                        }
                        if HomePresentation.isQuiet(summary, showSummary: settings.showSummary, showWaiting: settings.showWaiting,
                                                    showRecent: settings.showRecent, showJobs: settings.showJobs) {
                            Text("오늘은 조용해요")
                                .font(.subheadline)
                                .foregroundStyle(Theme.muted)
                                .frame(maxWidth: .infinity)
                                .padding(.top, 24)
                                .accessibilityIdentifier("home.quiet")
                        }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
                .background(Theme.bg)
                // 탭 막대(아래든 옆이든) 바깥의 안전 영역 아래에 붙는다. 스크롤 내용은 알약 높이만큼 위로 비켜 끝 줄이 가려지지 않는다.
                .safeAreaBar(edge: .bottom, spacing: 0) { askPill }
            }
            .navigationBarHidden(true)
            .refreshable { await refreshAll() }
            .task { await refreshAll() }
            .task(id: !summary.answering.isEmpty) { await pollWhileAnswering(!summary.answering.isEmpty) }
        }
    }

    private func refreshAll() async {
        async let c: Void = store.refresh()
        async let i: Void = inbox.refresh()
        async let j: Void = jobs.refresh()
        async let p: Void = store.loadProfiles()
        _ = await (c, i, j, p)
    }

    private func go(_ destination: HomePresentation.ChipDestination, proxy: ScrollViewProxy) {
        switch destination {
        case .tab(let tab):
            navigation.openList(tab)
        case .section(let section):
            withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(section, anchor: .top) }
        }
    }

    // MARK: 머리

    private func header(_ pill: (text: String, tone: HomePresentation.PillTone)) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                SectionLabel(HomePresentation.dateHeader(.now))
                Spacer()
                Label {
                    Text(pill.text)
                } icon: {
                    Circle().fill(pill.tone.color).frame(width: 8, height: 8)
                }
                .font(.footnote.weight(.medium))
                .foregroundStyle(Theme.text)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Theme.chip, in: Capsule())
                .accessibilityIdentifier("home.connection")
            }
            Text(HomePresentation.greeting(hour: Calendar.current.component(.hour, from: .now)))
                .font(Theme.greetingFont(dark: scheme == .dark))
                .foregroundStyle(Theme.strong)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("home.greeting")
        }
        .padding(.top, 16)
    }

    // MARK: 요약 칩

    private func chips(_ c: HomePresentation.ChipCounts, onTap: @escaping (HomePresentation.Chip) -> Void) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip("안 읽음 \(c.unread)", id: "home.pill.unread") { onTap(.unread) }
                chip("실패 \(c.failed)", id: "home.pill.failed", alert: c.failed > 0) { onTap(.failed) }
                chip("답변 중 \(c.answering)", id: "home.pill.answering") { onTap(.answering) }
            }
        }
        .padding(.top, -6)
    }

    private func chip(_ title: String, id: String, alert: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 13, weight: alert ? .semibold : .regular))
                .foregroundStyle(alert ? Theme.warn : Theme.text)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Theme.chip, in: Capsule())
                .frame(minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier(id)
    }

    // MARK: 섹션

    @ViewBuilder
    private func sectionView(_ section: HomePresentation.Section, _ s: HomePresentation.Sections) -> some View {
        switch section {
        case .attention:
            sectionBox("확인 필요", count: s.attentionCount, id: "home.section.attention",
                       trailing: ("편지함", "home.section.attention.more", { navigation.openList(.inbox) })) {
                if s.tickerStale { tickerBanner }
                ForEach(Array(s.attention.enumerated()), id: \.element.id) { index, row in
                    if index > 0 || s.tickerStale { divider }
                    attentionRow(row)
                }
            }
        case .answering:
            sectionBox("답변 중", count: s.answeringCount, id: "home.section.answering", trailing: nil) {
                ForEach(Array(s.answering.enumerated()), id: \.element.id) { index, row in
                    if index > 0 { divider }
                    answeringRow(row)
                }
            }
        case .recent:
            sectionBox("최근 대화", count: nil, id: "home.section.recent",
                       trailing: ("모두 보기", "home.section.recent.more", { navigation.openList(.chat) })) {
                ForEach(Array(s.recent.enumerated()), id: \.element.chatId) { index, conversation in
                    if index > 0 { divider }
                    recentRow(conversation)
                }
            }
        }
    }

    private var divider: some View { Divider().overlay(Theme.hairline).padding(.leading, 14) }

    private var tickerBanner: some View {
        Text("예약 실행기 중단 · 맥에서 Hermes 상태 확인 필요")
            .font(.footnote)
            .foregroundStyle(Theme.warn)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Theme.warn, lineWidth: 1))
            .padding(8)
            .accessibilityIdentifier("home.tickerBanner")
    }

    /// 머리(작은 자간 라벨 + 개수, 오른쪽 링크)와 카드 하나.
    private func sectionBox<Content: View>(_ title: String, count: Int?, id: String,
                                           trailing: (label: String, id: String, action: () -> Void)?,
                                           @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            // 머리 줄은 44pt 높이: 오른쪽 링크의 누르는 영역이 카드와 겹치지 않고, 링크가 없는 머리도 같은 높이다.
            HStack(alignment: .center) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    SectionLabel(title)
                    if let count {
                        Text("\(count)")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(Theme.strong)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(count.map { "\(title) \($0)개" } ?? title)
                .accessibilityAddTraits(.isHeader)
                Spacer()
                if let trailing {
                    Button(action: trailing.action) {
                        Text(trailing.label)
                            .font(.subheadline)
                            .foregroundStyle(Theme.accent)
                            .padding(.leading, 16)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier(trailing.id)
                }
            }
            .frame(minHeight: 44)
            VStack(spacing: 0) { content() }
                .themeCard()
                .accessibilityElement(children: .contain)
        }
        // 44pt 머리 줄 위쪽 여백만큼 섹션 사이를 당긴다(링크 영역은 위 카드와 여전히 겹치지 않는다).
        .padding(.top, -8)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(id)
    }

    @ViewBuilder
    private func attentionRow(_ row: HomePresentation.AttentionRow) -> some View {
        switch row {
        case .prompt(let item):
            let title = HomePresentation.promptChatId(item).flatMap { store.conversation($0)?.title }
            homeRow(title: HomePresentation.promptTitle(item),
                    subtitle: HomePresentation.promptSubtitle(item, conversationTitle: title), subtitleColor: Theme.muted,
                    id: "home.attention.prompt", hint: "카드 보기", action: { navigation.openInboxItem(item.id) }) {
                iconTile(inboxIcon(item.prompt?.kind ?? item.kind), tint: Theme.accent)
            } trailing: {
                Text("보기")
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Theme.chip, in: Capsule())
            }
        case .failing(let job):
            homeRow(title: job.name, subtitle: HomePresentation.failingSubtitle(job), subtitleColor: Theme.warn,
                    id: "home.attention.failing", action: { navigation.openJob(job.id) }) {
                iconTile("exclamationmark", tint: Theme.warn)
            } trailing: { chevron }
        }
    }

    @ViewBuilder
    private func answeringRow(_ row: HomePresentation.AnsweringRow) -> some View {
        switch row {
        case .conversation(let conversation):
            homeRow(title: conversation.title ?? "새 대화", subtitle: "답변 중", subtitleColor: Theme.accent,
                    id: "home.answering.chat", action: { navigation.openChat(conversation.chatId) }) {
                spinner
            } trailing: { chevron }
        case .job(let job):
            homeRow(title: job.name, subtitle: job.failureStreak > 0 ? "실행 중 · 연속 실패 \(job.failureStreak)회" : "실행 중",
                    subtitleColor: Theme.accent,
                    id: "home.answering.job", action: { navigation.openJob(job.id) }) {
                spinner
            } trailing: { chevron }
        }
    }

    private func recentRow(_ conversation: Conversation) -> some View {
        let date = Date(serverTimestamp: conversation.lastActiveAt)
        return homeRow(title: conversation.title ?? "새 대화", subtitle: conversation.lastMessage.map(MarkdownPlain.text),
                       subtitleColor: Theme.muted, id: "home.recent.chat",
                       value: date?.formatted(.relative(presentation: .named)),
                       action: { navigation.openChat(conversation.chatId) }) {
            // 프로필을 지원하지 않는 서버면 기본 말풍선만 그린다.
            ProfileAvatarView(name: store.profileChatSupported ? conversation.profile : nil, size: 34)
        } trailing: {
            if let date {
                Text(date, format: .relative(presentation: .named))
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(.footnote).foregroundStyle(Theme.muted).accessibilityHidden(true)
    }

    private var spinner: some View {
        ProgressView().controlSize(.small).tint(Theme.accent).accessibilityHidden(true)
    }

    private func iconTile(_ systemName: String, tint: Color) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: 34, height: 34)
            .background(Theme.chip, in: RoundedRectangle(cornerRadius: 34 * 0.28, style: .continuous))
            .accessibilityHidden(true)
    }

    /// 한 줄: 왼쪽 34pt 칸(아이콘·스피너·프로필) · 제목과 아래 줄 · 오른쪽(시각·보기·›). 줄 전체가 버튼이다.
    /// VoiceOver는 `제목, 아래 줄`(+ 값·힌트)만 읽는다(스피너·›·아이콘은 읽지 않는다).
    private func homeRow<Leading: View, Trailing: View>(
        title: String, subtitle: String?, subtitleColor: Color, id: String, value: String? = nil, hint: String? = nil,
        action: @escaping () -> Void,
        @ViewBuilder leading: () -> Leading, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                leading().frame(width: 34, height: 34)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(Theme.strong)
                        .lineLimit(1)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(subtitleColor)
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 8)
                trailing()
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(minHeight: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(HomePresentation.rowLabel(title: title, subtitle: subtitle))
        .accessibilityValue(value ?? "")
        .accessibilityHint(hint ?? "")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier(id)
    }

    // MARK: 입력 알약

    private var askPill: some View {
        HStack(spacing: 6) {
            Button {
                navigation.openNewChat(dictate: false)
            } label: {
                Text("Hermes에게 물어보기")
                    .foregroundStyle(Theme.placeholder)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Hermes에게 물어보기")
            .accessibilityHint("새 대화 화면 열기")
            .accessibilityIdentifier("home.ask")
            ComposerCircleButton(systemName: "mic.fill", fill: Theme.primary, foreground: Theme.onPrimary,
                                 label: "받아쓰기로 새 대화", identifier: "home.mic") {
                navigation.openNewChat(dictate: true)
            }
        }
        .padding(.leading, 18)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(Theme.surface, in: Capsule())
        .overlay(Capsule().strokeBorder(Theme.composerBorder, lineWidth: 1))
        .shadow(color: .black.opacity(scheme == .dark ? 0.45 : 0.12), radius: 14, x: 0, y: 6)
        .padding(.horizontal)
        .padding(.vertical, 8)
    }
}

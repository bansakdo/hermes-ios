// 구현 목적: 승인·질문·기억·그룹 계획 프롬프트 카드. 열려 있으면 응답 버튼, 닫혔으면 상태 라벨만 보인다.
// 그룹 계획(group_plan)은 대화 화면과 같은 GroupPlanCard로 그리고, `고치기`는 그 그룹 대화를 연다.
import SwiftUI

/// 카드 문구 규칙(화면 없이 검증할 수 있게 분리).
enum PromptText {
    /// 카드를 어떤 모양으로 그릴지. 그룹 계획은 질문 카드(자유 입력 → text)로 그리면 서버가 받지 않는다(choice 필요).
    enum Style: Equatable { case memory, approval, plan, proposal, question }

    static func style(_ prompt: Prompt) -> Style {
        switch prompt.kind {
        case "memory": .memory
        case "approval": .approval
        case "group_plan": .plan
        case "group_proposal": .proposal
        default: .question
        }
    }

    static func title(_ prompt: Prompt) -> String {
        switch style(prompt) {
        case .memory: MemoryPromptText.header(prompt)
        case .approval: "⚠️ 승인 요청"
        case .plan: GroupPlanText.title
        case .proposal: GroupProposalText.title
        case .question: "❓ 질문"
        }
    }

    static func choiceLabel(_ action: PromptAction) -> String {
        switch action.choice {
        case "once": "한 번 허용"
        case "session": "이 세션 동안 허용"
        case "always": "항상 허용"
        case "deny": "거절"
        default: action.label
        }
    }

    /// 닫힌 프롬프트의 상태 라벨. 열려 있으면 nil.
    static func statusLabel(_ prompt: Prompt) -> String? {
        if prompt.kind == "memory" { return MemoryPromptText.statusLabel(prompt) }
        if prompt.kind == "group_proposal" { return GroupProposalText.statusLabel(prompt) }
        switch prompt.state {
        case "open": return nil
        case "answered":
            switch prompt.kind {
            case "approval": return prompt.answer == "deny" ? "거절됨" : "승인됨"
            default: return "답변함"
            }
        case "expired": return "만료됨"
        default: return "처리됨"
        }
    }
}

/// 기억 저장 요청 카드 문구(kind memory).
enum MemoryPromptText {
    static func header(_ p: Prompt) -> String {
        p.payload.origin == "background_review" ? "🧠 기억 정리 요청" : "🧠 기억 저장 요청"
    }

    /// `기본 · 나에 대한 정보 · 기억 정리 · 10월 9일`. 요청 시각(stagedAt)을 읽을 수 없으면 날짜는 뺀다.
    static func meta(_ p: Prompt, now: Date = Date(), calendar: Calendar = .current) -> String {
        let target = p.payload.target == "user" ? "나에 대한 정보" : "메모"
        let origin = p.payload.origin == "background_review" ? "기억 정리" : "대화 중"
        let staged = p.payload.stagedAt.flatMap { stagedText($0, now: now, calendar: calendar) } ?? ""
        return [profileLabel(p), target, origin, staged].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    /// 프로필 이름: 서버가 준 표시 이름. 기본 프로필이 id(`default`)로 온 카드(이전 플러그인)는 `기본`.
    static func profileLabel(_ p: Prompt) -> String {
        let name = p.payload.profileName ?? p.payload.profile ?? ""
        return p.payload.profile == "default" && name == "default" ? "기본" : name
    }

    /// 요청 시각: 오늘이면 `오늘 09:05`, 올해면 `10월 9일`, 그 전이면 `2025년 12월 31일`. 읽을 수 없으면 nil.
    static func stagedText(_ iso: String, now: Date, calendar: Calendar) -> String? {
        guard let date = Date(serverTimestamp: iso) else { return nil }
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute], from: date)
        if calendar.isDate(date, inSameDayAs: now) {
            return "오늘 " + String(format: "%02d:%02d", c.hour ?? 0, c.minute ?? 0)
        }
        let day = "\(c.month ?? 0)월 \(c.day ?? 0)일"
        return c.year == calendar.component(.year, from: now) ? day : "\(c.year ?? 0)년 \(day)"
    }

    static func statusLabel(_ p: Prompt) -> String? {
        switch p.state {
        case "open":
            if p.payload.stale == true { return "오래된 요청 · 반영 불가" }
            if let code = p.payload.error { return "반영 실패: \(MemoryPresentation.reason(code))" }
            return nil
        case "answered": return p.answer == "reject" ? "거절됨" : "승인됨"
        default: return "처리됨"
        }
    }

    /// 카드가 보일 응답 버튼의 choice 값. 닫힘은 없음, stale은 거절만, 그 밖의 열림(실패 포함)은 승인·거절.
    static func choices(_ p: Prompt) -> [String] {
        guard p.state == "open" else { return [] }
        return p.payload.stale == true ? ["reject"] : ["approve", "reject"]
    }
}

struct PromptCard: View {
    let prompt: Prompt
    @Environment(InboxStore.self) private var inbox
    // 계획 카드에만 쓴다(기억 시트처럼 둘이 없는 곳에서도 카드가 뜨게 선택 사항).
    @Environment(ChatStore.self) private var store: ChatStore?
    @Environment(AppNavigation.self) private var navigation: AppNavigation?
    @State private var sending = false
    /// 목록 셀 안이면 적던 글을 화면(ChatRowMemory)이 prompt id로 든다: 위로 올려 앞 내용을 다시 읽고 돌아와도 남는다.
    @Environment(ChatRowMemory.self) private var memory: ChatRowMemory?
    @State private var localText = ""

    private var text: Binding<String> {
        guard let memory else { return $localText }
        let id = prompt.id
        return Binding(get: { memory.draft(id) }, set: { memory.setDraft($0, for: id) })
    }

    private var isApproval: Bool { prompt.kind == "approval" }
    private var isMemory: Bool { prompt.kind == "memory" }

    private var title: String { PromptText.title(prompt) }

    var body: some View {
        if PromptText.style(prompt) == .plan {
            GroupPlanCard(prompt: prompt, names: GroupPresentation.names(store?.profiles ?? [])) {
                if let chatId = GroupPlanText.reviseChatId(prompt) { navigation?.openChat(chatId) }
            }
        } else if PromptText.style(prompt) == .proposal {
            GroupProposalCard(prompt: prompt, names: GroupPresentation.names(store?.profiles ?? []))
        } else {
            card
        }
    }

    @ViewBuilder
    private var memoryBody: some View {
        Text(MemoryPromptText.meta(prompt)).font(.footnote).foregroundStyle(Theme.muted)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array((prompt.payload.lines ?? []).enumerated()), id: \.offset) { _, line in
                memoryLine(line)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.chip, in: .rect(cornerRadius: 8))
    }

    @ViewBuilder
    private func memoryLine(_ line: MemoryChangeLine) -> some View {
        switch line.op {
        case "add":
            Text("+ \(line.text ?? "")").font(.subheadline).foregroundStyle(Theme.accent)
        case "remove":
            Text("− \(line.text ?? "")").font(.subheadline).strikethrough().foregroundStyle(Theme.muted)
        default:
            VStack(alignment: .leading, spacing: 2) {
                Text(line.before ?? "").font(.subheadline).strikethrough().foregroundStyle(Theme.muted)
                Text("→ \(line.after ?? "")").font(.subheadline).foregroundStyle(Theme.text)
            }
        }
    }

    private var card: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .font(.headline)
                .foregroundStyle(Theme.strong)
            if isMemory {
                memoryBody
            } else if isApproval {
                if let command = prompt.payload.command {
                    Text(command)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .foregroundStyle(Theme.text)
                        .padding(8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.chip, in: .rect(cornerRadius: 8))
                }
                if let description = prompt.payload.description {
                    Text(description).font(.subheadline).foregroundStyle(Theme.text)
                }
            } else if let question = prompt.payload.question {
                Text(question).font(.subheadline).foregroundStyle(Theme.text)
            }
            if let status = PromptText.statusLabel(prompt) {
                Text(status)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(Theme.muted)
                    .accessibilityIdentifier("prompt.status")
            }
            if PromptText.statusLabel(prompt) == nil || (isMemory && prompt.state == "open") {
                controls
            }
            if let error = inbox.answerErrors[prompt.id] {
                Text(error)
                    .font(.footnote)
                    .foregroundStyle(Theme.warn)
                    .accessibilityIdentifier("prompt.error")
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .themeCard()
        .disabled(sending)
    }

    @ViewBuilder
    private var controls: some View {
        if isMemory {
            ForEach(MemoryPromptText.choices(prompt), id: \.self) { choice in
                Button { send { await inbox.choose(prompt, choice) } } label: {
                    Text(choice == "approve" ? "승인" : "거절").frame(maxWidth: .infinity)
                }
                .promptButtonStyle(primary: choice == "approve")
            }
        } else if isApproval {
            ForEach(prompt.payload.actions ?? [], id: \.choice) { action in
                Button {
                    send { await inbox.choose(prompt, action.choice) }
                } label: {
                    Text(PromptText.choiceLabel(action)).frame(maxWidth: .infinity)
                }
                .promptButtonStyle(primary: action.choice == "once")
            }
        } else {
            let choices = prompt.payload.choices ?? []
            ForEach(Array(choices.enumerated()), id: \.offset) { index, choice in
                Button { send { await inbox.choose(prompt, choice) } } label: {
                    HStack {
                        Text(choice)
                        if prompt.payload.recommended?.contains(index) == true {
                            // 추천 선택지는 주 캡슐(primary 바탕) 위에 놓이므로 onPrimary로 읽힌다.
                            Text("추천").font(.caption.weight(.semibold)).foregroundStyle(Theme.onPrimary)
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
                .promptButtonStyle(primary: prompt.payload.recommended?.contains(index) == true)
            }
            if prompt.payload.skippable == true, let skipText = prompt.payload.skipText {
                Button { send { await inbox.answer(prompt.id, text: skipText) } } label: {
                    Text("건너뛰기").frame(maxWidth: .infinity)
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
            }
            HStack {
                TextField("직접 입력", text: text)
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(Theme.bg, in: Capsule())
                    .overlay(Capsule().strokeBorder(Theme.hairline, lineWidth: 1))
                Button("보내기") {
                    let typed = text.wrappedValue
                    send { await inbox.answer(prompt.id, text: typed) }
                }
                .buttonStyle(SecondaryCapsuleButtonStyle())
                .disabled(text.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func send(_ answer: @escaping @MainActor () async -> Bool) {
        sending = true
        Task {
            _ = await answer()
            sending = false
        }
    }
}

private extension View {
    /// 주 행동(승인, 추천 선택지)은 PrimaryCapsule, 나머지는 SecondaryCapsule.
    @ViewBuilder func promptButtonStyle(primary: Bool) -> some View {
        if primary { buttonStyle(PrimaryCapsuleButtonStyle()) } else { buttonStyle(SecondaryCapsuleButtonStyle()) }
    }
}

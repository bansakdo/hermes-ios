// 구현 목적: 이 프로필의 승인 대기 기억 카드 목록 시트. 편지함의 열린 기억 항목(kind memory)을 PromptCard로 보인다
// (기억 전용 카드 모양은 Task 6).
import SwiftUI

struct MemoryPendingSheet: View {
    let profile: String
    let displayName: String
    @Environment(InboxStore.self) private var inbox
    @Environment(\.dismiss) private var dismiss

    private var prompts: [Prompt] { inbox.openMemoryPrompts(profile: profile) }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if prompts.isEmpty {
                        Text("승인 대기 없음")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .padding(.top, 40)
                            .accessibilityIdentifier("memory.pending.empty")
                    }
                    ForEach(prompts) { PromptCard(prompt: $0) }
                }
                .padding(16)
            }
            .background(Theme.bg)
            .navigationTitle("승인 대기 · \(displayName)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                CancelToolbarItem(placement: .confirmationAction, label: "닫기", identifier: "memory.pending.close") { dismiss() }
            }
        }
    }
}

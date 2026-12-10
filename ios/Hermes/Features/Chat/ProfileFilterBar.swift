// 구현 목적: 대화 목록·보관함 위의 프로필 칩 줄(편지함 칩과 같은 모양). 고른 칩은 강조색 바탕.
import SwiftUI

struct ProfileFilterBar: View {
    typealias Chip = ConversationProfileFilter.Chip
    let chips: [Chip]
    let selected: ConversationProfileFilter.Selection
    /// 접근성 식별자 접두사(`conversations`·`archived`).
    let idPrefix: String
    let onSelect: (ConversationProfileFilter.Selection) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(chips) { chip in chipButton(chip).id(chip.id) }
                }
                .padding(.horizontal, 16)
            }
            .scrollClipDisabled()
            .onAppear { proxy.scrollTo(selected.raw) }
            .onChange(of: selected) { _, s in withAnimation { proxy.scrollTo(s.raw) } }
        }
        .accessibilityIdentifier("\(idPrefix).profileChips")
    }

    private func chipButton(_ chip: Chip) -> some View {
        let isSelected = chip.selection == selected
        return Button { onSelect(chip.selection) } label: {
            InboxChipLabel(selected: isSelected) {
                if let name = chip.avatarName { ProfileAvatarView(name: name, size: 20) }
                // 가로 스크롤 안에서는 글이 줄지 않으므로 긴 이름은 직접 줄인다.
                Text(chip.title.count > 14 ? chip.title.prefix(13) + "…" : chip.title).lineLimit(1)
                Text("\(chip.count)").foregroundStyle(isSelected ? Theme.onPrimary.opacity(0.8) : Theme.muted)
            }
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(chip.title) \(chip.count)개")
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityIdentifier("\(idPrefix).profileChip.\(chip.id)")
    }
}

extension View {
    /// 칩 줄을 List 첫 줄로 쓴다(편지함 칩 줄과 같은 방식: 여백·구분선·배경 없음).
    func profileFilterRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
            .listRowSeparator(.hidden)
    }
}

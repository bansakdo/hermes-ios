// 구현 목적: 선택한 모델의 추론 강도 칩 한 줄. 대화 모델 시트와 작업 폼이 같은 D2 규칙으로 쓴다.
// D2: 단계는 모델마다 서버가 준 efforts. 기본 단계는 그 칩 밑의 `기본` 표시로 알리고, 선택 없음(nil)은 기본을 따른다.
// 기본 단계를 efforts에서 찾지 못할 때만 맨 앞 `기본` 칩이 남는다. 지원 안 함·지원 여부 모름 안내는 여기서만 정한다.
import SwiftUI

/// 칩 표시·선택 규칙(순수).
enum EffortChipLogic {
    /// `기본` 표시가 붙는 단계. 기본 단계를 모르거나 efforts에 없으면 nil.
    static func markedDefault(efforts: [String], defaultValue: String?) -> String? {
        guard let defaultValue, efforts.contains(defaultValue) else { return nil }
        return defaultValue
    }

    /// 맨 앞 `기본` 칩: 되돌릴 수 있는 곳에서, 표시할 칩이 없을 때만.
    static func showsLeadingDefault(allowsDefault: Bool, marked: String?) -> Bool { allowsDefault && marked == nil }

    /// 단계 칩이 선택된 모양인지. 선택 없음은 기본 단계를 고른 것으로 그린다.
    static func isSelected(_ value: String, selection: String?, marked: String?) -> Bool {
        selection == value || (selection == nil && marked == value)
    }

    /// 단계 칩을 눌렀을 때의 새 선택. 기본 단계는 `기본을 따름`(nil)으로 돌아간다.
    static func selection(tapping value: String, marked: String?, allowsDefault: Bool) -> String? {
        allowsDefault && value == marked ? nil : value
    }

    /// VoiceOver 이름.
    static func label(_ value: String, isDefault: Bool) -> String { isDefault ? "\(value), 기본" : value }
}

struct EffortChips: View {
    let model: CatalogModel
    @Binding var selection: String?
    /// 접근성 식별자 접두어(`modelSheet.effort` → `modelSheet.effort.low`).
    let idPrefix: String
    /// 선택 없음일 때 서버가 쓰는 단계. 이 단계의 칩에 `기본` 표시가 붙는다.
    var defaultValue: String?
    /// false면 `기본을 따름`으로 되돌릴 수 없다(프로필처럼 단계가 늘 정해진 곳).
    var allowsDefault = true

    private var marked: String? {
        EffortChipLogic.markedDefault(efforts: model.efforts.map(\.value), defaultValue: defaultValue)
    }

    var body: some View {
        if !model.supportsReasoning {
            Text("추론 강도 설정 없음").font(.subheadline).foregroundStyle(Theme.muted)
        } else {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 8) {
                    if EffortChipLogic.showsLeadingDefault(allowsDefault: allowsDefault, marked: marked) {
                        chip("기본", selected: selection == nil, caption: nil) { selection = nil }
                    }
                    ForEach(model.efforts, id: \.value) { effort in
                        let isDefault = effort.value == marked
                        chip(effort.value,
                             selected: EffortChipLogic.isSelected(effort.value, selection: selection, marked: marked),
                             caption: isDefault ? "기본" : (marked == nil ? nil : " "),
                             label: EffortChipLogic.label(effort.value, isDefault: isDefault)) {
                            selection = EffortChipLogic.selection(tapping: effort.value, marked: marked, allowsDefault: allowsDefault)
                        }
                    }
                }
            }
            if !model.reasoningKnown {
                Text("지원 여부 알 수 없음 · 무시될 수 있음").font(.footnote).foregroundStyle(Theme.muted)
            }
        }
    }

    /// caption이 nil이면 표시 줄이 없고, " "이면 정렬용 빈 줄이다.
    private func chip(_ title: String, selected: Bool, caption: String?, label: String? = nil,
                      action: @escaping () -> Void) -> some View {
        VStack(spacing: 2) {
            Button(action: action) {
                Text(title).font(.subheadline)
                    .padding(.horizontal, 15).frame(minHeight: 44)
                    .foregroundStyle(selected ? Theme.onPrimary : Theme.text)
                    .background(selected ? Theme.accent : Theme.chip, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(label ?? title)
            .accessibilityIdentifier("\(idPrefix).\(title)")
            .accessibilityAddTraits(selected ? .isSelected : [])
            if let caption {
                Text(caption).font(.caption2).foregroundStyle(Theme.muted).accessibilityHidden(true)
            }
        }
    }
}

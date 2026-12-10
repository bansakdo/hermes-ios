// 구현 목적: 시트·편집 화면 툴바의 확인(✓)·취소(✕) 아이콘 버튼을 한곳에 둔다(사용자 결정 2026-11-25).
// 설계: ✕와 같은 시스템 툴바 버튼이고 ✓만 glassProminent+tint(label)·글리프(systemBackground)로 반전한다. 접근성 라벨은 예전 글자("저장" 등)를 유지한다.
import SwiftUI

/// ✓ 확인 버튼: 시스템 기본 툴바 버튼(glassProminent)에 반전색만 입힌다. 비활성은 시스템 비활성 모습이다.
struct ConfirmToolbarButton: View {
    var label: String = "저장"
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "checkmark").foregroundStyle(Theme.inverseGlyph)
        }
        .buttonStyle(.glassProminent)
        .tint(Theme.inverseFill)
        .disabled(disabled)
        .accessibilityLabel(label)
    }
}

/// ✕ 취소·닫기 버튼(표준 툴바 스타일).
struct CancelToolbarButton: View {
    var label: String = "취소"
    let action: () -> Void

    var body: some View {
        Button(action: action) { Image(systemName: "xmark").foregroundStyle(Theme.strong) }
            .accessibilityLabel(label)
    }
}

/// 툴바 항목 형태: 유리 바탕을 끄고 ✓ 원만 보인다.
struct ConfirmToolbarItem: ToolbarContent {
    var placement: ToolbarItemPlacement = .confirmationAction
    var label: String = "저장"
    var identifier: String? = nil
    var disabled: Bool = false
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: placement) {
            ConfirmToolbarButton(label: label, disabled: disabled, action: action)
                .accessibilityIdentifier(identifier ?? "confirm.save")
        }
    }
}

struct CancelToolbarItem: ToolbarContent {
    var placement: ToolbarItemPlacement = .cancellationAction
    var label: String = "취소"
    var identifier: String? = nil
    var disabled: Bool = false
    let action: () -> Void

    var body: some ToolbarContent {
        ToolbarItem(placement: placement) {
            CancelToolbarButton(label: label, action: action)
                .disabled(disabled)
                .accessibilityIdentifier(identifier ?? "confirm.cancel")
        }
    }
}

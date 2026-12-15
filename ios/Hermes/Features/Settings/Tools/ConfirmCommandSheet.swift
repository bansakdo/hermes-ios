// 구현 목적: 명령형 MCP를 저장하기 전 마지막 확인(시안 ConfirmCommand). 맥에서 실행될 정확한 명령 줄·env 이름·프로필을 보여 준다.
// 설계: UI 확인일 뿐 — 꺼진 채 저장·자동 시험·켜기 조건은 서버가 강제한다. env 값은 받지도 보이지도 않는다.
import SwiftUI

struct ConfirmCommandSheet: View {
    let commandLine: String
    let envKeys: [String]
    let profileLabel: String
    let onConfirm: () -> Void
    @Environment(\.dismiss) private var dismiss

    static let warning = "이 명령은 서버 맥에서 내 계정 권한으로 실행되고, 파일·네트워크에 접근 가능. 아는 출처의 명령인지 확인 필요."
    static let steps = "1. 꺼진 상태로 추가 · 2. 연결 시험 · 3. 통과하면 켜기"

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    commandBox
                    warningBox
                    VStack(alignment: .leading, spacing: 4) {
                        Text("저장 뒤 순서")
                        Text(Self.steps)
                        Text("추가 기록은 편지함에 남음")
                    }
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .lineSpacing(3)
                }
                .padding(.horizontal, 16)
                .padding(.top, 4)
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    onConfirm()
                } label: {
                    Text("꺼진 채 추가하고 시험").frame(maxWidth: .infinity, minHeight: 52)
                }
                .buttonStyle(PrimaryCapsuleButtonStyle())
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
                .accessibilityIdentifier("tools.confirmCommand.save")
            }
            .background(Theme.bg)
            .navigationTitle("맥에서 실행할 명령")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { CancelToolbarItem(identifier: "tools.confirmCommand.cancel") { dismiss() } }
        }
        .presentationDetents([.large, .medium])
    }

    private var commandBox: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(commandLine)
                .foregroundStyle(Theme.strong)
                .textSelection(.enabled)
                .accessibilityIdentifier("tools.confirmCommand.line")
            if !envKeys.isEmpty {
                Text("환경 변수: \(envKeys.joined(separator: ", "))").foregroundStyle(Theme.muted)
            }
            Text("프로필: \(profileLabel)").foregroundStyle(Theme.muted)
        }
        .font(.system(size: 13, design: .monospaced))
        .lineSpacing(3)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Theme.hairline, lineWidth: 1))
    }

    private var warningBox: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.warn)
                .accessibilityHidden(true)
            Text(Self.warning)
                .font(.system(size: 13))
                .foregroundStyle(Theme.text)
                .lineSpacing(3)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Theme.warn.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

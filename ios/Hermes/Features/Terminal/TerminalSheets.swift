// 구현 목적: 터미널 화면에 겹쳐 뜨는 것들. 처음 접속 시트(시안 3), 서버 키 변경 화면(시안 8), 자주 쓰는 명령 시트(시안 6), 텍스트 선택 시트(D11).
// 설계: 지문 신뢰·취소는 `TerminalConnection`으로 되돌리고, 명령은 입력 콜백으로 내보낸다. 색은 `Theme` 토큰만 쓴다.
import SwiftUI
import UIKit

enum HostKeyDisplay {
    /// `ssh-ed25519` → `ED25519`처럼 시안에 보이는 키 종류 이름.
    static func algorithmLabel(_ algorithm: String) -> String {
        switch algorithm {
        case "ssh-ed25519": return "ED25519"
        case "ssh-rsa": return "RSA"
        case let a where a.hasPrefix("ecdsa-"): return "ECDSA"
        default: return algorithm.uppercased()
        }
    }

    /// 설정 행용 축약: `SHA256:q3VxJ0b7…iX9Lk` → `SHA256:q3Vx…9Lk`. 짧으면 그대로.
    static func shortFingerprint(_ fingerprint: String) -> String {
        guard fingerprint.count > 18 else { return fingerprint }
        return String(fingerprint.prefix(11)) + "…" + String(fingerprint.suffix(3))
    }
}

struct FilledButtonStyle: ButtonStyle {
    /// destructive는 삭제 동작(키 다시 만들기·지문 지우기)의 빨강, warn은 경고 동작(새 지문 신뢰).
    enum Kind { case primary, warn, destructive, outline }
    let kind: Kind

    func makeBody(configuration: Configuration) -> some View {
        let fill: Color = switch kind { case .primary: Theme.primary; case .warn: Theme.warn; case .destructive: Theme.destructive; case .outline: Theme.surface }
        let text: Color = switch kind { case .outline: Theme.strong; case .destructive: Theme.onBadge; case .primary, .warn: Theme.onPrimary }
        configuration.label
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(text)
            .frame(maxWidth: .infinity, minHeight: 50)
            .background(fill, in: Capsule())
            .overlay(Capsule().stroke(Theme.hairline, lineWidth: kind == .outline ? 1 : 0))
            .opacity(configuration.isPressed ? 0.8 : 1)
    }
}

/// 시안 3: 처음 접속하는 서버의 지문을 보여 주고 신뢰를 받는다.
struct TerminalTrustSheet: View {
    let host: String
    let key: StoredHostKey
    let onTrust: () -> Void
    let onCancel: () -> Void

    private var trustMessage: AttributedString {
        var name = AttributedString(host)
        name.font = .system(size: 13, weight: .semibold)
        name.foregroundColor = Theme.strong
        return name + AttributedString("의 서버 지문. 맥에서 확인한 값과 같으면 신뢰.")
    }

    var body: some View {
        VStack(spacing: 0) {
            Image(systemName: "checkmark.shield")
                .font(.system(size: 24))
                .foregroundStyle(Theme.accent)
                .padding(.bottom, 8)
                .accessibilityHidden(true)
            Text("처음 접속하는 서버")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.strong)
            Text(trustMessage)
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center)
                .padding(.top, 6)
            VStack(alignment: .leading, spacing: 2) {
                Text(HostKeyDisplay.algorithmLabel(key.algorithm))
                Text(key.fingerprint)
            }
            .font(.system(size: 13, design: .monospaced))
            .foregroundStyle(Theme.strong)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.bg, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.surfaceBorder, lineWidth: 1))
            .textSelection(.enabled)
            .padding(.top, 16)
            Button("신뢰하고 접속", action: onTrust)
                .buttonStyle(FilledButtonStyle(kind: .primary))
                .accessibilityIdentifier("terminal.trust")
                .padding(.top, 16)
            Button("취소", action: onCancel)
                .buttonStyle(FilledButtonStyle(kind: .outline))
                .accessibilityIdentifier("terminal.trust.cancel")
                .padding(.top, 10)
        }
        .padding(.horizontal, 20)
        .padding(.top, 22)
        .padding(.bottom, 12)
        .presentationDetents([.height(400)])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(40)
    }
}

/// 시안 8: 저장한 지문과 다르면 접속을 멈추고 두 지문을 나란히 보여 준다.
struct HostKeyChangedView: View {
    let stored: StoredHostKey
    let presented: StoredHostKey
    let onClose: () -> Void
    let onTrustNew: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Label("서버 키 변경됨", systemImage: "exclamationmark.triangle")
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(Theme.warn)
            Text("저장한 지문과 다른 서버가 응답해서 접속을 멈춤. 맥을 다시 설치했거나 SSH 키를 바꾼 게 아니면 신뢰하지 말 것.")
                .font(.system(size: 15))
                .foregroundStyle(Theme.text)
                .padding(.top, 10)
            VStack(alignment: .leading, spacing: 8) {
                fingerprint("저장됨", stored.fingerprint)
                fingerprint("지금", presented.fingerprint)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Theme.warn.opacity(0.5), lineWidth: 1))
            .padding(.top, 16)
            Button("닫기", action: onClose)
                .buttonStyle(FilledButtonStyle(kind: .outline))
                .accessibilityIdentifier("terminal.hostkey.close")
                .padding(.top, 18)
            Button("새 지문 신뢰", action: onTrustNew)
                .buttonStyle(FilledButtonStyle(kind: .warn))
                .accessibilityIdentifier("terminal.hostkey.trust")
                .padding(.top, 10)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Theme.bg)
    }

    private func fingerprint(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label).font(.system(size: 12, weight: .semibold)).foregroundStyle(Theme.label)
            Text(value).font(.system(size: 13, design: .monospaced)).foregroundStyle(Theme.strong)
        }
    }
}

/// 시안 6: 누르면 `명령 + \r`, 길게 누르면 입력만. 추가·삭제(스와이프)는 `TerminalSettings.commands`에 저장한다.
struct QuickCommandsSheet: View {
    @Environment(TerminalSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss
    /// nil이면 설정에서 여는 관리 모드다(목록 추가·삭제만, 실행·입력 없음).
    var onRun: ((String) -> Void)?
    var onInsert: ((String) -> Void)?

    @State private var adding = false
    @State private var newName = ""
    @State private var newCommand = ""

    var body: some View {
        VStack(spacing: 0) {
            Text("자주 쓰는 명령")
                .font(.system(size: 17, weight: .bold))
                .foregroundStyle(Theme.strong)
                .padding(.top, 22)
                .padding(.bottom, 14)
            List {
                ForEach(settings.commands) { item in
                    row(item)
                        .listRowInsets(EdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16))
                        .listRowBackground(Theme.bg)
                        .listRowSeparatorTint(Theme.hairline)
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button { settings.commands.removeAll { $0.id == item.id } } label: { Label("삭제", systemImage: "trash") }
                                .tint(Theme.destructive)
                        }
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .environment(\.defaultMinListRowHeight, 0)
            .clipShape(RoundedRectangle(cornerRadius: 18))
            .overlay(RoundedRectangle(cornerRadius: 18).stroke(Theme.surfaceBorder, lineWidth: 1))
            .padding(.horizontal, 20)
            Text(onRun == nil ? "밀어서 삭제." : "누르면 바로 실행. 길게 누르면 입력만 하고 실행 안 함.")
                .font(.system(size: 13))
                .foregroundStyle(Theme.muted)
                .padding(.top, 10)
            Button { adding = true } label: {
                Label("명령 추가", systemImage: "plus")
            }
            .buttonStyle(FilledButtonStyle(kind: .outline))
            .accessibilityIdentifier("terminal.quick.add")
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .presentationDetents([.medium, .large])
        .presentationBackground(Theme.surface)
        .presentationCornerRadius(40)
        .accessibilityIdentifier("terminal.quick.sheet")
        .alert("명령 추가", isPresented: $adding) {
            TextField("이름", text: $newName)
            TextField("명령", text: $newCommand)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("추가") {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                let command = newCommand.trimmingCharacters(in: .whitespacesAndNewlines)
                if !command.isEmpty {
                    settings.commands.append(QuickCommand(name: name.isEmpty ? command : name, command: command))
                }
                newName = ""
                newCommand = ""
            }
            Button("취소", role: .cancel) { newName = ""; newCommand = "" }
        }
    }

    private func row(_ item: QuickCommand) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.strong)
                Text(item.command)
                    .font(.system(size: 12.5, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            if onRun != nil {
                Image(systemName: "play.fill")
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.accent)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { if let onRun { onRun(item.command); dismiss() } }
        .onLongPressGesture { if let onInsert { onInsert(item.command); dismiss() } }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(onRun == nil ? [] : .isButton)
        .accessibilityAction(named: "입력만") { if let onInsert { onInsert(item.command); dismiss() } }
    }
}

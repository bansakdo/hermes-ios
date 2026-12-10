// 구현 목적: 프로필 아이콘 편집 시트(M13 시안 7·8). 이모지 탭은 자주 쓰는 이모지 12개(이모지 키보드로 아무 이모지나 가능)와
// 배경색 24개 + `직접 고르기`(ColorPicker·`#RRGGBB` 입력), 사진 탭은 사진 고르기(가운데 정사각형 256px)·사진 지우기.
// 디자인 패턴: 시트 안에서는 초안만 바꾸고 `저장`할 때 ProfileEditor.saveIcon으로 한 번에 보낸다. 실패하면 시트와 초안이 그대로 남는다.
// 색: 사용자가 고른 배경색(팔레트·미리보기)만 Theme 밖의 색이다. `사진 지우기`는 삭제 동작이라 Theme.destructive.
import PhotosUI
import SwiftUI
import UIKit

/// 아이콘 편집에 쓰는 고정 목록과 순수 계산(테스트 대상).
enum ProfileIconChoices {
    /// 자주 쓰는 이모지 12개(시안 7 순서).
    static let emoji = ["📈", "💬", "🎬", "🪙", "🧪", "📝", "🛠️", "🤖", "📊", "🧠", "🗂️", "🚀"]

    /// 배경색 24개(시안 7 순서, 8개씩 3줄).
    static let colors = [
        "#6B6860", "#3A3A44", "#0E7C86", "#139CA8", "#2E8B57", "#5BA36B", "#3D5BA9", "#5C7CFA",
        "#1F6FB2", "#8A3FA0", "#B05CC9", "#D6336C", "#CF4A30", "#E8590C", "#F08C00", "#9A5B00",
        "#C9A227", "#8D6E63", "#495057", "#7B8794", "#0B7285", "#364FC7", "#862E9C", "#A61E4D",
    ]

    /// 사용자가 친 색상 코드를 `#RRGGBB`(대문자)로 맞춘다. `#`은 없어도 되고 앞뒤 공백은 무시한다. 틀리면 nil.
    static func normalizedHex(_ text: String) -> String? {
        var body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if body.hasPrefix("#") { body.removeFirst() }
        guard body.count == 6, body.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + body.uppercased()
    }

    /// 저장된 배경색을 시트에서 쓰는 모양(`#RRGGBB` 대문자)으로. 다른 클라이언트가 소문자로 써도(서버는 받는다)
    /// 손대지 않은 시트가 바뀐 것으로 보이지 않게 한다. 형식이 틀린 값은 그대로 둔다.
    static func editableColor(_ stored: String?) -> String? {
        stored.map { normalizedHex($0) ?? $0 }
    }

    /// 시트에 저장하지 않은 변경이 있나(`취소`·쓸어내리기 확인의 기준).
    static func iconChanged(emoji: String?, color: String?, photo: ProfilePhotoChange, saved: ProfileIcon) -> Bool {
        emoji != saved.emoji || color != editableColor(saved.color) || photo != .keep
    }

    /// 색상 코드 칸 아래 `색상 코드 확인 필요`를 보일지: 비어 있지 않고 형식이 틀릴 때.
    static func hexInvalid(_ text: String) -> Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalizedHex(text) == nil
    }

    /// ColorPicker가 준 색을 sRGB `#RRGGBB`로(넓은 색역 값은 0...1로 자른다).
    static func hex(from color: UIColor) -> String {
        let cg = CGColorSpace(name: CGColorSpace.sRGB)
            .flatMap { color.cgColor.converted(to: $0, intent: .defaultIntent, options: nil) } ?? color.cgColor
        let parts = (cg.components ?? [0, 0, 0]).map { min(1, max(0, $0)) }
        let rgb = parts.count >= 3 ? Array(parts.prefix(3)) : [parts[0], parts[0], parts[0]]
        return "#" + rgb.map { String(format: "%02X", Int(($0 * 255).rounded())) }.joined()
    }

    /// 이모지 한 글자인가(서버와 같은 기준의 근사: 그림 문자이거나 U+FE0F가 붙은 기호, 32바이트 이하).
    static func isEmoji(_ character: Character) -> Bool {
        guard String(character).utf8.count <= 32 else { return false }
        let scalars = character.unicodeScalars
        if scalars.contains(where: { $0.properties.isEmojiPresentation }) { return true }
        return scalars.first?.properties.isEmoji == true && scalars.contains { $0.value == 0xFE0F }
    }

    /// 이모지 키보드로 친 글에서 마지막 이모지 하나. 없으면 nil.
    static func lastEmoji(in text: String) -> String? {
        text.last(where: isEmoji).map(String.init)
    }
}

struct ProfileIconEditor: View {
    let editor: ProfileEditor
    @Environment(\.dismiss) private var dismiss

    private enum Tab: Hashable { case emoji, photo }

    @State private var tab: Tab = .emoji
    @State private var emoji: String?
    @State private var color: String?
    /// `직접 고르기`의 색상 코드 칸.
    @State private var hexText = ""
    @State private var photo: ProfilePhotoChange = .keep
    @State private var photoPreview: UIImage?
    @State private var photoItem: PhotosPickerItem?
    @State private var preparingPhoto = false
    @State private var photoError: String?
    @State private var typingEmoji = false
    @State private var started = false
    @State private var confirmLeave = false
    @FocusState private var hexFocused: Bool

    private var summary: ProfileSummary? { editor.detail?.summary }
    private var current: ProfileIcon { summary?.icon ?? ProfileIcon() }
    private var hasSavedPhoto: Bool { !(current.avatarEtag ?? "").isEmpty }
    private var hexInvalid: Bool { ProfileIconChoices.hexInvalid(hexText) }
    private var changed: Bool {
        ProfileIconChoices.iconChanged(emoji: emoji, color: color, photo: photo, saved: current)
    }
    private var canSave: Bool { changed && !hexInvalid && !editor.saving && !preparingPhoto }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        if let notice = editor.notice, !notice.isSuccess {
                            ProfileNoticeBanner(notice: notice) { Task { await editor.reload() } }
                                .padding(.horizontal, 16)
                                .padding(.bottom, 8)
                        }
                        preview
                            .frame(maxWidth: .infinity)
                            .padding(.top, 6)
                            .padding(.bottom, 18)
                        Picker("", selection: $tab) {
                            Text("이모지").tag(Tab.emoji)
                            Text("사진").tag(Tab.photo)
                        }
                        .pickerStyle(.segmented)
                        .padding(.horizontal, 16)
                        .accessibilityIdentifier("profileIcon.tabs")
                        if tab == .emoji { emojiTab } else { photoTab }
                    }
                    .padding(.bottom, 24)
                }
                // 색상 코드 칸을 고칠 때 행 전체(아래 안내 포함)가 키보드 위로 보이게 올린다.
                .onChange(of: hexFocused) { _, focused in
                    guard focused else { return }
                    Task {
                        try? await Task.sleep(for: .milliseconds(350))
                        withAnimation { proxy.scrollTo(Self.customColorID, anchor: .center) }
                    }
                }
                .background(Theme.bg)
                .navigationTitle("아이콘")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    CancelToolbarItem(identifier: "profileIcon.cancel") { if changed { confirmLeave = true } else { dismiss() } }
                    ConfirmToolbarItem(identifier: "profileIcon.save", disabled: !canSave) { Task { await save() } }
                }
                .background {
                    // 이모지 키보드 입력용 숨은 칸(이모지 머리말 오른쪽 버튼이 연다).
                    EmojiInputField(isActive: $typingEmoji) { picked in emoji = picked }
                        .frame(width: 1, height: 1)
                        .opacity(0.01)
                        .accessibilityHidden(true)
                }
            }
        }
        .interactiveDismissDisabled(changed)
        .confirmationDialog("저장하지 않은 변경", isPresented: $confirmLeave, titleVisibility: .visible) {
            Button("버리기") { dismiss() }
            Button("취소", role: .cancel) {}
        }
        .onAppear(perform: start)
        .onChange(of: photoItem) { _, item in
            guard let item else { return }
            photoItem = nil
            Task { await preparePhoto(item) }
        }
    }

    private func start() {
        guard !started else { return }
        started = true
        editor.clearNotice()
        emoji = current.emoji
        color = ProfileIconChoices.editableColor(current.color)
        hexText = color ?? ""
        tab = hasSavedPhoto ? .photo : .emoji
    }

    // MARK: 미리보기

    /// 고른 이모지·색을 넣은 프로필 항목(사진 etag는 따로 정한다).
    private func draftSummary(photoEtag: String?) -> ProfileSummary? {
        guard var s = summary else { return nil }
        s.icon = ProfileIcon(emoji: emoji, color: color, avatarEtag: photoEtag)
        return s
    }

    @ViewBuilder
    private var preview: some View {
        let size: CGFloat = 88
        if tab == .photo, photo == .keep, hasSavedPhoto, let s = draftSummary(photoEtag: current.avatarEtag) {
            ProfileAvatarView(profile: s, size: size)
        } else {
            let base = ProfileAvatarContent.make(name: summary?.name, summary: draftSummary(photoEtag: nil))
            ProfileAvatarFace(content: base, size: size, image: tab == .photo ? photoPreview : nil)
        }
    }

    // MARK: 이모지 탭

    private var emojiTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("이모지")
                Spacer()
                Button { typingEmoji = true } label: {
                    Image(systemName: "face.smiling")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(minWidth: 44, minHeight: 32)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("이모지 키보드")
                .accessibilityIdentifier("profileIcon.emojiKeyboard")
            }
            .padding(.leading, 24)
            .padding(.trailing, 12)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 6), spacing: 8) {
                ForEach(ProfileIconChoices.emoji, id: \.self) { item in
                    Button {
                        emoji = emoji == item ? nil : item
                    } label: {
                        Text(item)
                            .font(.system(size: 24))
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    .strokeBorder(emoji == item ? Theme.accent : Theme.hairline, lineWidth: emoji == item ? 2 : 1)
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(item)
                    .accessibilityAddTraits(emoji == item ? .isSelected : [])
                    .accessibilityIdentifier("profileIcon.emoji.\(item)")
                }
            }
            .padding(.horizontal, 16)

            SectionLabel("배경색").padding(.horizontal, 24).padding(.top, 14)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 8), spacing: 10) {
                ForEach(ProfileIconChoices.colors, id: \.self) { hex in
                    Button {
                        color = hex
                        hexText = hex
                    } label: {
                        swatch(hex, selected: color == hex)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hex)
                    .accessibilityAddTraits(color == hex ? .isSelected : [])
                    .accessibilityIdentifier("profileIcon.color.\(hex)")
                }
            }
            .padding(.horizontal, 16)

            customColorRow
                .id(Self.customColorID)
                .themeCard()
                .padding(.horizontal, 16)
                .padding(.top, 12)
        }
        .padding(.top, 16)
    }

    private func swatch(_ hex: String, selected: Bool) -> some View {
        ZStack {
            Circle().fill(ProfileAvatarColor.color(hex) ?? Theme.chip)
            if selected {
                Circle().strokeBorder(Theme.bg, lineWidth: 3)
                Circle().strokeBorder(Theme.accent, lineWidth: 2).padding(-3)
            }
        }
        .frame(width: 34, height: 34)
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }

    private var customColorRow: some View {
        HStack(spacing: 10) {
            // 잘못된 코드 안내는 같은 행 안에 둔다: 칸을 고치는 동안 키보드에 가리지 않게.
            VStack(alignment: .leading, spacing: 2) {
                Text("직접 고르기").foregroundStyle(Theme.strong)
                if hexInvalid {
                    Text("색상 코드 확인 필요")
                        .font(.footnote)
                        .foregroundStyle(Theme.warn)
                        .accessibilityIdentifier("profileIcon.hexInvalid")
                }
            }
            Spacer(minLength: 8)
            TextField("#RRGGBB", text: $hexText)
                .font(.system(size: 15, design: .monospaced))
                .foregroundStyle(hexInvalid ? Theme.warn : Theme.text)
                .multilineTextAlignment(.trailing)
                .keyboardType(.asciiCapable)
                .textInputAutocapitalization(.characters)
                .autocorrectionDisabled()
                .frame(maxWidth: 110)
                .focused($hexFocused)
                .accessibilityIdentifier("profileIcon.hex")
                .onChange(of: hexText) { _, text in
                    if let hex = ProfileIconChoices.normalizedHex(text) { color = hex }
                }
            ColorPicker("직접 고르기", selection: pickerColor, supportsOpacity: false)
                .labelsHidden()
                .accessibilityIdentifier("profileIcon.colorPicker")
        }
        .font(.system(size: 16))
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(minHeight: 48)
    }

    private var pickerColor: Binding<Color> {
        Binding {
            color.flatMap(ProfileAvatarColor.color) ?? Theme.accent
        } set: { picked in
            let hex = ProfileIconChoices.hex(from: UIColor(picked))
            color = hex
            hexText = hex
        }
    }

    // MARK: 사진 탭

    private var photoTab: some View {
        VStack(alignment: .leading, spacing: 8) {
            VStack(spacing: 0) {
                PhotosPicker(selection: $photoItem, matching: .images) {
                    HStack {
                        Text("사진 고르기")
                        Spacer()
                        if preparingPhoto { ProgressView() }
                    }
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .padding(.horizontal, 16)
                    .frame(minHeight: 48)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(preparingPhoto)
                .accessibilityIdentifier("profileIcon.pickPhoto")
                Divider().overlay(Theme.hairline).padding(.leading, 16)
                Button(action: removePhoto) {
                    Text("사진 지우기")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(Theme.destructive)
                        .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                        .padding(.horizontal, 16)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canRemovePhoto)
                .opacity(canRemovePhoto ? 1 : 0.4)
                .accessibilityIdentifier("profileIcon.removePhoto")
            }
            .themeCard()
            .padding(.horizontal, 16)
            if let photoError {
                Text(photoError)
                    .font(.footnote)
                    .foregroundStyle(Theme.warn)
                    .padding(.horizontal, 24)
                    .accessibilityIdentifier("profileIcon.photoError")
            }
            Text("가운데를 정사각형으로 잘라 256px로 저장. Hermes 데스크톱 앱과 같은 프로필 아바타 자리 사용.")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .padding(.horizontal, 24)
        }
        .padding(.top, 16)
    }

    private var canRemovePhoto: Bool {
        switch photo {
        case .keep: hasSavedPhoto
        case .replace: true
        case .remove: false
        }
    }

    private func removePhoto() {
        photoError = nil
        photoPreview = nil
        photo = hasSavedPhoto ? .remove : .keep
    }

    private func preparePhoto(_ item: PhotosPickerItem) async {
        preparingPhoto = true
        defer { preparingPhoto = false }
        photoError = nil
        guard let raw = try? await item.loadTransferable(type: Data.self),
              let jpeg = await Task.detached(operation: { AttachmentPrep.squareAvatar(from: raw) }).value,
              jpeg.count <= Self.maxPhotoBytes,
              let image = UIImage(data: jpeg) else {
            photoError = "사진 형식 확인 필요"
            return
        }
        photo = .replace(jpeg)
        photoPreview = image
    }

    private static let customColorID = "customColor"

    /// 서버 제한(2MB). 256px JPEG는 늘 그보다 훨씬 작다.
    static let maxPhotoBytes = 2 * 1024 * 1024

    private func save() async {
        typingEmoji = false
        if await editor.saveIcon(emoji: emoji, color: color, photo: photo) { dismiss() }
    }
}

/// 이모지 키보드로 여는 숨은 입력 칸. 친 글에서 마지막 이모지 하나를 넘기고 칸은 비운다.
private struct EmojiInputField: UIViewRepresentable {
    @Binding var isActive: Bool
    let onPick: (String) -> Void

    func makeUIView(context: Context) -> EmojiTextField {
        let field = EmojiTextField()
        field.delegate = context.coordinator
        field.autocorrectionType = .no
        field.returnKeyType = .done
        return field
    }

    func updateUIView(_ field: EmojiTextField, context: Context) {
        context.coordinator.parent = self
        if isActive, !field.isFirstResponder {
            DispatchQueue.main.async { field.becomeFirstResponder() }
        } else if !isActive, field.isFirstResponder {
            DispatchQueue.main.async { field.resignFirstResponder() }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, UITextFieldDelegate {
        var parent: EmojiInputField
        init(_ parent: EmojiInputField) { self.parent = parent }

        func textField(_ textField: UITextField, shouldChangeCharactersIn range: NSRange,
                       replacementString string: String) -> Bool {
            if let picked = ProfileIconChoices.lastEmoji(in: string) { parent.onPick(picked) }
            return false
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            parent.isActive = false
            return true
        }

        func textFieldDidEndEditing(_ textField: UITextField) {
            if parent.isActive { parent.isActive = false }
        }
    }
}

/// 처음부터 이모지 키보드로 열리는 칸(이모지 키보드가 켜져 있을 때).
private final class EmojiTextField: UITextField {
    override var textInputMode: UITextInputMode? {
        UITextInputMode.activeInputModes.first { $0.primaryLanguage == "emoji" } ?? super.textInputMode
    }
}

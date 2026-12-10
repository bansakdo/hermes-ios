// 구현 목적: 첨부 화면 조각: 입력창의 미리보기 줄(썸네일·파일 칩·ⓧ), 말풍선의 사진 격자와 파일 칩, 업로드 진행·실패 표시.
// 디자인 패턴: 보내기 전(DraftAttachment)과 보낸 뒤(Attachment)를 같은 썸네일·칩이 그린다. 사진은 로더 캐시에서 읽는다.
import SwiftUI

enum AttachmentFormat {
    static func size(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}

// MARK: - 입력창 미리보기 줄

struct AttachmentPreviewRow: View {
    let drafts: [DraftAttachment]
    /// 사진을 고른 뒤 올릴 모양으로 만드는 중인 개수(JPEG 변환은 시간이 걸린다).
    var preparing = 0
    let onRemove: (UUID) -> Void
    /// 사진 썸네일을 눌렀을 때(마크업을 바로 연다).
    var onEdit: (UUID) -> Void = { _ in }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(drafts) { draft in
                    item(draft)
                }
                ForEach(0..<preparing, id: \.self) { _ in
                    ProgressView()
                        .frame(width: 64, height: 64)
                        .background(Theme.chip, in: .rect(cornerRadius: 12))
                        .padding(.top, 12)
                        .accessibilityLabel("사진 준비 중")
                }
            }
            .padding(.trailing, 12)
        }
        .accessibilityIdentifier("composer.attachments")
    }

    @ViewBuilder
    private func item(_ draft: DraftAttachment) -> some View {
        ZStack(alignment: .topTrailing) {
            if draft.isImage {
                Button { onEdit(draft.id) } label: {
                    AttachmentThumbnail(attachment: draft.asAttachment, draft: draft)
                        .frame(width: 64, height: 64)
                        .clipShape(.rect(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("마크업")
                .accessibilityValue(draft.name)
                .accessibilityIdentifier("composer.attachment.photo")
                .overlay(alignment: .bottomLeading) { if draft.edited { EditedBadge() } }
            } else {
                FileChip(name: draft.name, size: draft.size)
            }
            removeButton(draft)
        }
        .padding(.top, 12)
    }

    private func removeButton(_ draft: DraftAttachment) -> some View {
        Button { onRemove(draft.id) } label: {
            Image(systemName: "xmark.circle.fill")
                .font(.system(size: 18))
                .symbolRenderingMode(.palette)
                .foregroundStyle(Theme.bg, Theme.muted)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // 보이는 크기는 작게 두고 누르는 영역만 44pt: 눌림 영역의 모서리 쪽에 아이콘이 오도록 옮긴다.
        .offset(x: 12, y: -12)
        .accessibilityLabel("첨부 빼기 \(draft.name)")
        .accessibilityIdentifier("composer.attachment.remove")
    }
}

// MARK: - 썸네일과 칩

/// 편집기로 고친 사진의 썸네일 왼쪽 아래 표시.
private struct EditedBadge: View {
    var body: some View {
        Text("편집됨")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Theme.strong)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.bg.opacity(0.75), in: Capsule())
            .padding(4)
            .allowsHitTesting(false)
            .accessibilityIdentifier("attachment.edited")
    }
}

/// 사진 한 장. draft가 있으면 그 데이터를, 없으면 서버에서 받아(캐시) 그린다. 업로드 중·실패는 위에 얹는다.
struct AttachmentThumbnail: View {
    @Environment(ChatStore.self) private var store
    let attachment: Attachment
    var draft: DraftAttachment?
    @State private var loaded: UIImage?

    var body: some View {
        // 크기는 받은 칸이 정한다(이미지의 원래 비율이 칸을 넓히지 않게 overlay로 얹고 잘라낸다).
        Theme.chip
            .overlay {
                ZStack {
                    if let image = draft?.thumbnail ?? loaded ?? store.images.cached(attachment.id) {
                        Image(uiImage: image).resizable().scaledToFill()
                    } else {
                        Image(systemName: "photo").foregroundStyle(Theme.muted)
                    }
                    if let draft { UploadOverlay(state: draft.state) }
                }
            }
            .contentShape(Rectangle())
            .clipped()
        .task(id: attachment.id) {
            guard draft == nil else { return }
            loaded = await store.images.image(for: attachment.id)
        }
    }
}

/// 업로드 중이면 진행 링과 `업로드 중 · 62%`, 실패면 `업로드 실패`를 썸네일 위에 얹는다.
private struct UploadOverlay: View {
    let state: DraftAttachment.State

    var body: some View {
        switch state {
        case .uploading(let fraction):
            ZStack {
                Theme.bg.opacity(0.6)
                VStack(spacing: 4) {
                    ZStack {
                        Circle().stroke(Theme.strong.opacity(0.25), lineWidth: 3)
                        Circle().trim(from: 0, to: max(0.05, fraction))
                            .stroke(Theme.strong, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                    }
                    .frame(width: 26, height: 26)
                    Text("업로드 중 · \(Int(fraction * 100))%")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(Theme.strong)
                        .minimumScaleFactor(0.7)
                }
            }
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("attachment.uploading")
        case .failed:
            ZStack {
                Theme.bg.opacity(0.7)
                Text("업로드 실패")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Theme.warn)
                    .minimumScaleFactor(0.7)
            }
            .accessibilityIdentifier("attachment.uploadFailed")
        case .pending, .uploaded:
            EmptyView()
        }
    }
}

struct FileChip: View {
    let name: String
    let size: Int
    var state: DraftAttachment.State?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(iconColor).accessibilityHidden(true)
            Text(name).lineLimit(1).truncationMode(.middle).foregroundStyle(Theme.strong)
            Text("· \(AttachmentFormat.size(size))").foregroundStyle(Theme.muted)
        }
        .font(.footnote)
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .frame(maxWidth: 240)
        .background(Theme.chip, in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var icon: String {
        switch state {
        case .uploading: "arrow.up.circle"
        case .failed: "exclamationmark.circle"
        default: "doc"
        }
    }

    private var iconColor: Color { state == .failed ? Theme.warn : Theme.accent }
}

// MARK: - 말풍선 안 첨부

/// 보낸 메시지의 사진(1장이면 한 장, 2장 이상이면 2열 격자)과 파일 칩. 누르면 onOpen.
struct BubbleAttachments: View {
    @Environment(ChatStore.self) private var store
    let message: ChatMessage
    let onOpen: (Attachment) -> Void

    private var images: [Attachment] { message.attachments.filter(\.isImage) }
    private var files: [Attachment] { message.attachments.filter { !$0.isImage } }

    private func draft(_ attachment: Attachment) -> DraftAttachment? {
        store.drafts[message.id]?.first { $0.id.uuidString == attachment.id }
    }

    var body: some View {
        VStack(alignment: .trailing, spacing: 6) {
            if images.count == 1, let one = images.first {
                photo(one).frame(width: 220, height: 220)
            } else if images.count > 1 {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 4), GridItem(.flexible(), spacing: 4)], spacing: 4) {
                    ForEach(images) { photo($0).aspectRatio(1, contentMode: .fit) }
                }
                .frame(width: 240)
            }
            ForEach(files) { file in
                Button { onOpen(file) } label: {
                    FileChip(name: file.name, size: file.size, state: draft(file)?.state)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("message.file")
            }
        }
    }

    private func photo(_ attachment: Attachment) -> some View {
        Button { onOpen(attachment) } label: {
            AttachmentThumbnail(attachment: attachment, draft: draft(attachment))
                .clipShape(.rect(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("사진 \(attachment.name)")
        .accessibilityIdentifier("message.photo")
    }
}

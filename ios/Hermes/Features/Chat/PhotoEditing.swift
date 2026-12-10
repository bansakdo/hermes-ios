// 구현 목적: 입력 카드의 사진을 보내기 전에 마크업(그리기·글자·도형 등)으로 고친다. iOS 기본 편집기(QuickLook)를 그대로 쓴다.
// 디자인 패턴: 썸네일을 누르면 마크업이 바로 열리고, 결과는 applyEditedImage로 첨부 데이터를 바꾼다. 세 입력창이 modifier 하나를 같이 쓴다.
import QuickLook
import SwiftUI

/// 편집 결과(어떤 형식이든)를 JPEG으로 다시 압축해 첨부 데이터를 바꾼다. 썸네일도 다시 만들고 `edited`를 켠다.
/// 읽을 수 없는 데이터면 첨부는 그대로 두고 false.
@discardableResult
func applyEditedImage(_ data: Data, to draft: inout DraftAttachment) -> Bool {
    guard let jpeg = AttachmentPrep.jpeg(from: data) else { return false }
    draft.data = jpeg
    draft.mime = "image/jpeg"
    draft.thumbnail = AttachmentPrep.thumbnail(from: jpeg, maxEdge: AttachmentLoader.thumbnailEdge)
    draft.edited = true
    return true
}

// MARK: - 마크업(QuickLook)

/// 마크업 세션 하나: 임시 폴더에 현재 사진을 PNG로 써 두고(저장 결과가 한 번만 JPEG이 되게), 끝나면 폴더째 지운다.
/// 저장 콜백은 `saved`만 켠다. 파일 읽기·정리는 화면이 닫힌 뒤 한 곳에서 한다.
final class PhotoEditSession: Identifiable {
    let id = UUID()
    let draftId: UUID
    let url: URL
    private(set) var saved = false

    private init(draftId: UUID, url: URL) {
        self.draftId = draftId
        self.url = url
    }

    /// 메인 밖에서 부른다(디코딩·PNG 인코딩).
    static func make(draftId: UUID, data: Data) -> PhotoEditSession? {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("hermes-edit-\(UUID().uuidString)", isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)) != nil else { return nil }
        let url = dir.appendingPathComponent("photo.png")
        guard let image = UIImage(data: data), let png = image.pngData(), (try? png.write(to: url)) != nil else {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        return PhotoEditSession(draftId: draftId, url: url)
    }

    func markSaved() { saved = true }

    /// 저장됐으면 편집된 파일 내용(메인 밖에서 부른다).
    func editedData() -> Data? { saved ? try? Data(contentsOf: url) : nil }

    func cleanup() { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
}

/// QLPreviewController 편집 모드 래퍼(.updateContents: 완료하면 같은 파일에 저장된다).
struct PhotoMarkupEditor: UIViewControllerRepresentable {
    let session: PhotoEditSession
    let onFinish: () -> Void

    /// QuickLook은 내비게이션 컨트롤러 안에 있어야 제목·완료·마크업 단추가 나온다.
    func makeUIViewController(context: Context) -> UINavigationController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.delegate = context.coordinator
        controller.navigationItem.leftBarButtonItem = UIBarButtonItem(
            image: UIImage(systemName: "checkmark"), primaryAction: UIAction { [weak controller] _ in
                controller?.navigationController?.dismiss(animated: true) { onFinish() }
            })
        controller.navigationItem.leftBarButtonItem?.accessibilityLabel = "완료"
        controller.navigationItem.leftBarButtonItem?.style = .prominent
        return UINavigationController(rootViewController: controller)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, QLPreviewControllerDataSource, QLPreviewControllerDelegate {
        let parent: PhotoMarkupEditor
        init(_ parent: PhotoMarkupEditor) { self.parent = parent }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            parent.session.url as NSURL
        }

        func previewController(_ controller: QLPreviewController, editingModeFor previewItem: any QLPreviewItem) -> QLPreviewItemEditingMode {
            .updateContents
        }

        func previewController(_ controller: QLPreviewController, didUpdateContentsOf previewItem: any QLPreviewItem) {
            parent.session.markSaved()
        }

        func previewControllerDidDismiss(_ controller: QLPreviewController) { parent.onFinish() }
    }
}

// MARK: - 편집 진입 modifier

struct PhotoEditRequest: Equatable {
    let id: UUID
}

extension View {
    /// 썸네일을 눌러 연 편집(request)을 시작하고 결과를 drafts에 반영한다.
    func photoEditing(_ drafts: Binding<[DraftAttachment]>, request: Binding<PhotoEditRequest?>,
                      onError: @escaping (String) -> Void) -> some View {
        modifier(PhotoEditingModifier(drafts: drafts, request: request, onError: onError))
    }
}

private struct PhotoEditingModifier: ViewModifier {
    @Binding var drafts: [DraftAttachment]
    @Binding var request: PhotoEditRequest?
    let onError: (String) -> Void
    @State private var markup: PhotoEditSession?
    /// 화면이 닫힌 뒤(onDismiss) 읽고 지울 세션. 닫힘 콜백 순서와 상관없이 한 곳에서 끝낸다.
    @State private var pending: PhotoEditSession?

    func body(content: Content) -> some View {
        content
            .onChange(of: request) { _, new in
                guard let new else { return }
                request = nil
                startMarkup(new.id)
            }
            .fullScreenCover(item: $markup, onDismiss: finishMarkup) { session in
                PhotoMarkupEditor(session: session, onFinish: { markup = nil })
                    .ignoresSafeArea()
            }
    }

    private func startMarkup(_ id: UUID) {
        guard let draft = drafts.first(where: { $0.id == id }) else { return }
        let data = draft.data
        Task {
            let session = await Task.detached { PhotoEditSession.make(draftId: id, data: data) }.value
            guard let session else { onError("편집 실패"); return }
            pending = session
            markup = session
        }
    }

    /// 마크업 화면이 닫힌 뒤: 저장됐으면 파일을 한 번 읽어 반영하고, 어느 경우든 임시 폴더를 지운다.
    private func finishMarkup() {
        guard let session = pending else { return }
        pending = nil
        Task {
            let data = await Task.detached { session.editedData() }.value
            session.cleanup()
            if let data { await apply(data, to: session.draftId) }
        }
    }

    /// JPEG 재압축·썸네일은 메인 밖에서 하고, 끝난 값만 현재 목록의 그 첨부에 옮긴다(그 사이 빠졌으면 버린다).
    private func apply(_ data: Data, to id: UUID) async {
        guard let current = drafts.first(where: { $0.id == id }) else { return }
        let edited: DraftAttachment? = await Task.detached {
            var draft = current
            return applyEditedImage(data, to: &draft) ? draft : nil
        }.value
        guard let edited else { onError("편집 실패"); return }
        guard let index = drafts.firstIndex(where: { $0.id == id }) else { return }
        drafts[index].data = edited.data
        drafts[index].mime = edited.mime
        drafts[index].thumbnail = edited.thumbnail
        drafts[index].edited = true
    }
}

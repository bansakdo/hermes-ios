// 구현 목적: 입력창 왼쪽 `+` 첨부 버튼과 메뉴(사진 보관함·카메라·파일). 고른 것을 DraftAttachment로 만들어 넘긴다.
// 디자인 패턴: 채팅·홈 입력창·펼침 시트가 같은 버튼을 쓴다. 용량·형식 검사(AttachmentPrep)에 걸린 것은 onError로 문구만 넘긴다.
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// 한 번에 첨부할 수 있는 최대 개수(서버 attachment_ids 상한과 같다).
let maxAttachmentCount = 10

extension Array where Element == DraftAttachment {
    /// 최대 개수를 넘지 않게 덧붙인다. 넘쳐서 버린 것이 있으면 false(여러 묶음이 동시에 와도 상한을 지킨다).
    @discardableResult
    mutating func appendCapped(_ new: [DraftAttachment]) -> Bool {
        let room = Swift.max(0, maxAttachmentCount - count)
        append(contentsOf: new.prefix(room))
        return new.count <= room
    }
}

/// 고른 사진·파일을 올릴 모양으로 만든다. 디코딩·변환·파일 읽기는 메인 액터 밖에서 한다.
enum AttachmentLoader {
    static let thumbnailEdge: CGFloat = 256

    /// 사진 원본 데이터 → JPEG 첨부(긴 변 2048, 미리보기 썸네일 포함).
    static func photo(_ raw: Data, name: String? = nil) async -> Result<DraftAttachment, AttachmentError> {
        await Task.detached { makePhoto(raw, name: name) }.value
    }

    static func cameraPhoto(_ image: UIImage) async -> Result<DraftAttachment, AttachmentError> {
        await Task.detached {
            guard let raw = image.jpegData(compressionQuality: 1) else { return .failure(.unsupported) }
            return makePhoto(raw, name: nil)
        }.value
    }

    /// 파일 앱에서 고른 파일. 사진 형식(HEIC 포함)은 보관함 사진과 같이 JPEG으로 바꾼다.
    static func file(_ url: URL) async -> Result<DraftAttachment, AttachmentError> {
        await Task.detached { makeFile(url) }.value
    }

    private static func makePhoto(_ raw: Data, name: String?) -> Result<DraftAttachment, AttachmentError> {
        guard let jpeg = AttachmentPrep.jpeg(from: raw) else { return .failure(.unsupported) }
        let name = name ?? "사진 \(stamp()).jpg"
        if let error = AttachmentPrep.validate(name: name, size: jpeg.count, mime: "image/jpeg") { return .failure(error) }
        return .success(DraftAttachment(kind: "image", name: name, data: jpeg, mime: "image/jpeg",
                                        thumbnail: AttachmentPrep.thumbnail(from: jpeg, maxEdge: thumbnailEdge)))
    }

    private static func makeFile(_ url: URL) -> Result<DraftAttachment, AttachmentError> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let name = url.lastPathComponent
        let type = UTType(filenameExtension: url.pathExtension)
        if type?.conforms(to: .image) == true {
            guard let raw = try? Data(contentsOf: url) else { return .failure(.unsupported) }
            let base = (name as NSString).deletingPathExtension
            return makePhoto(raw, name: base + ".jpg")
        }
        let mime = type?.preferredMIMEType ?? "application/octet-stream"
        // 읽기 전에 크기부터 본다(큰 파일을 메모리에 올리지 않는다). 크기를 모르면 읽은 뒤에 다시 본다.
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
        if let error = AttachmentPrep.validate(name: name, size: size, mime: mime) { return .failure(error) }
        guard let data = try? Data(contentsOf: url) else { return .failure(.unsupported) }
        if let error = AttachmentPrep.validate(name: name, size: data.count, mime: mime) { return .failure(error) }
        return .success(DraftAttachment(kind: "file", name: name, data: data, mime: mime))
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: .now)
    }
}

struct AttachButton: View {
    /// 이미 담긴 첨부 수. 남은 자리만큼만 받는다.
    let count: Int
    var identifier = "composer.attach"
    /// 만드는 중인 사진 수(미리보기 줄이 자리표시를 보인다).
    @Binding var preparing: Int
    let onAdd: ([DraftAttachment]) -> Void
    let onError: (String) -> Void

    @State private var showPhotos = false
    @State private var showCamera = false
    @State private var showFiles = false
    @State private var photoItems: [PhotosPickerItem] = []

    private var remaining: Int { max(0, maxAttachmentCount - count - preparing) }

    var body: some View {
        Menu {
            Button { showPhotos = true } label: { Label("사진 보관함", systemImage: "photo.on.rectangle") }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button { showCamera = true } label: { Label("카메라", systemImage: "camera") }
            }
            Button { showFiles = true } label: { Label("파일", systemImage: "doc") }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Theme.text)
                .frame(width: 36, height: 36)
                .background(Theme.chip, in: Circle())
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .menuOrder(.fixed)
        .disabled(remaining == 0)
        .accessibilityLabel("첨부")
        .accessibilityIdentifier(identifier)
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: max(1, remaining),
                      matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            photoItems = []
            Task { await addPhotos(items) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            CameraPicker { image in
                showCamera = false
                if let image { Task { await addCameraImage(image) } }
            }
            .ignoresSafeArea()
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { result in
            if case .success(let urls) = result { Task { await addFiles(urls) } }
        }
    }

    // MARK: - 만들기

    private func addPhotos(_ items: [PhotosPickerItem]) async {
        let taken = Array(items.prefix(remaining))
        await prepare(taken.count, requested: items.count) {
            var results: [Result<DraftAttachment, AttachmentError>] = []
            for item in taken {
                if let raw = try? await item.loadTransferable(type: Data.self) {
                    results.append(await AttachmentLoader.photo(raw))
                } else {
                    results.append(.failure(.unsupported))
                }
            }
            return results
        }
    }

    private func addCameraImage(_ image: UIImage) async {
        await prepare(1, requested: 1) { [await AttachmentLoader.cameraPhoto(image)] }
    }

    private func addFiles(_ urls: [URL]) async {
        let taken = Array(urls.prefix(remaining))
        await prepare(taken.count, requested: urls.count) {
            var results: [Result<DraftAttachment, AttachmentError>] = []
            for url in taken { results.append(await AttachmentLoader.file(url)) }
            return results
        }
    }

    /// n개를 만드는 동안 자리표시를 보이고, 끝나면 성공한 것만 덧붙이고 실패한 이유를 알린다.
    private func prepare(_ n: Int, requested: Int,
                         _ work: () async -> [Result<DraftAttachment, AttachmentError>]) async {
        preparing += n
        let results = await work()
        preparing -= n
        var drafts: [DraftAttachment] = []
        for result in results {
            switch result {
            case .success(let draft): drafts.append(draft)
            case .failure(let error): onError(error.message)
            }
        }
        if !drafts.isEmpty { onAdd(drafts) }
        if requested > n { onError("첨부 최대 \(maxAttachmentCount)개") }
    }
}

/// UIImagePickerController(카메라)를 SwiftUI로 감싼다. 찍으면 그 사진, 취소하면 nil을 돌려준다.
struct CameraPicker: UIViewControllerRepresentable {
    let onFinish: (UIImage?) -> Void

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ controller: UIImagePickerController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator(onFinish) }

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let onFinish: (UIImage?) -> Void
        init(_ onFinish: @escaping (UIImage?) -> Void) { self.onFinish = onFinish }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            onFinish(info[.originalImage] as? UIImage)
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { onFinish(nil) }
    }
}

#if DEBUG
/// UI 테스트(캡처) 전용: 환경 변수 HERMES_UITEST_DRAFT(예: "photos:2,file")가 있으면 입력창에 첨부를 미리 담는다. Release에는 없다.
/// "edited"가 들어 있으면 담은 사진에 `편집됨` 표시를 켠다.
enum UITestDrafts {
    static var spec: String? { ProcessInfo.processInfo.environment["HERMES_UITEST_DRAFT"] }

    static func make(_ spec: String) async -> [DraftAttachment] {
        var drafts: [DraftAttachment] = []
        for part in spec.split(separator: ",") {
            if part.hasPrefix("photos:"), let n = Int(part.dropFirst(7)) {
                for i in 0..<n {
                    let size = CGSize(width: 1200, height: 900)
                    let image = UIGraphicsImageRenderer(size: size).image { ctx in
                        let colors = [[UIColor.systemOrange, UIColor.systemPurple], [UIColor.systemTeal, UIColor.systemIndigo],
                                      [UIColor.systemYellow, UIColor.systemPink]][i % 3].map(\.cgColor)
                        let gradient = CGGradient(colorsSpace: nil, colors: colors as CFArray, locations: [0, 1])!
                        ctx.cgContext.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: size.width, y: size.height), options: [])
                        UIColor.white.setStroke()
                        let ring = UIBezierPath(ovalIn: CGRect(x: 360, y: 225, width: 480, height: 450))
                        ring.lineWidth = 12
                        ring.stroke()
                    }
                    if let raw = image.jpegData(compressionQuality: 0.9),
                       case .success(let draft) = await AttachmentLoader.photo(raw, name: "풍경\(i + 1).jpg") {
                        drafts.append(draft)
                    }
                }
            } else if part == "file" {
                drafts.append(DraftAttachment(kind: "file", name: "회의록.txt", data: Data(String(repeating: "회의록\n", count: 300).utf8),
                                              mime: "text/plain"))
            }
        }
        if spec.split(separator: ",").contains("edited") {
            for i in drafts.indices where drafts[i].isImage { drafts[i].edited = true }
        }
        return drafts
    }
}
#endif

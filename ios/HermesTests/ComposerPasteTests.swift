import UIKit
import UniformTypeIdentifiers
import ObjectiveC
import XCTest
@testable import Hermes

final class ComposerPasteTests: XCTestCase {
    private let png = UTType.png.identifier
    private let jpeg = UTType.jpeg.identifier
    private let heic = UTType.heic.identifier
    private let text = UTType.utf8PlainText.identifier
    private let url = UTType.url.identifier
    private let fileURL = UTType.fileURL.identifier

    func testActionPicksImageWhenItLeads() {
        XCTAssertEqual(ComposerPaste.action(for: [png]), .image)
        XCTAssertEqual(ComposerPaste.action(for: [heic]), .image, "HEIC도 이미지")
        // 이미지가 글보다 앞이면 이미지(사파리 `이미지 복사`, Messages와 같다). 앞의 웹 주소는 판단에 쓰지 않는다.
        XCTAssertEqual(ComposerPaste.action(for: [url, jpeg, text]), .image)
        XCTAssertEqual(ComposerPaste.action(for: [fileURL]), .fileURL)
        XCTAssertEqual(ComposerPaste.action(for: [png, fileURL]), .image, "파일 앱 사진 복사(형식 + URL)")
        XCTAssertEqual(ComposerPaste.action(for: [fileURL, png]), .fileURL, "URL이 먼저면 가리키는 파일을 보고 정한다")
    }

    func testActionDecidesByFirstRichType() {
        let html = UTType.html.identifier, rtf = UTType.rtf.identifier, tiff = UTType.tiff.identifier
        // 엑셀·Numbers·Word: 글 표현이 앞, 그림 표현이 뒤 → 글.
        XCTAssertEqual(ComposerPaste.action(for: [html, rtf, text, png, tiff]), .text)
        XCTAssertEqual(ComposerPaste.action(for: [rtf, pdfType, png]), .text)
        // 사파리 `이미지 복사`: 이미지가 앞(웹 주소가 앞에 와도 주소는 판단에 쓰지 않는다) → 첨부.
        XCTAssertEqual(ComposerPaste.action(for: [UTType.jpeg.identifier, url]), .image)
        XCTAssertEqual(ComposerPaste.action(for: [url, UTType.jpeg.identifier]), .image)
        XCTAssertEqual(ComposerPaste.action(for: [UTType.webP.identifier, url, text]), .image)
    }

    private var pdfType: String { UTType.pdf.identifier }

    func testActionKeepsTextPaste() {
        XCTAssertEqual(ComposerPaste.action(for: [text]), .text)
        XCTAssertEqual(ComposerPaste.action(for: [UTType.rtf.identifier, text]), .text)
        XCTAssertEqual(ComposerPaste.action(for: [url]), .text, "웹 주소는 글")
        XCTAssertEqual(ComposerPaste.action(for: []), .text)
        XCTAssertEqual(ComposerPaste.action(for: ["com.example.unknown"]), .text)
    }

    func testPlanAttachesImagesAndInsertsText() {
        XCTAssertEqual(ComposerPaste.plan([[png], [text]], room: 10), [.attach(.image), .text])
        XCTAssertEqual(ComposerPaste.plan([[fileURL]], room: 1), [.attach(.fileURL)])
    }

    func testPlanRejectsOverLimit() {
        XCTAssertEqual(ComposerPaste.plan([[png], [jpeg], [heic]], room: 2), [.attach(.image), .attach(.image), .reject])
        XCTAssertEqual(ComposerPaste.plan([[png]], room: 0), [.reject], "자리가 없으면 버림")
        XCTAssertEqual(ComposerPaste.plan([[png]], room: -3), [.reject])
        XCTAssertEqual(ComposerPaste.plan([[text], [png]], room: 0), [.text, .reject], "글은 자리와 상관없이 들어간다")
        XCTAssertEqual(ComposerPaste.plan([[fileURL]], room: 0), [.fileWithoutRoom], "파일 URL은 파일을 보고 정한다")
        XCTAssertTrue(ComposerPaste.rejectsWithoutRoom(URL(fileURLWithPath: "/tmp/a.png")), "이미지 파일만 버림")
        XCTAssertFalse(ComposerPaste.rejectsWithoutRoom(URL(fileURLWithPath: "/tmp/a.txt")), "다른 파일은 글로")
        XCTAssertFalse(ComposerPaste.rejectsWithoutRoom(nil))
    }

    func testAcceptableTypesAddsImageOnce() {
        let types = ComposerPaste.acceptableTypes(existing: [text])
        XCTAssertEqual(types.first, text, "기존 글 형식은 그대로")
        XCTAssertTrue(types.contains(UTType.image.identifier))
        XCTAssertTrue(types.contains(fileURL))
        XCTAssertEqual(ComposerPaste.acceptableTypes(existing: types), types, "다시 불러도 늘지 않는다")
    }

    func testImageTypeChoosesFirstImageRepresentation() {
        XCTAssertEqual(ComposerPaste.imageType(in: [url, heic, png]), heic)
        XCTAssertNil(ComposerPaste.imageType(in: [text]))
    }

    func testLoadImageMakesJpegAttachment() async throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
        }
        let provider = NSItemProvider(item: try XCTUnwrap(image.pngData()) as NSData, typeIdentifier: png)
        guard case .attach(let draft) = await ComposerPaste.load(provider, action: .image) else {
            return XCTFail("이미지 첨부")
        }
        XCTAssertEqual(draft.mime, "image/jpeg")
        XCTAssertTrue(draft.isImage)
        XCTAssertNotNil(draft.thumbnail)
    }

    func testLoadBrokenImageReportsNounNotice() async {
        let provider = NSItemProvider(item: Data("not an image".utf8) as NSData, typeIdentifier: png)
        guard case .failed(let message) = await ComposerPaste.load(provider, action: .image) else {
            return XCTFail("깨진 이미지는 실패")
        }
        XCTAssertEqual(message, AttachmentError.unsupported.message)
        let empty = NSItemProvider()
        guard case .failed(let read) = await ComposerPaste.load(empty, action: .image) else { return XCTFail() }
        XCTAssertEqual(read, "붙여넣기 실패")
    }

    func testLoadNonImageFileURLIsIgnored() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("paste-\(UUID()).txt")
        try Data("hi".utf8).write(to: file)
        defer { try? FileManager.default.removeItem(at: file) }
        let provider = NSItemProvider(object: file as NSURL)
        guard case .ignore = await ComposerPaste.load(provider, action: .fileURL) else { return XCTFail("이미지가 아닌 파일은 무시") }
        XCTAssertFalse(ComposerPaste.isImageFile(file))
        XCTAssertTrue(ComposerPaste.isImageFile(URL(fileURLWithPath: "/tmp/a.HEIC")))
    }

    // MARK: - 런타임 하위 클래스

    func testEnableSwizzlesCleanViewAndKeepsDeclaredClass() {
        let view = UITextView()
        XCTAssertEqual(ImagePasteMenu.enable(on: view), .enabled)
        XCTAssertTrue(ImagePasteMenu.isEnabled(on: view))
        XCTAssertTrue(ImagePasteMenu.declaredClass(of: view) === UITextView.self, "겉 클래스는 그대로")
        XCTAssertTrue(view.isKind(of: UITextView.self))
        XCTAssertEqual(ImagePasteMenu.enable(on: view), .alreadyEnabled, "두 번 씌우지 않는다")
    }

    func testEnableSkipsKVOObservedView() {
        let field = UITextField()
        let observation = field.observe(\.text, options: []) { _, _ in }
        defer { observation.invalidate() }
        let before: AnyClass? = object_getClass(field)
        XCTAssertTrue(NSStringFromClass(before!).hasPrefix("NSKVONotifying_"), "KVO가 isa를 바꿔 둠")
        XCTAssertEqual(ImagePasteMenu.enable(on: field), .skippedForeignSubclass)
        XCTAssertTrue(object_getClass(field) === before, "KVO 인스턴스는 건드리지 않는다")
        XCTAssertFalse(ImagePasteMenu.isEnabled(on: field))
    }

    func testEnableReappliesAfterRevertOnlyWhenClean() {
        let view = UITextView()
        XCTAssertEqual(ImagePasteMenu.enable(on: view), .enabled)
        object_setClass(view, UITextView.self)  // 누가 풀어 둠
        XCTAssertFalse(ImagePasteMenu.isEnabled(on: view))
        XCTAssertEqual(ImagePasteMenu.enable(on: view), .enabled, "깨끗하면 다시 씌운다")
    }

    func testSafetySwitchDefaultsOn() {
        XCTAssertTrue(ComposerPaste.isImagePasteEnabled)
    }
}

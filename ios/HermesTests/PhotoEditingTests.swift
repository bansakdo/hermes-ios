import UIKit
import XCTest
@testable import Hermes

final class PhotoEditingTests: XCTestCase {
    private func image(width: Int, height: Int) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    func testApplyEditedImageMarksEditedAndRecompresses() throws {
        let png = try XCTUnwrap(image(width: 4000, height: 3000).pngData())
        var draft = DraftAttachment(kind: "image", name: "a.jpg", data: Data([1]), mime: "image/png")
        XCTAssertFalse(draft.edited)
        XCTAssertTrue(applyEditedImage(png, to: &draft))
        XCTAssertEqual(Array(draft.data.prefix(3)), [0xFF, 0xD8, 0xFF], "JPEG 시그니처")
        let out = try XCTUnwrap(UIImage(data: draft.data))
        XCTAssertLessThanOrEqual(max(out.size.width * out.scale, out.size.height * out.scale), 2048 + 1)
        XCTAssertEqual(draft.mime, "image/jpeg")
        XCTAssertNotNil(draft.thumbnail)
        XCTAssertTrue(draft.edited)
    }

    func testApplyEditedImageRejectsUnreadableData() {
        var draft = DraftAttachment(kind: "image", name: "a.jpg", data: Data([1]), mime: "image/jpeg")
        XCTAssertFalse(applyEditedImage(Data("x".utf8), to: &draft))
        XCTAssertEqual(draft.data, Data([1]))
        XCTAssertFalse(draft.edited)
    }

    func testThumbnailTapOpensMarkupDirectly() {
        // 썸네일 탭은 action 구분 없이 id만으로 마크업 요청이 된다.
        let id = UUID()
        XCTAssertEqual(PhotoEditRequest(id: id), PhotoEditRequest(id: id))
        XCTAssertNotEqual(PhotoEditRequest(id: id), PhotoEditRequest(id: UUID()))
    }
}

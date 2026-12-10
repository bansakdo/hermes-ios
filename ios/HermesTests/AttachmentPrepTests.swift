import UIKit
import XCTest
@testable import Hermes

final class AttachmentPrepTests: XCTestCase {
    private func png(width: Int, height: Int) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            UIColor.orange.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return try XCTUnwrap(image.pngData())
    }

    func testJpegConvertsAndShrinks() throws {
        let out = try XCTUnwrap(AttachmentPrep.jpeg(from: png(width: 4000, height: 3000)))
        XCTAssertEqual(Array(out.prefix(3)), [0xFF, 0xD8, 0xFF], "JPEG 시그니처")
        let image = try XCTUnwrap(UIImage(data: out))
        XCTAssertEqual(image.size.width * image.scale, 2048, accuracy: 1)
        XCTAssertEqual(image.size.height * image.scale, 1536, accuracy: 1)
    }

    func testThumbnailIsDownsampled() throws {
        let thumb = try XCTUnwrap(AttachmentPrep.thumbnail(from: png(width: 4000, height: 3000), maxEdge: 256))
        XCTAssertEqual(thumb.size.width * thumb.scale, 256, accuracy: 1)
        XCTAssertEqual(thumb.size.height * thumb.scale, 192, accuracy: 1)
        XCTAssertNil(AttachmentPrep.thumbnail(from: Data("x".utf8), maxEdge: 256))
    }

    func testAppendCappedKeepsLimitAcrossBatches() {
        func drafts(_ n: Int) -> [DraftAttachment] {
            (0..<n).map { DraftAttachment(kind: "file", name: "f\($0).txt", data: Data(), mime: "text/plain") }
        }
        var list: [DraftAttachment] = []
        XCTAssertTrue(list.appendCapped(drafts(6)))
        XCTAssertFalse(list.appendCapped(drafts(6)), "넘친 것은 버리고 false")
        XCTAssertEqual(list.count, maxAttachmentCount)
        XCTAssertFalse(list.appendCapped(drafts(1)))
        XCTAssertEqual(list.count, maxAttachmentCount)
    }

    func testJpegKeepsSmallImageSize() throws {
        let out = try XCTUnwrap(AttachmentPrep.jpeg(from: png(width: 300, height: 200)))
        let image = try XCTUnwrap(UIImage(data: out))
        XCTAssertEqual(image.size.width * image.scale, 300, accuracy: 1)
    }

    func testJpegRejectsNonImage() {
        XCTAssertNil(AttachmentPrep.jpeg(from: Data("not an image".utf8)))
    }

    func testValidateRejectsOversizeAndType() {
        XCTAssertEqual(AttachmentPrep.validate(name: "big.pdf", size: 25 * 1024 * 1024 + 1, mime: "application/pdf"), .tooLarge)
        XCTAssertEqual(AttachmentError.tooLarge.message, "파일 용량 초과 (최대 25MB)")
        XCTAssertEqual(AttachmentPrep.validate(name: "run.exe", size: 10, mime: "application/octet-stream"), .unsupported)
        XCTAssertEqual(AttachmentError.unsupported.message, "지원하지 않는 파일 형식")
    }

    func testValidateAcceptsLimitAndKnownTypes() {
        XCTAssertNil(AttachmentPrep.validate(name: "edge.pdf", size: 25 * 1024 * 1024, mime: "application/pdf"))
        XCTAssertNil(AttachmentPrep.validate(name: "노트.MD", size: 10, mime: "text/markdown"))
        XCTAssertNil(AttachmentPrep.validate(name: "p.jpg", size: 10, mime: "image/jpeg"))
        XCTAssertNil(AttachmentPrep.validate(name: "main.swift", size: 10, mime: "application/octet-stream"))
    }
}

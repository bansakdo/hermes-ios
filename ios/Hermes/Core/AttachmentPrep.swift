// 구현 목적: 첨부를 올리기 전 준비: 사진을 JPEG로 바꿔 긴 변을 줄이고, 용량·형식을 서버(D5)와 같은 기준으로 미리 검사한다.
// 디자인 패턴: 상태 없는 순수 함수 모음(서버 호출·UI와 떨어져 있어 단위 테스트가 쉽다).
import Foundation
import ImageIO
import UIKit

enum AttachmentError: Error, Equatable {
    case tooLarge, unsupported

    /// 사용자에게 보일 문구(결과 안내라 명사형).
    var message: String {
        switch self {
        case .tooLarge: "파일 용량 초과 (최대 25MB)"
        case .unsupported: "지원하지 않는 파일 형식"
        }
    }
}

enum AttachmentPrep {
    static let maxBytes = 25 * 1024 * 1024
    static let imageMimes: Set<String> = ["image/jpeg", "image/png", "image/gif", "image/webp"]
    static let fileExtensions: Set<String> = ["pdf", "txt", "md", "csv", "json", "log", "yaml", "yml", "xml", "html",
                                              "py", "swift", "js", "ts", "sh", "zip"]

    /// 사진 데이터(HEIC 등 포함)를 방향을 바로잡아 긴 변 maxEdge 이하의 JPEG으로 만든다. 읽을 수 없으면 nil.
    static func jpeg(from data: Data, maxEdge: CGFloat = 2048, quality: CGFloat = 0.85) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat else { return nil }
        // 줄이기만 한다(작은 사진을 키우지 않는다).
        let edge = min(maxEdge, max(width, height))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: edge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return UIImage(cgImage: image).jpegData(compressionQuality: quality)
    }

    /// 긴 변이 maxEdge 이하인 작은 이미지(방향 적용). 디코딩은 줄인 크기로만 한다. 읽을 수 없으면 nil.
    static func thumbnail(from data: Data, maxEdge: CGFloat) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary).map { UIImage(cgImage: $0) }
    }

    /// 프로필 사진: 방향을 바로잡고 가운데를 정사각형으로 잘라 edge×edge JPEG로 만든다(작은 사진은 키운다).
    /// 서버도 같은 처리를 하지만(D8) 미리 줄여 2MB 제한 안에서 보낸다. 읽을 수 없으면 nil.
    static func squareAvatar(from data: Data, edge: Int = 256, quality: CGFloat = 0.9) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? CGFloat,
              let height = props[kCGImagePropertyPixelHeight] as? CGFloat,
              width > 0, height > 0 else { return nil }
        // 짧은 변이 edge 이상 남도록 긴 변 기준으로 줄여 디코딩한다(원본보다 크게는 디코딩하지 않는다).
        let longEdge = min(max(width, height), ceil(CGFloat(edge) * max(width, height) / min(width, height)))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        let side = min(image.width, image.height)
        let crop = CGRect(x: (image.width - side) / 2, y: (image.height - side) / 2, width: side, height: side)
        guard let square = image.cropping(to: crop) else { return nil }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = CGSize(width: edge, height: edge)
        let rendered = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            UIImage(cgImage: square).draw(in: CGRect(origin: .zero, size: size))
        }
        return rendered.jpegData(compressionQuality: quality)
    }

    /// 서버가 거절할 첨부를 미리 거른다. 통과하면 nil.
    static func validate(name: String, size: Int, mime: String) -> AttachmentError? {
        let ext = (name as NSString).pathExtension.lowercased()
        guard imageMimes.contains(mime.lowercased()) || fileExtensions.contains(ext) else { return .unsupported }
        return size > maxBytes ? .tooLarge : nil
    }
}

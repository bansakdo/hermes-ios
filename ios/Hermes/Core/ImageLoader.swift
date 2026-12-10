// 구현 목적: 인증 헤더가 필요한 첨부 이미지를 받아 메모리(NSCache)에 첨부 id로 캐시한다(AsyncImage는 헤더를 못 붙인다).
// 디자인 패턴: 같은 id를 동시에 요청하면 한 번만 받는다. 말풍선 크기로 줄여 디코딩하고(원본 2048px를 그대로 들고 있지 않는다),
// 캐시는 개수·바이트 상한이 있다. 방금 올린 사진은 prime으로 미리 넣어 서버 메시지로 바뀔 때 다시 받지 않는다.
// 받지 못한 id(404·오프라인·디코딩 실패)는 잠시(failureTTL) 기억해 스크롤할 때마다 다시 요청하지 않는다.
import Foundation
import UIKit

@MainActor
final class ImageLoader {
    /// 말풍선 사진(최대 220pt)을 3배 화면에서 그릴 때의 픽셀 길이.
    static let displayEdge: CGFloat = 660

    private let api: HermesAPI
    private let cache = NSCache<NSString, UIImage>()
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    /// 실패한 id → 실패 시각. failureTTL이 지나면 다시 받는다.
    private var failures: [String: Date] = [:]
    static let failureTTL: TimeInterval = 60
    /// 테스트에서 시간을 옮긴다.
    var now: () -> Date = { .now }

    init(api: HermesAPI) {
        self.api = api
        cache.countLimit = 100
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    /// 캐시에 있으면 바로 돌려준다(첫 그리기에 깜빡이지 않게).
    func cached(_ id: String) -> UIImage? { cache.object(forKey: id as NSString) }

    func image(for id: String) async -> UIImage? {
        if let hit = cached(id) { return hit }
        if let task = inflight[id] { return await task.value }
        if let failed = failures[id], now().timeIntervalSince(failed) < Self.failureTTL { return nil }
        let task = Task { [api] () -> UIImage? in
            guard let data = try? await api.attachmentData(id: id) else { return nil }
            return await Self.downsample(data)
        }
        inflight[id] = task
        let image = await task.value
        inflight[id] = nil
        if let image { store(image, id) } else { failures[id] = now() }
        return image
    }

    /// 이미 가진 데이터를 이 id의 캐시로 넣는다(디코딩은 메인 밖에서).
    func prime(_ id: String, data: Data) async {
        if let image = await Self.downsample(data) { store(image, id) }
    }

    /// 이 id들의 캐시를 버린다(시크릿 대화를 지울 때 이 기기에 사진이 남지 않게).
    func forget(_ ids: [String]) {
        for id in ids {
            cache.removeObject(forKey: id as NSString)
            failures[id] = nil
        }
    }

    private func store(_ image: UIImage, _ id: String) {
        failures[id] = nil
        let cost = Int(image.size.width * image.scale * image.size.height * image.scale * 4)
        cache.setObject(image, forKey: id as NSString, cost: cost)
    }

    nonisolated private static func downsample(_ data: Data) async -> UIImage? {
        await Task.detached { AttachmentPrep.thumbnail(from: data, maxEdge: displayEdge) }.value
    }
}

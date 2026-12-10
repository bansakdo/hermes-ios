// 구현 목적: 프로필 사진(GET /profiles/{name}/avatar, 인증 필요)을 받아 메모리에 (프로필 이름, avatar_etag)로 캐시한다.
// 디자인 패턴: ImageLoader와 같다. 같은 키를 동시에 요청하면 한 번만 받고, 받지 못한 키는 잠시 기억한다.
// 이름마다 마지막으로 받은 사진과 그 etag를 들고 있다가 If-None-Match로 보내, 304면 받아 둔 사진을 그대로 쓴다.
// 디스크 캐시는 두지 않는다(앱에 디스크 이미지 캐시가 없다). 사진은 256px라 메모리 부담이 작다.
import Foundation
import UIKit

@MainActor
final class ProfileAvatarLoader {
    /// 서버가 256px로 줄여 저장한다. 그대로 디코딩한다.
    nonisolated static let maxEdge: CGFloat = 256
    static let failureTTL: TimeInterval = 60

    private struct Entry { var etag: String; var image: UIImage }

    private let api: HermesAPI
    /// 이름 → 마지막으로 받은 사진.
    private var entries: [String: Entry] = [:]
    private var inflight: [String: Task<UIImage?, Never>] = [:]
    private var failures: [String: Date] = [:]
    /// 테스트에서 시간을 옮긴다.
    var now: () -> Date = { .now }

    init(api: HermesAPI) { self.api = api }

    private static func key(_ name: String, _ etag: String) -> String { "\(name)\n\(etag)" }

    /// 이 etag의 사진이 이미 있으면 바로 돌려준다(첫 그리기에 깜빡이지 않게).
    func cached(name: String, etag: String) -> UIImage? {
        guard let entry = entries[name], entry.etag == etag else { return nil }
        return entry.image
    }

    /// 이 프로필의 사진을 바꾸거나 지운 뒤: 받아 둔 사진과 실패 기록을 버려 다음 그리기가 새로 받게 한다.
    func invalidate(name: String) {
        entries[name] = nil
        let prefix = "\(name)\n"
        failures = failures.filter { !$0.key.hasPrefix(prefix) }
    }

    func image(name: String, etag: String) async -> UIImage? {
        if let hit = cached(name: name, etag: etag) { return hit }
        let key = Self.key(name, etag)
        if let task = inflight[key] { return await task.value }
        if let failed = failures[key], now().timeIntervalSince(failed) < Self.failureTTL { return nil }
        let previous = entries[name]
        let task = Task { [api] () -> UIImage? in
            switch try? await api.profileAvatar(name: name, etag: previous?.etag) {
            case .notModified?:
                // 서버의 사진이 받아 둔 것과 같다(목록의 etag가 낡았다): 받아 둔 사진을 이 etag로도 쓴다.
                return previous?.image
            case let .image(data, _)?:
                return await Self.decode(data)
            case nil:
                return nil
            }
        }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        guard let image = result else {
            failures[key] = now()
            return nil
        }
        failures[key] = nil
        // 목록이 알려 준 etag로 기록한다: 화면은 그 값으로 찾는다(그 사이 사진이 또 바뀌었으면 다음 목록이 새 etag를 준다).
        entries[name] = Entry(etag: etag, image: image)
        return image
    }

    nonisolated private static func decode(_ data: Data) async -> UIImage? {
        await Task.detached { AttachmentPrep.thumbnail(from: data, maxEdge: maxEdge) }.value
    }
}

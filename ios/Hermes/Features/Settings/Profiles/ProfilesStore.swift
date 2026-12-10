// 구현 목적: 프로필 목록을 들고 불러온다. 한 번 받은 뒤의 실패는 기존 목록을 그대로 보여 준다.
import Foundation
import Observation

@Observable @MainActor
final class ProfilesStore {
    private(set) var profiles: [ProfileSummary] = []
    private(set) var loaded = false
    /// 아직 한 번도 못 받은 채로 마지막 불러오기가 실패했으면 true.
    private(set) var loadFailed = false

    /// 삭제 결과 알림 한 줄(잠시 뒤 스스로 거둔다).
    private(set) var notice: ProfileNotice?

    @ObservationIgnored private let api: HermesAPI

    init(api: HermesAPI) { self.api = api }

    /// 상세에서 저장한 값을 목록에도 바로 반영한다.
    func apply(_ summary: ProfileSummary) {
        if let index = profiles.firstIndex(where: { $0.name == summary.name }) { profiles[index] = summary }
    }

    /// 상세에서 프로필을 지운 뒤: 목록에서 바로 빼고 알림을 띄운 다음 서버 목록을 새로 받는다.
    func deleted(name: String, settling: Bool, noticeLifetime: Duration = .seconds(5)) async {
        profiles.removeAll { $0.name == name }
        let new = ProfileNotice.deleted(settling: settling)
        notice = new
        Task { [weak self] in
            try? await Task.sleep(for: noticeLifetime)
            guard let self, self.notice == new else { return }
            self.notice = nil
        }
        await refresh()
    }

    func refresh() async {
        do {
            profiles = try await api.profiles()
            loaded = true
            loadFailed = false
        } catch is CancellationError {
            return
        } catch {
            if !loaded { loadFailed = true }
        }
    }
}

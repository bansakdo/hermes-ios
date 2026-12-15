// 구현 목적: 플러그인 상세(스펙 iOS PluginDetail)의 상태 — 켜기, 필요한 키 저장, 삭제.
// 설계: McpDetailModel과 같은 규칙 — 서버 응답으로만 item을 바꾸고, 실패하면 이전 값을 두어 스위치가 저절로 되돌아간다.
// hermes-app(protected)은 켜고 끌 수 없고 키도 쓸 수 없다(서버도 409 protected로 거절). 키 값은 보내기만 하고 다시 보이지 않는다.
import Foundation
import Observation

@Observable @MainActor
final class PluginDetailModel {
    private(set) var item: PluginItem
    /// 키 이름 → 입력 중인 값. 저장에 성공하면 비운다.
    var keyDrafts: [String: String] = [:]
    /// 마지막 켜기·끄기의 적용 시점.
    private(set) var activation: PluginActivation?
    var notice: String?
    private(set) var busy = false
    /// 켜기 요청 중 스위치가 보일 값(응답 전 되튀지 않게).
    private(set) var pendingEnabled: Bool?

    @ObservationIgnored private let api: ToolConnectionsAPI
    @ObservationIgnored let profile: String

    init(api: ToolConnectionsAPI, profile: String, item: PluginItem) {
        self.api = api
        self.profile = profile
        self.item = item
    }

    var canToggle: Bool { !item.protected }
    var canRemove: Bool { item.removable }
    var isEnabled: Bool { item.status == "enabled" }

    /// 빈 칸을 뺀 입력 값(앞뒤 공백 제거).
    private var filledDrafts: [String: String] {
        keyDrafts.compactMapValues { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
    }

    var hasKeyDrafts: Bool { !filledDrafts.isEmpty }

    @discardableResult
    func setEnabled(_ on: Bool) async -> Bool {
        guard canToggle, !busy else { return false }
        busy = true
        pendingEnabled = on
        defer {
            busy = false
            pendingEnabled = nil
        }
        do {
            let result = try await api.setPluginEnabled(profile: profile, key: item.key, enabled: on)
            activation = result.activation
            notice = nil
            await applyResponse(result.plugin)
            return true
        } catch {
            notice = "저장 실패"
            return false
        }
    }

    func saveKeys() async {
        let values = filledDrafts
        guard !values.isEmpty, !item.protected, !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let saved = try await api.savePluginEnv(profile: profile, key: item.key, values: values)
            keyDrafts = [:]
            notice = "저장됨"
            await applyResponse(saved)
        } catch {
            notice = "저장 실패"
        }
    }

    /// 응답에 플러그인이 없으면(서버가 바뀐 뒤 못 찾음) 목록을 다시 받아 같은 키를 찾는다.
    private func applyResponse(_ fresh: PluginItem?) async {
        if let fresh {
            item = fresh
        } else if let list = try? await api.plugins(profile: profile), let found = list.first(where: { $0.key == item.key }) {
            item = found
        }
    }

    /// 성공하면 `.some(적용 시점)`, 실패·불가면 nil.
    func remove() async -> PluginActivation?? {
        guard canRemove, !busy else { return nil }
        busy = true
        defer { busy = false }
        do {
            return .some(try await api.removePlugin(profile: profile, key: item.key))
        } catch {
            notice = "삭제 실패"
            return nil
        }
    }
}

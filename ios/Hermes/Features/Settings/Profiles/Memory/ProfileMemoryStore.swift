// 구현 목적: 한 프로필의 기억(user·memory 두 대상) 화면 상태. 추가·바꾸기·지우기·설정 저장과 결과 알림 한 줄.
// 디자인 패턴: 쓰기는 서버가 항목 전체 일치로 검사한다. 항목이 그사이 바뀌었으면(409 changed) 알리고 다시 불러온다.
import Foundation
import Observation

/// 기억 화면 알림 한 줄. isError면 경고색, 아니면 성공색.
struct MemoryNotice: Equatable {
    var text: String
    var isError: Bool
    static func error(_ text: String) -> MemoryNotice { MemoryNotice(text: text, isError: true) }
}

extension InboxStore {
    /// 이 프로필의 열린 기억 요청 카드(편지함 kind memory). 기억 화면의 건수와 승인 대기 시트가 같이 쓴다.
    func openMemoryPrompts(profile: String) -> [Prompt] {
        items.compactMap { item in
            guard item.kind == "memory", let p = item.prompt, p.payload.profile == profile, p.isOpen else { return nil }
            return p
        }
    }
}

@Observable @MainActor
final class ProfileMemoryStore {
    private(set) var memory: ProfileMemory?
    var notice: MemoryNotice?
    /// 서버에 기억 기능이 없다(501 memory_unsupported).
    private(set) var unsupported = false
    private(set) var loadFailed = false

    private let api: HermesAPI
    private let profile: String

    init(api: HermesAPI, profile: String) {
        self.api = api
        self.profile = profile
    }

    func load() async {
        do {
            memory = try await api.profileMemory(name: profile)
            loadFailed = false
            unsupported = false
        } catch APIError.memory("memory_unsupported") {
            unsupported = true
        } catch is CancellationError {
        } catch {
            loadFailed = true
        }
    }

    /// 성공하면 true. 모든 프로필 쓰기는 notice가 결과 요약이다.
    func add(_ target: MemoryTarget, content: String, allProfiles: Bool = false) async -> Bool {
        await write(allProfiles) { try await self.api.addMemory(name: self.profile, target: target, content: content, allProfiles: allProfiles) }
    }

    func replace(_ target: MemoryTarget, old: String, content: String, allProfiles: Bool = false) async -> Bool {
        await write(allProfiles) {
            try await self.api.replaceMemory(name: self.profile, target: target, old: old, content: content, allProfiles: allProfiles)
        }
    }

    func remove(_ target: MemoryTarget, old: String, allProfiles: Bool = false) async -> Bool {
        await write(allProfiles) { try await self.api.removeMemory(name: self.profile, target: target, old: old, allProfiles: allProfiles) }
    }

    func setEnabled(_ target: MemoryTarget, _ on: Bool) async {
        await saveSettings(memoryEnabled: target == .memory ? on : nil, userEnabled: target == .user ? on : nil, writeApproval: nil)
    }

    func setWriteApproval(_ on: Bool) async {
        await saveSettings(memoryEnabled: nil, userEnabled: nil, writeApproval: on)
    }

    private func saveSettings(memoryEnabled: Bool?, userEnabled: Bool?, writeApproval: Bool?) async {
        guard let etag = memory?.etag else { return }
        notice = nil
        do {
            memory = try await api.saveMemorySettings(name: profile, etag: etag, memoryEnabled: memoryEnabled,
                                                      userEnabled: userEnabled, writeApproval: writeApproval)
        } catch APIError.conflict {
            notice = .error("다른 곳에서 바뀜 · 저장 안 됨")
            await load()
        } catch APIError.memory(let code) {
            await handle(code)
        } catch is CancellationError {
        } catch {
            notice = .error(MemoryPresentation.errorText(nil))
        }
    }

    private func write(_ allProfiles: Bool, _ call: () async throws -> MemoryWriteResult) async -> Bool {
        notice = nil
        do {
            let result = try await call()
            memory = result.memory
            if allProfiles {
                notice = MemoryNotice(text: MemoryPresentation.summary(result.results),
                                      isError: result.results.contains { $0.status == "failed" })
            }
            return true
        } catch APIError.memory(let code) {
            await handle(code)
        } catch is CancellationError {
        } catch {
            notice = .error(MemoryPresentation.errorText(nil))
        }
        return false
    }

    private func handle(_ code: String) async {
        if code == "memory_unsupported" { unsupported = true; return }
        notice = .error(MemoryPresentation.errorText(code))
        if code == "changed" { await load() }
    }
}

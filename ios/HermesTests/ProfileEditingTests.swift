import XCTest
@testable import Hermes

private func summary(display: String = "업무 개발", desc: String = "설명") -> ProfileSummary {
    ProfileSummary(name: "work-dev", displayName: display, description: desc, isDefault: false, model: "gpt-6.2-sol",
                   provider: "openai-codex", standalone: false, parked: false, served: true, skillCount: 1, cronCount: 0, alias: nil)
}

private func detail(etag: String = "e1", display: String = "업무 개발", desc: String = "설명",
                    effort: String? = "medium") -> ProfileDetail {
    ProfileDetail(summary: summary(display: display, desc: desc), reasoningEffort: effort, soulBytes: 10, etag: etag)
}

private func model(_ id: String, efforts: [String]) -> CatalogModel {
    CatalogModel(id: id, supportsReasoning: !efforts.isEmpty, reasoningKnown: true,
                 efforts: efforts.map { ReasoningEffort(value: $0, label: $0) }, defaultEffort: nil)
}

private let catalog = ModelCatalog(
    defaultModel: .init(provider: "openai-codex", model: "gpt-6.2-sol", reasoning: "medium"),
    providers: [
        ModelProvider(slug: "openai-codex", name: "OpenAI Codex",
                      models: [model("gpt-6.2-sol", efforts: ["low", "medium", "high"]), model("gpt-6-luna", efforts: ["low"])]),
        ModelProvider(slug: "nvidia", name: "NVIDIA", models: [model("nemotron", efforts: [])]),
    ])

@MainActor
final class ProfileEditingTests: XCTestCase {
    private func makeEditor(_ api: FakeAPI, etag: String = "e1",
                            lifetime: Duration = .seconds(5)) async -> ProfileEditor {
        api.profileDetails["work-dev"] = detail(etag: etag)
        let editor = ProfileEditor(api: api, name: "work-dev", savedNoticeLifetime: lifetime)
        await editor.load()
        return editor
    }

    func testSoulSaveSendsLoadedEtagAndShowsNewConversationNotice() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        _ = await editor.loadSoul()
        let ok = await editor.saveSoul("새 성격")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.soulSaves.first?.text, "새 성격")
        XCTAssertEqual(api.soulSaves.first?.etag, "e1")
        XCTAssertEqual(editor.notice, .saved(.newConversation))
        XCTAssertEqual(editor.notice?.text, "저장됨 · 새 대화부터 반영")
        XCTAssertEqual(editor.detail?.soulBytes, "새 성격".utf8.count)
        XCTAssertEqual(editor.detail?.etag, "e2")
    }

    func testModelSaveSendsOnlyChangesAndShowsNextTurnNotice() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        var next = savedModelDetail()
        next.etag = "e3"
        api.savedDetail = next
        let draft = ProfileModelDraft(model: ModelRef(provider: "openai-codex", id: "gpt-6-luna"), reasoning: "low")
        let ok = await editor.saveModel(draft)
        XCTAssertTrue(ok)
        XCTAssertEqual(api.configSaves.first?.model, ModelRef(provider: "openai-codex", id: "gpt-6-luna"))
        XCTAssertEqual(api.configSaves.first?.reasoning, "low")
        XCTAssertEqual(api.configSaves.first?.etag, "e1")
        XCTAssertEqual(editor.notice?.text, "저장됨 · 다음 턴부터 반영")
        XCTAssertEqual(editor.detail?.etag, "e3")
        XCTAssertEqual(editor.detail?.summary.model, "gpt-6-luna")
    }

    private func savedModelDetail() -> ProfileDetail {
        var d = detail(effort: "low")
        d.summary.model = "gpt-6-luna"
        return d
    }

    func testModelUnchangedDoesNotCallServer() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let ok = await editor.saveModel(ProfileModelDraft(detail: editor.detail!))
        XCTAssertTrue(ok)
        XCTAssertTrue(api.configSaves.isEmpty)
        XCTAssertNil(editor.notice)
    }

    func testMetaSendsOnlyChangedFieldsTrimmed() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let ok = await editor.saveMeta(displayName: "  새 이름 ", description: "설명")
        XCTAssertTrue(ok)
        XCTAssertEqual(api.metaSaves.first?.displayName, "새 이름")
        XCTAssertNil(api.metaSaves.first?.description)
        XCTAssertEqual(editor.notice, .saved(.immediate))
    }

    func testConflictShowsNoticeAndReloadFetchesFresh() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.profileEditError = .conflict(nil)
        let ok = await editor.saveMeta(displayName: "다른 이름", description: "설명")
        XCTAssertFalse(ok)
        XCTAssertEqual(editor.notice, .conflict)
        XCTAssertEqual(editor.notice?.text, "다른 곳에서 바뀜 · 저장 안 됨")
        api.profileEditError = nil
        api.profileDetails["work-dev"] = detail(etag: "e9", display: "CLI에서 바꿈")
        let reloaded = await editor.reload()
        XCTAssertTrue(reloaded)
        XCTAssertNil(editor.notice)
        XCTAssertEqual(editor.detail?.etag, "e9")
        XCTAssertEqual(editor.detail?.summary.displayName, "CLI에서 바꿈")
    }

    func testFailureNoticesUseShortNounReason() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.profileEditError = .badRequest("model switch rejected")
        _ = await editor.saveModel(ProfileModelDraft(model: ModelRef(provider: "nvidia", id: "nemotron"), reasoning: nil))
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 모델 변경 거절")
        api.profileEditError = .unreachable
        _ = await editor.saveSoul("x")
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 서버 연결 확인 필요")
        api.profileEditError = .server(500)
        _ = await editor.saveMeta(displayName: "a", description: "설명")
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 서버 오류")
    }

    func testSoulOverLimitIsBlockedBeforeServer() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let atLimit = String(repeating: "a", count: ProfileEditor.soulLimitBytes)
        XCTAssertFalse(ProfileEditor.soulTooLarge(atLimit))
        let over = atLimit + "a"
        XCTAssertTrue(ProfileEditor.soulTooLarge(over))
        // 한글은 글자당 3바이트: 글자 수가 아니라 바이트로 센다.
        XCTAssertTrue(ProfileEditor.soulTooLarge(String(repeating: "가", count: 21846)))
        let ok = await editor.saveSoul(over)
        XCTAssertFalse(ok)
        XCTAssertTrue(api.soulSaves.isEmpty)
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 64KB 초과")
    }

    func testModelDraftDropsUnsupportedReasoning() {
        let draft = ProfileModelDraft(model: ModelRef(provider: "openai-codex", id: "gpt-6.2-sol"), reasoning: "high")
        XCTAssertEqual(draft.selecting(ModelRef(provider: "openai-codex", id: "gpt-6-luna"), in: catalog).reasoning, nil)
        XCTAssertEqual(draft.selecting(ModelRef(provider: "nvidia", id: "nemotron"), in: catalog).reasoning, nil)
        XCTAssertEqual(draft.selecting(ModelRef(provider: "openai-codex", id: "gpt-6.2-sol"), in: catalog).reasoning, "high")
    }

    func testModelDraftChangesAreOnlyDifferences() {
        let base = ProfileModelDraft(model: ModelRef(provider: "openai-codex", id: "gpt-6.2-sol"), reasoning: "medium")
        XCTAssertNil(base.changes(from: base))
        var onlyEffort = base
        onlyEffort.reasoning = "high"
        let c = onlyEffort.changes(from: base)
        XCTAssertNil(c?.model)
        XCTAssertEqual(c?.reasoning, "high")
    }

    func testChainedSavesEachSendTheFreshEtag() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        var afterModel = savedModelDetail()
        afterModel.etag = "e2"
        api.savedDetail = afterModel
        _ = await editor.saveModel(ProfileModelDraft(model: ModelRef(provider: "openai-codex", id: "gpt-6-luna"), reasoning: "low"))
        // 성격 편집 화면을 여는 순간 새로 받은 etag(e7)로 저장하고, 응답의 etag(e2)가 상세에 남는다.
        api.soulValue = ProfileSoul(text: "옛 성격", etag: "e7")
        _ = await editor.loadSoul()
        _ = await editor.saveSoul("새 성격")
        var afterMeta = afterModel
        afterMeta.etag = "e5"
        api.savedDetail = afterMeta
        _ = await editor.saveMeta(displayName: "바뀐 이름", description: "설명")
        XCTAssertEqual(api.configSaves.map(\.etag), ["e1"])
        XCTAssertEqual(api.soulSaves.map(\.etag), ["e7"])
        XCTAssertEqual(api.metaSaves.map(\.etag), ["e2"])
    }

    func testConflictOnSoulAndConfigPaths() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        _ = await editor.loadSoul()
        api.profileEditError = .conflict(nil)
        let soulOK = await editor.saveSoul("x")
        XCTAssertFalse(soulOK)
        XCTAssertEqual(editor.notice, .conflict)
        editor.clearNotice()
        let modelOK = await editor.saveModel(ProfileModelDraft(model: ModelRef(provider: "openai-codex", id: "gpt-6-luna"), reasoning: nil))
        XCTAssertFalse(modelOK)
        XCTAssertEqual(editor.notice, .conflict)
        XCTAssertEqual(editor.detail?.etag, "e1")
        XCTAssertEqual(editor.detail?.soulBytes, 10)
    }

    func testClearingDisplayNameSendsEmptyString() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        _ = await editor.saveMeta(displayName: "  ", description: "설명")
        XCTAssertEqual(api.metaSaves.first?.displayName, "")
        XCTAssertNil(api.metaSaves.first?.description)
    }

    func testSavedNoticeClearsItselfButConflictStays() async throws {
        let api = FakeAPI()
        let editor = await makeEditor(api, lifetime: .milliseconds(30))
        _ = await editor.saveMeta(displayName: "새 이름", description: "설명")
        XCTAssertEqual(editor.notice, .saved(.immediate))
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertNil(editor.notice)
        api.profileEditError = .conflict(nil)
        _ = await editor.saveMeta(displayName: "또 다른 이름", description: "설명")
        try await Task.sleep(for: .milliseconds(200))
        XCTAssertEqual(editor.notice, .conflict)
    }
}

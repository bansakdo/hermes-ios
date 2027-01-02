import XCTest
@testable import Hermes

/// 새 대화 화면의 모델·추론 강도 칩: 보일 때, 바꿈 표시, 프로필을 바꾸면 기본으로, 첫 메시지에 실어 보내기.
final class NewChatModelLogicTests: XCTestCase {
    func testChipShowsForEveryProfileChoiceIncludingAutoButNotSecret() {
        XCTAssertTrue(NewChatModel.showsChip(supported: true, secret: false), "자동도 보인다(기본 프로필의 목록)")
        XCTAssertFalse(NewChatModel.showsChip(supported: false, secret: false))
        XCTAssertFalse(NewChatModel.showsChip(supported: true, secret: true))
    }

    func testChangedOnlyWhenSomethingWasChosen() {
        XCTAssertFalse(NewChatModel.isChanged(nil))
        XCTAssertFalse(NewChatModel.isChanged(ChatSettings(model: nil, reasoning: nil)))
        XCTAssertTrue(NewChatModel.isChanged(ChatSettings(model: nil, reasoning: "high")))
        XCTAssertTrue(NewChatModel.isChanged(ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: nil)))
    }

    func testChipLabelFollowsTheProfileDefaultUntilChanged() {
        XCTAssertEqual(ModelChip.text(settings: nil, catalog: testCatalog), "gpt-6.1-sol · medium")
        let luna = ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: "low")
        XCTAssertEqual(ModelChip.text(settings: luna, catalog: testCatalog), "gpt-6-luna · low")
        XCTAssertEqual(NewChatModel.accessibilityLabel(settings: luna, catalog: testCatalog), "모델 gpt-6-luna · low, 바뀜")
        XCTAssertEqual(NewChatModel.accessibilityLabel(settings: nil, catalog: testCatalog), "모델 gpt-6.1-sol · medium")
    }

    func testChoosingAnotherProfileResetsToItsDefault() {
        let high = ChatSettings(model: nil, reasoning: "high")
        XCTAssertNil(NewChatModel.settings(afterProfileChange: "default", to: "work", current: high))
        XCTAssertNil(NewChatModel.settings(afterProfileChange: "work", to: nil, current: high))
        XCTAssertEqual(NewChatModel.settings(afterProfileChange: "work", to: "work", current: high), high)
    }

    func testRequestSettingsOnlyForAChange() {
        let high = ChatSettings(model: nil, reasoning: "high")
        XCTAssertEqual(NewChatModel.requestSettings(high), high)
        XCTAssertNil(NewChatModel.requestSettings(ChatSettings(model: nil, reasoning: nil)))
        XCTAssertNil(NewChatModel.requestSettings(nil))
    }
}

@MainActor
final class NewChatModelStoreTests: XCTestCase {
    private var api: FakeAPI!
    private var store: ChatStore!
    private let luna = ChatSettings(model: ModelRef(provider: "codex", id: "gpt-6-luna"), reasoning: "low")

    override func setUp() async throws {
        api = FakeAPI()
        api.conversationsList = [conv("c_1")]
        store = ChatStore(api: api)
    }

    func testSettingsGoWithTheFirstMessageAndSeedTheNewChat() async {
        let outcome = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil, profileAuto: nil))
        XCTAssertEqual(api.sendSettings, [luna])
        XCTAssertEqual(store.chatSettings["c_new"], luna, "새 대화의 칩이 고른 값으로 바로 보인다")
    }

    func testNoSettingsSendsNone() async {
        _ = await store.send(text: "hi", in: nil, profile: "default")
        XCTAssertEqual(api.sendSettings, [nil])
        XCTAssertNil(store.chatSettings["c_new"])
    }

    func testExistingAndSecretChatsNeverSendSettings() async {
        _ = await store.send(text: "more", in: "c_1", settings: luna)
        _ = await store.send(text: "quiet", in: nil, settings: luna, secret: true)
        XCTAssertEqual(api.sendSettings, [nil, nil])
        XCTAssertNil(store.chatSettings["c_1"])
    }

    func testRetryKeepsTheChosenSettings() async throws {
        api.sendError = .unreachable
        _ = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendSettings, [luna, luna])
        XCTAssertEqual(store.chatSettings["c_new"], luna)
    }

    func testRejectedSettingsLeaveTheMessageUnsentAndAskToPickAgain() async {
        api.sendError = .badRequest("unknown model")
        let outcome = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        XCTAssertEqual(outcome, .settingsRejected(text: "hi", attachments: [], profile: "default"), "글을 입력창에 돌려준다")
        XCTAssertNil(store.messages[ChatStore.draftChatId], "보내지 않은 메시지를 남기지 않는다")
        XCTAssertEqual(store.lastMutationError, "모델 설정 실패 · 다시 선택 필요")
        XCTAssertEqual(api.sendSettings, [luna], "프로필 기본으로 몰래 다시 보내지 않는다")
        XCTAssertNil(store.chatSettings["c_new"])
    }

    func testUncheckedSettingsAlsoAskToPickAgain() async {
        api.sendError = .badRequest("model settings unavailable")
        let outcome = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        XCTAssertEqual(outcome, .settingsRejected(text: "hi", attachments: [], profile: "default"))
        XCTAssertEqual(store.lastMutationError, "모델 설정 실패 · 다시 선택 필요")
    }

    func testProfileAnswerKeepsAutoSettingsOnlyForTheDefaultProfile() async throws {
        let ask = PostMessageResponse(chatId: nil, message: nil, routed: "new", profile: nil, profileRoute: "asked",
                                      profileCandidates: ["work", "default"])
        api.profileRouteNext = ask
        _ = await store.send(text: "hi", in: nil, settings: luna)
        var localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        _ = await store.confirmProfile(localId, profile: "default")
        XCTAssertEqual(api.sendSettings, [luna, luna], "기본 프로필이면 기본 목록에서 고른 값이 그대로 맞다")

        api.profileRouteNext = ask
        _ = await store.send(text: "again", in: nil, settings: luna)
        localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        _ = await store.confirmProfile(localId, profile: "work")
        XCTAssertEqual(api.sendSettings.suffix(2), [luna, nil], "다른 프로필이면 그 프로필 기본")
    }

    func testOtherBadRequestsKeepTheSettingsForTheRetry() async throws {
        api.sendError = .badRequest("text is required")
        let outcome = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        XCTAssertEqual(outcome, .failed)
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendSettings, [luna, luna])
    }

    func testAutoUsesTheDefaultProfileCatalog() async {
        var work = testCatalog
        work.defaultModel = .init(provider: "local", model: "qwen3.6", reasoning: nil)
        api.profileModelsValue = work
        await store.loadCatalog(forProfile: "work")
        await store.loadCatalog(forProfile: nil)
        XCTAssertEqual(store.catalog(forProfile: nil), testCatalog)
        XCTAssertEqual(ModelChip.text(settings: nil, catalog: store.catalog(forProfile: nil)), "gpt-6.1-sol · medium")
        XCTAssertEqual(api.catalogCalls, 1, "자동은 GET /models")
    }

    func testAutoSendsTheSettingsButTakesTheServerValueForTheChat() async {
        let outcome = await store.send(text: "hi", in: nil, settings: luna)
        XCTAssertEqual(outcome, .sent(chatId: "c_new", messageId: "m_1", autoRouted: nil, profileAuto: nil))
        XCTAssertEqual(api.sendProfiles, [nil])
        XCTAssertEqual(api.sendSettings, [luna])
        XCTAssertNil(store.chatSettings["c_new"], "고른 프로필이 아니면 서버가 기본으로 바꿨을 수 있어 미리 넣지 않는다")
    }

    func testCatalogForAProfile() async {
        var work = testCatalog
        work.defaultModel = .init(provider: "local", model: "qwen3.6", reasoning: nil)
        api.profileModelsValue = work
        XCTAssertNil(store.catalog(forProfile: "work"))
        await store.loadCatalog(forProfile: "work")
        XCTAssertEqual(store.catalog(forProfile: "work"), work)
        XCTAssertEqual(api.profileModelsCalls, 1)
        await store.loadCatalog(forProfile: "default")
        XCTAssertEqual(store.catalog(forProfile: "default"), testCatalog)
        XCTAssertEqual(store.catalog(forProfile: nil), testCatalog)
        XCTAssertEqual(api.catalogCalls, 1)
    }
}

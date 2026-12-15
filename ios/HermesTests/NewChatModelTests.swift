import XCTest
@testable import Hermes

/// 새 대화 화면의 모델·추론 강도 칩: 보일 때, 바꿈 표시, 프로필을 바꾸면 기본으로, 첫 메시지에 실어 보내기.
final class NewChatModelLogicTests: XCTestCase {
    func testChipShowsOnlyForAChosenProfileOutsideSecret() {
        XCTAssertTrue(NewChatModel.showsChip(profile: "default", supported: true, secret: false))
        XCTAssertTrue(NewChatModel.showsChip(profile: "work", supported: true, secret: false))
        XCTAssertFalse(NewChatModel.showsChip(profile: nil, supported: true, secret: false), "자동은 프로필이 정해지지 않아 숨긴다")
        XCTAssertFalse(NewChatModel.showsChip(profile: "default", supported: false, secret: false))
        XCTAssertFalse(NewChatModel.showsChip(profile: "default", supported: true, secret: true))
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

    func testRequestSettingsOnlyForAChosenProfileAndAChange() {
        let high = ChatSettings(model: nil, reasoning: "high")
        XCTAssertEqual(NewChatModel.requestSettings(high, profile: "default"), high)
        XCTAssertNil(NewChatModel.requestSettings(high, profile: nil))
        XCTAssertNil(NewChatModel.requestSettings(ChatSettings(model: nil, reasoning: nil), profile: "default"))
        XCTAssertNil(NewChatModel.requestSettings(nil, profile: "default"))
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

    func testRejectedSettingsAreDroppedSoTheRetryUsesTheDefault() async throws {
        api.sendError = .badRequest("unknown model")
        _ = await store.send(text: "hi", in: nil, profile: "default", settings: luna)
        let localId = try XCTUnwrap(store.messages[ChatStore.draftChatId]?.first?.id)
        api.sendError = nil
        _ = await store.retry(localId)
        XCTAssertEqual(api.sendSettings, [luna, nil])
        XCTAssertNil(store.chatSettings["c_new"])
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

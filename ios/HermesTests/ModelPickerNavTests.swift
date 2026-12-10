import XCTest
@testable import Hermes

final class ModelPickerNavTests: XCTestCase {
    private func single() -> ModelCatalog {
        ModelCatalog(defaultModel: testCatalog.defaultModel, providers: [testCatalog.providers[0]])
    }

    func testSkipsProviderLevelOnlyWithOneProvider() {
        XCTAssertFalse(ModelPickerNav.skipsProviderLevel(testCatalog))
        XCTAssertTrue(ModelPickerNav.skipsProviderLevel(single()))
    }

    func testFirstRoute() {
        XCTAssertEqual(ModelPickerNav.firstRoute(testCatalog), .providers)
        XCTAssertEqual(ModelPickerNav.firstRoute(single()), .models(provider: "codex"))
    }

    func testProviderOfSelection() {
        XCTAssertEqual(ModelPickerNav.provider(of: ModelRef(provider: "local", id: "qwen3.6"), in: testCatalog)?.name, "로컬")
        XCTAssertNil(ModelPickerNav.provider(of: nil, in: testCatalog))
        XCTAssertNil(ModelPickerNav.provider(of: ModelRef(provider: "gone", id: "x"), in: testCatalog))
    }

    func testCountText() {
        XCTAssertEqual(ModelPickerNav.countText(testCatalog.providers[0]), "2개")
        XCTAssertEqual(ModelPickerNav.countText(testCatalog.providers[1]), "1개")
    }
}

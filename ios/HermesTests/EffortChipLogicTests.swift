import XCTest
@testable import Hermes

final class EffortChipLogicTests: XCTestCase {
    private let efforts = ["low", "medium", "high"]

    func testMarkedDefault() {
        XCTAssertEqual(EffortChipLogic.markedDefault(efforts: efforts, defaultValue: "medium"), "medium")
        XCTAssertNil(EffortChipLogic.markedDefault(efforts: efforts, defaultValue: "none"))
        XCTAssertNil(EffortChipLogic.markedDefault(efforts: efforts, defaultValue: nil))
    }

    func testLeadingDefaultOnlyWhenNoMark() {
        XCTAssertFalse(EffortChipLogic.showsLeadingDefault(allowsDefault: true, marked: "medium"))
        XCTAssertTrue(EffortChipLogic.showsLeadingDefault(allowsDefault: true, marked: nil))
        XCTAssertFalse(EffortChipLogic.showsLeadingDefault(allowsDefault: false, marked: nil))
    }

    func testSelectionNilDrawsDefaultSelected() {
        XCTAssertTrue(EffortChipLogic.isSelected("medium", selection: nil, marked: "medium"))
        XCTAssertFalse(EffortChipLogic.isSelected("low", selection: nil, marked: "medium"))
        XCTAssertTrue(EffortChipLogic.isSelected("low", selection: "low", marked: "medium"))
        XCTAssertFalse(EffortChipLogic.isSelected("medium", selection: "low", marked: "medium"))
        XCTAssertFalse(EffortChipLogic.isSelected("medium", selection: nil, marked: nil))
    }

    func testTapping() {
        XCTAssertNil(EffortChipLogic.selection(tapping: "medium", marked: "medium", allowsDefault: true))
        XCTAssertEqual(EffortChipLogic.selection(tapping: "high", marked: "medium", allowsDefault: true), "high")
        XCTAssertEqual(EffortChipLogic.selection(tapping: "medium", marked: "medium", allowsDefault: false), "medium")
    }

    func testLabel() {
        XCTAssertEqual(EffortChipLogic.label("medium", isDefault: true), "medium, 기본")
        XCTAssertEqual(EffortChipLogic.label("low", isDefault: false), "low")
    }
}

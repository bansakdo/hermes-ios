import XCTest
@testable import Hermes

final class JobFormModelTests: XCTestCase {
    private func valid() -> JobFormModel {
        var f = JobFormModel()
        f.name = "주간 정리"
        f.prompt = "지난주 내역 정리"
        return f
    }

    func testValidateRequiresNamePromptTarget() {
        var f = valid()
        XCTAssertNil(f.validate())
        f.name = "  "
        XCTAssertEqual(f.validate(), "이름 필요")
        f = valid(); f.prompt = ""
        XCTAssertEqual(f.validate(), "할 일 필요")
        f = valid(); f.targets = []
        XCTAssertEqual(f.validate(), "받을 곳 필요")
        f = valid(); f.scheduleKind = .weekly
        XCTAssertEqual(f.validate(), "요일 필요")
        f = valid(); f.scheduleKind = .cron; f.cronExpr = "0 5 *"
        XCTAssertEqual(f.validate(), "일정 형식 오류")
        f = valid(); f.name = String(repeating: "가", count: 81)
        XCTAssertNotNil(f.validate())
    }

    func testNonEditableSkipsPromptAndSchedule() {
        var f = valid(); f.prompt = ""; f.editable = false
        XCTAssertNil(f.validate())
        XCTAssertNil(f.payload()["prompt"])
        XCTAssertNil(f.payload()["schedule"])
    }

    func testPayloadEachScheduleKind() {
        var f = valid()
        f.scheduleKind = .interval; f.intervalMinutes = 30
        XCTAssertEqual(f.payload()["schedule"] as? NSDictionary, ["kind": "interval", "minutes": 30])
        f.scheduleKind = .daily; f.time = "05:00"
        XCTAssertEqual(f.payload()["schedule"] as? NSDictionary, ["kind": "daily", "time": "05:00"])
        f.scheduleKind = .weekly; f.weekdays = [3, 1]
        XCTAssertEqual(f.payload()["schedule"] as? NSDictionary, ["kind": "weekly", "days": [1, 3], "time": "05:00"])
        f.scheduleKind = .cron; f.cronExpr = "0  5 * * 1-5"
        XCTAssertEqual(f.payload()["schedule"] as? NSDictionary, ["kind": "cron", "expr": "0 5 * * 1-5"])
        let p = f.payload()
        XCTAssertEqual(p["name"] as? String, "주간 정리")
        XCTAssertEqual(p["deliver"] as? [String], ["hermes-app"])
        XCTAssertTrue(p["model"] is NSNull)
        XCTAssertTrue(p["reasoning"] is NSNull)
        XCTAssertEqual(p["enabled"] as? Bool, true)
    }

    func testPayloadCarriesModelAndReasoning() {
        var f = valid()
        f.selectModel(ModelRef(provider: "codex", id: "gpt-6-luna"), catalog: testCatalog)
        f.reasoning = "low"
        let model = f.payload()["model"] as? [String: String]
        XCTAssertEqual(model, ["provider": "codex", "id": "gpt-6-luna"])
        XCTAssertEqual(f.payload()["reasoning"] as? String, "low")
    }

    func testChangingModelResetsUnsupportedReasoning() {
        var f = valid()
        f.selectModel(ModelRef(provider: "codex", id: "gpt-6.1-sol"), catalog: testCatalog)
        XCTAssertNil(f.model, "default model is stored as nil")
        f.reasoning = "xhigh"
        f.selectModel(ModelRef(provider: "codex", id: "gpt-6-luna"), catalog: testCatalog)
        XCTAssertNil(f.reasoning)
        f.reasoning = "low"
        f.selectModel(ModelRef(provider: "local", id: "qwen3.6"), catalog: testCatalog)
        XCTAssertNil(f.reasoning)
        f.selectModel(nil, catalog: testCatalog)
        XCTAssertNil(f.model)
    }

    func testDuplicateAppendsCopySuffix() {
        var f = valid(); f.name = "백업"
        XCTAssertEqual(f.duplicated().name, "백업 복사본")
        f.name = String(repeating: "가", count: 80)
        let copy = f.duplicated().name
        XCTAssertEqual(copy.count, 80)
        XCTAssertTrue(copy.hasSuffix(" 복사본"))
    }

    func testEditPrefillsFromJob() {
        let form = JobFormData(name: "HA", prompt: "동기화", schedule: ScheduleSpec(kind: "weekly", minutes: nil, time: "04:00", days: [0, 6], expr: nil),
                               deliver: ["hermes-app", "discord:1234"], model: JobModelPin(provider: "codex", id: "gpt-6-luna"),
                               reasoning: "low", enabled: false, editable: true)
        let f = JobFormModel(form: form)
        XCTAssertEqual(f.name, "HA")
        XCTAssertEqual(f.scheduleKind, .weekly)
        XCTAssertEqual(f.weekdays, [0, 6])
        XCTAssertEqual(f.time, "04:00")
        XCTAssertEqual(f.targets, ["hermes-app", "discord:1234"])
        XCTAssertEqual(f.model?.id, "gpt-6-luna")
        XCTAssertEqual(f.reasoning, "low")
        XCTAssertFalse(f.enabled)
        let cron = JobFormModel(form: JobFormData(name: "c", prompt: "p", schedule: ScheduleSpec(kind: "cron", minutes: nil, time: nil, days: nil, expr: "0 5 * * 1-5"),
                                                  deliver: [], model: nil, reasoning: nil, enabled: true, editable: true))
        XCTAssertEqual(cron.scheduleKind, .cron)
        XCTAssertEqual(cron.cronExpr, "0 5 * * 1-5")
    }

    func testEditableFormWithoutScheduleKeepsDefaults() {
        let f = JobFormModel(form: JobFormData(name: "n", prompt: "p", schedule: nil, deliver: ["hermes-app"],
                                               model: nil, reasoning: nil, enabled: true, editable: true))
        XCTAssertEqual(f.scheduleKind, .daily)
        XCTAssertEqual(f.time, "09:00")
        XCTAssertNotNil(f.scheduleSpec)
    }

    private func loaded(model: JobModelPin? = JobModelPin(provider: "codex", id: "gpt-6-luna"), reasoning: String? = "low") -> JobFormModel {
        JobFormModel(form: JobFormData(name: "HA", prompt: "동기화",
                                       schedule: ScheduleSpec(kind: "interval", minutes: 30, time: nil, days: nil, expr: nil),
                                       deliver: ["hermes-app"], model: model, reasoning: reasoning, enabled: true, editable: true))
    }

    func testChangesHoldOnlyEditedFields() {
        let original = loaded()
        XCTAssertTrue(original.changes(from: original).isEmpty)
        var f = original
        f.name = "HA 2"
        XCTAssertEqual(Set(f.changes(from: original).keys), ["name"])
        f.intervalMinutes = 45
        XCTAssertEqual(Set(f.changes(from: original).keys), ["name", "schedule"])
        XCTAssertEqual(f.changes(from: original)["schedule"] as? NSDictionary, ["kind": "interval", "minutes": 45])
        f = original; f.enabled = false
        XCTAssertEqual(Set(f.changes(from: original).keys), ["enabled"])
        f = original; f.reasoning = "medium"
        XCTAssertEqual(Set(f.changes(from: original).keys), ["reasoning"])
        f = original; f.selectModel(nil, catalog: testCatalog)
        XCTAssertEqual(Set(f.changes(from: original).keys), ["model"], "low is offered by the default model too")
        XCTAssertTrue(f.changes(from: original)["model"] is NSNull)
        f = original; f.targets = ["hermes-app", "discord:1"]
        XCTAssertEqual(f.changes(from: original)["deliver"] as? [String], ["discord:1", "hermes-app"])
    }

    func testProviderlessPinShownAndKeptUnlessChanged() {
        let original = loaded(model: JobModelPin(provider: nil, id: "gpt-x"), reasoning: "turbo")
        XCTAssertNil(original.model)
        XCTAssertEqual(original.providerlessModel, "gpt-x")
        XCTAssertEqual(original.modelTitle, "gpt-x")
        let pin = original.payload()["model"] as? [String: Any]
        XCTAssertEqual(pin?["id"] as? String, "gpt-x")
        XCTAssertTrue(pin?["provider"] is NSNull)
        var f = original
        f.name = "다른 이름"
        XCTAssertNil(f.changes(from: original)["model"], "an unrelated edit keeps the pin")
        XCTAssertNil(f.changes(from: original)["reasoning"])
        f.selectModel(ModelRef(provider: "codex", id: "gpt-6-luna"), catalog: testCatalog)
        XCTAssertNil(f.providerlessModel)
        XCTAssertEqual(f.changes(from: original)["model"] as? [String: String], ["provider": "codex", "id": "gpt-6-luna"])
        f = original
        f.selectModel(nil, catalog: testCatalog)
        XCTAssertEqual(f.modelTitle, "기본 모델 사용")
        XCTAssertTrue(f.changes(from: original)["model"] is NSNull)
    }

    func testFormDecodesProviderlessPin() throws {
        let json = #"{"name":"n","prompt":"p","schedule":null,"deliver":["hermes-app"],"model":{"provider":null,"id":"gpt-x"},"reasoning":null,"enabled":true,"editable":true}"#
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let form = try decoder.decode(JobFormData.self, from: Data(json.utf8))
        XCTAssertEqual(form.model, JobModelPin(provider: nil, id: "gpt-x"))
    }

    func testIncompleteCronHasNoSpec() {
        var f = JobFormModel(); f.scheduleKind = .cron; f.cronExpr = "0 5 *"
        XCTAssertNil(f.scheduleSpec)
    }
}

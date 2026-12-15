// 구현 목적: 실제 플러그인을 상대로 도구를 여러 번 쓰는 턴을 보내고, 답이 끝날 때까지 활동 줄(도는 중·요약·턴 묶음·입력 중)이
// 어떻게 바뀌는지 짧은 간격으로 적는다. 도구마다 줄이 나타났다 사라지는 깜빡임을 잡으려는 확인용이다.
// 토큰은 실행 환경(TEST_RUNNER_HERMES_UITEST_TOKEN)에서만 읽고, 없으면 건너뛴다. 끝나면 대화 id를 출력한다(보관은 밖에서).
import XCTest

final class ToolActivityLiveTests: XCTestCase {
    private static let server = ProcessInfo.processInfo.environment["HERMES_UITEST_SERVER"] ?? "https://my-mac.example.ts.net/app"
    private static let prompt = ProcessInfo.processInfo.environment["HERMES_UITEST_PROMPT"]
        ?? "터미널에서 date, uptime, sw_vers 명령을 하나씩 따로 실행하고 결과를 표로 정리해 줘"

    func testToolTurnActivityTimeline() throws {
        guard let token = ProcessInfo.processInfo.environment["HERMES_UITEST_TOKEN"], !token.isEmpty else {
            throw XCTSkip("HERMES_UITEST_TOKEN 이 없어 실서버 UI 테스트를 건너뜀")
        }
        let app = XCUIApplication()
        app.launchEnvironment["HERMES_UITEST_SERVER"] = Self.server
        app.launchEnvironment["HERMES_UITEST_TOKEN"] = token
        app.launch()
        // 알림 권한 창이 활동 줄을 가리지 않게 먼저 닫는다(처음 설치 때 한 번).
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allow = springboard.buttons["허용"]
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        app.tabBars.buttons["채팅"].tap()
        let newChat = app.navigationBars.buttons["새 대화"]
        XCTAssertTrue(newChat.waitForExistence(timeout: 10))
        newChat.tap()
        let input = app.descendants(matching: .any).matching(identifier: "composer.input").firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText(Self.prompt)
        app.buttons["composer.send"].tap()

        // 활동 줄 후보: 도는 중(tool.activity), 요약(tool.summary), 턴 묶음(turn.activity), 입력 중(chat.typing), 도구 카드.
        let ids = ["tool.activity", "tool.summary", "turn.activity", "chat.typing", "message.tool"]
        let start = Date()
        var last = ""
        var lines: [String] = []
        var doneSince: Date?
        var baseline: Int?  // 보낼 때 이미 있던 답 수(같은 대화의 앞 턴): 새 답이 생겨야 끝으로 본다.
        while Date().timeIntervalSince(start) < 300 {
            // 한 번에 찍은 접근성 트리에서 읽는다(요소별로 따로 물으면 그 사이 사라진 요소에서 실패한다).
            guard let tree = try? app.snapshot() else { continue }
            var found: [String: [String]] = [:]
            func walk(_ node: XCUIElementSnapshot) {
                if ids.contains(node.identifier) || node.identifier == "message.assistant" {
                    found[node.identifier, default: []].append(node.label)
                }
                node.children.forEach(walk)
            }
            walk(tree)
            let snapshot = ids.compactMap { id in found[id].map { "\(id)=\($0)" } }
            let answerState = (found["message.assistant"] ?? []).map { $0.hasSuffix("▍") ? "streaming" : "done(\($0.count))" }
            let line = (snapshot + ["answers=\(answerState)"]).joined(separator: " | ")
            if line != last {
                lines.append(String(format: "%6.2f ", Date().timeIntervalSince(start)) + line)
                last = line
            }
            // 끝: 요약이나 턴 묶음이 있고 도는 중 줄·입력 중이 없고 답이 끝난 상태로 6초.
            baseline = baseline ?? answerState.count
            let settled = answerState.count > (baseline ?? 0) && !answerState.contains("streaming")
                && !line.contains("tool.activity=") && !line.contains("chat.typing=")
            if settled { doneSince = doneSince ?? Date() } else { doneSince = nil }
            if let doneSince, Date().timeIntervalSince(doneSince) > 6 { break }
        }
        print("ACTIVITY-TIMELINE-BEGIN\n" + lines.joined(separator: "\n") + "\nACTIVITY-TIMELINE-END")
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = "final"
        shot.lifetime = .keepAlways
        add(shot)
    }
}

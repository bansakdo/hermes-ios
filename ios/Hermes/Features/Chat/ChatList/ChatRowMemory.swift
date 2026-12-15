// 구현 목적: 목록 셀 안 카드가 화면이 떠 있는 동안 기억할 작은 상태(최종 검토 I2). UICollectionView는 화면을 벗어난 셀을
// 다른 행에 다시 쓰므로, 카드 안 @State(도구 카드·생각 과정의 펼침, 승인·질문 카드의 직접 입력 글)는 돌아오면 사라진다.
// ChatView가 하나 들고 ChatRowEnvironment로 셀에 넣는다(편지함 리포트 펼침 expandedReports처럼 화면이 든다). 키는 메시지·묶음·prompt id.
// 셀 밖(편지함·기억 시트)의 카드는 이것이 없어 예전처럼 자기 @State를 쓴다.
import Observation

@Observable @MainActor
final class ChatRowMemory {
    /// 펼친 카드(toolKey·runKey·reasoningKey·briefKey·handoffKey).
    private(set) var expanded: Set<String> = []
    /// 승인·질문 카드에 적던 글(prompt id → 글).
    private(set) var drafts: [String: String] = [:]

    static func toolKey(_ messageId: String) -> String { "tool:" + messageId }
    /// 도구 묶음(ToolRun) 줄을 눌러 펼친 도구 목록(묶음 id = 첫 도구 메시지 id).
    static func runKey(_ runId: String) -> String { "run:" + runId }
    /// 답 안의 생각 과정은 메시지 id, 묶음 안의 생각 과정은 최종 답변 id(TurnActivity.finalId: 그 생각 과정의 주인).
    static func reasoningKey(_ id: String) -> String { "reasoning:" + id }
    /// 그룹 제안 카드의 넘길 요청 펼침(prompt id).
    static func briefKey(_ promptId: String) -> String { "brief:" + promptId }
    /// 이어짐 카드의 `넘긴 내용 전체 보기` 펼침(카드 메시지 id).
    static func handoffKey(_ messageId: String) -> String { "handoff:" + messageId }

    func isExpanded(_ key: String) -> Bool { expanded.contains(key) }

    func toggle(_ key: String) {
        if expanded.remove(key) == nil { expanded.insert(key) }
    }

    /// 펼친다(이미 펼쳤으면 그대로). 검색 이동이 묶음 안의 도구를 보일 때.
    func expand(_ key: String) { expanded.insert(key) }

    func draft(_ promptId: String) -> String { drafts[promptId] ?? "" }

    func setDraft(_ text: String, for promptId: String) {
        guard drafts[promptId, default: ""] != text else { return }
        drafts[promptId] = text.isEmpty ? nil : text
    }
}

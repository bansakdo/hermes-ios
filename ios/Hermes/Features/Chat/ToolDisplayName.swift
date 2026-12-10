// 구현 목적: Hermes 도구 이름(`search_files`)을 화면에 보일 한국어 이름(`파일 검색`)으로 바꾼다. 통화 자막의 도구 줄과 도구 카드 제목이 쓴다.
// 이름은 Hermes 코어 도구 등록 이름(tools/*.py의 registry 이름)을 따른다. 모르는 도구는 원래 이름을 읽기 좋게(`_`·`-` → 공백) 보인다.
import Foundation

extension ToolCallPresentation {
    /// 화면에 보일 도구 이름. 명사형(`웹 검색`, `명령 실행`, `파일 읽기`).
    static func displayName(_ raw: String) -> String {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = name.lowercased()
        if let known = toolNames[key] { return known }
        // MCP 서버가 준 도구(`mcp__<서버>__<도구>`)는 서버·도구 이름이 제각각이라 한 이름으로 보인다.
        if key.hasPrefix("mcp__") || key.hasPrefix("mcp_") { return "MCP 도구" }
        for (prefix, family) in familyNames where key.hasPrefix(prefix) { return family }
        return readable(name)
    }

    /// 모르는 도구: `_`·`-`를 공백으로 바꾸고 겹친 공백을 줄인다. 비면 `도구`.
    static func readable(_ raw: String) -> String {
        let words = raw.split(whereSeparator: { $0 == "_" || $0 == "-" || $0.isWhitespace })
        return words.isEmpty ? "도구" : words.joined(separator: " ")
    }

    /// 코어 도구 이름 → 한국어 이름(소문자 키).
    static let toolNames: [String: String] = [
        // 웹
        "web_search": "웹 검색",
        "web_extract": "웹 페이지 읽기",
        "web_fetch": "웹 페이지 읽기",
        "fetch": "웹 페이지 읽기",
        "x_search": "X 검색",
        // 명령·코드
        "terminal": "명령 실행",
        "bash": "명령 실행",
        "shell": "명령 실행",
        "process_manage": "프로세스 관리",
        "read_terminal": "터미널 읽기",
        "close_terminal": "터미널 닫기",
        "execute_code": "코드 실행",
        // 파일
        "read_file": "파일 읽기",
        "write_file": "파일 쓰기",
        "search_files": "파일 검색",
        "patch": "파일 수정",
        // 기억·스킬
        "memory": "기억",
        "skills_list": "스킬 목록",
        "skill_view": "스킬 보기",
        "skill_manage": "스킬 관리",
        // 작업(크론)
        "cronjob_manage": "작업 관리",
        "cronjob": "작업 관리",
        // 브라우저
        "browser_navigate": "브라우저 열기",
        "browser_snapshot": "브라우저 화면 읽기",
        "browser_click": "브라우저 클릭",
        "browser_type": "브라우저 입력",
        "browser_press": "브라우저 키 입력",
        "browser_scroll": "브라우저 스크롤",
        "browser_back": "브라우저 뒤로 가기",
        "browser_console": "브라우저 콘솔",
        "browser_get_images": "브라우저 이미지 목록",
        "browser_vision": "브라우저 화면 분석",
        "browser_dialog": "브라우저 대화상자",
        "browser_cdp": "브라우저 제어",
        "browser_exec": "브라우저 제어",
        "browser_vault": "브라우저 보관함",
        "computer_use": "컴퓨터 조작",
        // 이미지·영상·음성
        "image_generate": "이미지 생성",
        "vision_analyze": "이미지 분석",
        "video_analyze": "영상 분석",
        "video_generate": "영상 생성",
        "text_to_speech": "음성 합성",
        // 위임·계획·질문
        "delegate_task": "작업 위임",
        "todo_list": "할 일 목록",
        "todo": "할 일 목록",
        "clarify": "질문",
        // Hermes 앱 그룹 대화(진행자 도구)
        "group_ask": "멤버에게 묻기",
        "group_plan": "계획 올리기",
        "group_finish": "마무리 보고",
        "group_propose": "그룹 제안",
        "session_search": "대화 기록 검색",
        // 메시지·연결
        "send_message": "메시지 보내기",
        "react_to_message": "반응 달기",
        "manage_connections": "연결 관리",
        "tool_search": "도구 검색",
        "tool_describe": "도구 설명",
        "tool_call": "도구 호출",
        // 칸반
        "kanban_list": "칸반 목록",
        "kanban_show": "칸반 카드 보기",
        "kanban_create": "칸반 카드 생성",
        "kanban_comment": "칸반 댓글",
        "kanban_complete": "칸반 완료",
        "kanban_block": "칸반 막힘 표시",
        "kanban_unblock": "칸반 막힘 해제",
        "kanban_link": "칸반 연결",
        "kanban_attach": "칸반 첨부",
        "kanban_attach_url": "칸반 첨부",
        "kanban_attachments": "칸반 첨부 목록",
        "kanban_heartbeat": "칸반 진행 알림",
        "kanban_request_review": "칸반 검토 요청",
        "kanban_request_changes": "칸반 수정 요청",
        "kanban_schedule": "칸반 일정",
    ]

    /// 표에 없는 같은 갈래 도구(새로 생긴 browser_*·kanban_* 등). 앞에서부터 본다.
    static let familyNames: [(prefix: String, name: String)] = [
        ("browser_", "브라우저"),
        ("kanban_", "칸반"),
        ("skill_", "스킬"),
        ("skills_", "스킬"),
    ]
}

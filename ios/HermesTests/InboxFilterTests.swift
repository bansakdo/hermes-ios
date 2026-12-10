import XCTest
import SwiftUI
@testable import Hermes

private func ts(_ minute: Int) -> String { String(format: "2026-11-24T09:%02d:00.000000+09:00", minute) }

private func openPrompt(_ id: String, state: String = "open") -> Prompt {
    Prompt(id: id, kind: "approval", chatId: "c_1", state: state, answer: state == "open" ? nil : "once",
           createdAt: ts(0), resolvedAt: state == "open" ? nil : ts(1),
           payload: PromptPayload(command: "systemctl restart hermes-gateway", description: "게이트웨이 재시작"))
}

private func item(_ id: String, kind: String, title: String = "제목", body: String = "본문", job: String? = nil,
                  read: Bool = false, minute: Int = 0, prompt: Prompt? = nil) -> InboxItem {
    InboxItem(id: id, kind: kind, title: title, body: body, sourceJob: job, chatId: nil, createdAt: ts(minute),
              readAt: read ? ts(minute) : nil, resolvedAt: nil, prompt: prompt)
}

private let analyst = "Hermes 오류 원인 분석"

private let nasReport = """
# 🔍 NAS NFS 마운트 감시 오류 분석

- **무엇이 실패했나**: media, files, docs, archive 공유 4개를 확인하지 못해 감시 작업이 종료 코드 1로 끝났습니다. 마운트는 살아 있습니다.
- **원인 추정 (확신도: 높음)**: NAS가 잠깐 응답하지 않았습니다.

## 해결 방법 제안
- **[위험도 낮음]** 감시 스크립트의 시간 제한을 `timeout 30`으로 늘립니다.
"""

private let haReport = """
# 🚨 Server backup daily check 실패 원인 분석

**요약**: 백업 서버 토큰이 만료돼 401로 실패했습니다. 다시 발급이 필요합니다.

## 상세
- 마지막 성공은 11/9 02:00입니다.
"""

/// 항목: 오류 분석 2(안 읽음 1), 작업 결과 2(안 읽음 1), 열린 승인 1(안 읽음), 닫힌 승인 1.
private let sample: [InboxItem] = [
    item("i_nas", kind: "incident", title: analyst, body: nasReport, job: "j_an", minute: 50),
    item("i_gw", kind: "approval", title: "승인 요청: systemctl restart hermes-gateway", body: "게이트웨이 재시작",
         minute: 40, prompt: openPrompt("p_open")),
    item("i_ha", kind: "incident", title: analyst, body: haReport, job: "j_an", read: true, minute: 30),
    item("i_sub", kind: "cron", title: "자막 정리", body: "11월 자막 파일 3개를 합쳤습니다. 싱크도 맞췄어요.", job: "j_sub", minute: 20),
    item("i_m8", kind: "cron", title: "M8 실서버 시험", body: "**상태**: 정상 종료", job: "j_m8", read: true, minute: 10),
    item("i_old", kind: "approval", title: "승인 요청: rm -rf /tmp/x", body: "임시 폴더 삭제", read: true, minute: 5,
         prompt: openPrompt("p_done", state: "answered")),
]

private func isOpen(_ item: InboxItem) -> Bool { item.prompt?.isOpen == true }

final class InboxFilterTests: XCTestCase {
    private func ids(_ chip: InboxChip, job: String? = nil, query: String = "") -> [String] {
        InboxFilter.apply(sample, chip: chip, job: job, query: query, isOpen: isOpen).map(\.id)
    }

    // MARK: 칩

    func testChipMembership() {
        XCTAssertEqual(ids(.all), sample.map(\.id))
        XCTAssertEqual(ids(.unread), ["i_nas", "i_gw", "i_sub"])
        XCTAssertEqual(ids(.needsAction), ["i_gw"], "답한 승인은 확인 필요가 아니다")
        XCTAssertEqual(ids(.incident), ["i_nas", "i_ha"])
        XCTAssertEqual(ids(.cron), ["i_sub", "i_m8"])
    }

    func testCountsFollowJobButNotSearch() {
        XCTAssertEqual(InboxFilter.counts(sample, job: nil, isOpen: isOpen),
                       [.all: 6, .unread: 3, .needsAction: 1, .incident: 2, .cron: 2])
        XCTAssertEqual(InboxFilter.counts(sample, job: "j_an", isOpen: isOpen),
                       [.all: 2, .unread: 1, .needsAction: 0, .incident: 2, .cron: 0])
        XCTAssertEqual(InboxFilter.counts([], job: nil, isOpen: isOpen)[.unread], 0)
    }

    func testChipJobAndSearchCombine() {
        XCTAssertEqual(ids(.all, job: "j_an"), ["i_nas", "i_ha"])
        XCTAssertEqual(ids(.unread, job: "j_an"), ["i_nas"])
        XCTAssertEqual(ids(.cron, job: "j_an"), [])
        XCTAssertEqual(ids(.incident, query: "NAS"), ["i_nas"])
        XCTAssertEqual(ids(.incident, job: "j_an", query: "토큰"), ["i_ha"])
        XCTAssertEqual(ids(.cron, query: "토큰"), [], "검색은 고른 칩 안에서만")
        XCTAssertEqual(ids(.unknownSafe, query: ""), sample.map(\.id))
    }

    // MARK: 검색

    func testSearchTitleAndBodyCaseInsensitive() {
        XCTAssertEqual(ids(.all, query: "nfs"), ["i_nas"])
        XCTAssertEqual(ids(.all, query: "m8"), ["i_m8"])
        XCTAssertEqual(ids(.all, query: "HERMES-GATEWAY"), ["i_gw"])
        XCTAssertEqual(ids(.all, query: "  "), sample.map(\.id), "공백만이면 거르지 않는다")
    }

    func testSearchKorean() {
        XCTAssertEqual(ids(.all, query: "마운트"), ["i_nas"])
        XCTAssertEqual(ids(.all, query: "오류 원인"), ["i_nas", "i_ha"])
        XCTAssertEqual(ids(.all, query: "자막"), ["i_sub"])
        // 자모로 나뉜(NFD) 검색어·본문도 같은 글자로 찾는다.
        XCTAssertEqual(ids(.all, query: "마운트".decomposedStringWithCanonicalMapping), ["i_nas"])
        let nfd = item("i_nfd", kind: "cron", body: "백업 완료".decomposedStringWithCanonicalMapping)
        XCTAssertTrue(InboxFilter.matches(nfd, query: "백업"))
        XCTAssertFalse(InboxFilter.matches(nfd, query: "복원"))
    }

    func testKoreanCompositionDetection() {
        XCTAssertTrue(InboxFilter.isComposing("ㅎ"))
        XCTAssertTrue(InboxFilter.isComposing("마운ㅌ"))
        XCTAssertTrue(InboxFilter.isComposing("마우ㅡ"))
        XCTAssertTrue(InboxFilter.isComposing("마운" + "\u{1110}"), "조합용 자모(초성)")
        XCTAssertFalse(InboxFilter.isComposing("마운트"))
        XCTAssertFalse(InboxFilter.isComposing("마운트".decomposedStringWithCanonicalMapping), "NFD로 나뉜 완성 글자는 조합 중이 아니다")
        XCTAssertFalse(InboxFilter.isComposing("NAS"))
        XCTAssertFalse(InboxFilter.isComposing(""))
        XCTAssertFalse(InboxFilter.isComposing("ㅎ 마운트"))
        XCTAssertEqual(InboxFilter.applyDelay(for: ""), .zero)
        XCTAssertEqual(InboxFilter.applyDelay(for: "  "), .zero)
        XCTAssertEqual(InboxFilter.applyDelay(for: "NAS"), .milliseconds(150))
        XCTAssertEqual(InboxFilter.applyDelay(for: "마운ㅌ"), .milliseconds(700))
    }

    func testSearchIgnoresMarkdownMarkers() {
        let bold = item("i_b", kind: "cron", body: "**무엇이** 실패했나")
        XCTAssertTrue(InboxFilter.matches(bold, query: "무엇이 실패"))
        XCTAssertTrue(InboxFilter.matches(bold, query: "**무엇이**"), "원문 그대로도 찾는다")
    }

    // MARK: 작업별

    func testJobOptionsNamesCountsAndOrder() {
        let names = ["j_an": analyst]
        let all = InboxFilter.jobOptions(sample, chip: .all, isOpen: isOpen) { names[$0] }
        XCTAssertEqual(all, [InboxJobOption(id: "j_an", name: analyst, count: 2),
                             InboxJobOption(id: "j_m8", name: "M8 실서버 시험", count: 1),
                             InboxJobOption(id: "j_sub", name: "자막 정리", count: 1)])
        let unread = InboxFilter.jobOptions(sample, chip: .unread, isOpen: isOpen) { names[$0] }
        XCTAssertEqual(unread, [InboxJobOption(id: "j_an", name: analyst, count: 1),
                                InboxJobOption(id: "j_sub", name: "자막 정리", count: 1)],
                       "개수는 고른 칩 안에서, 0개인 작업(M8)은 빼고, 순서는 전체 항목 수로 고정")
        XCTAssertEqual(InboxFilter.jobOptions(sample, chip: .needsAction, isOpen: isOpen) { names[$0] }, [],
                       "작업이 보낸 확인 필요 항목이 없으면 비어 있다")
    }

    func testJobOptionUnknownJobUsesLatestItemTitle() {
        let items = [item("a", kind: "cron", title: "옛 이름", job: "j", minute: 1),
                     item("b", kind: "cron", title: "새 이름", job: "j", minute: 9),
                     item("c", kind: "notice", title: "작업 없음")]
        XCTAssertEqual(InboxFilter.jobOptions(items, chip: .all, isOpen: isOpen) { _ in nil },
                       [InboxJobOption(id: "j", name: "새 이름", count: 2)])
    }

    // MARK: 빈 상태·개수 문구

    func testEmptyTexts() {
        XCTAssertEqual(InboxFilter.emptyText(chip: .unread, job: nil, query: "", totalItems: 0), "편지함 비어 있음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .unread, job: nil, query: "없는말", totalItems: 3), "검색 결과 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .unread, job: nil, query: " ", totalItems: 3), "안 읽은 항목 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .needsAction, job: nil, query: "", totalItems: 3), "확인 필요 항목 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .incident, job: "j", query: "", totalItems: 3), "오류 분석 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .cron, job: nil, query: "", totalItems: 3), "작업 결과 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .all, job: "j", query: "", totalItems: 3), "이 작업의 항목 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .all, job: nil, query: "", totalItems: 3), "항목 없음")
        XCTAssertEqual(InboxFilter.emptyText(chip: .all, job: "j", query: "없는말", totalItems: 3), "검색 결과 없음")
        for chip in InboxChip.allCases {
            XCTAssertFalse(chip.emptyText.hasSuffix("요"), "명사형 문구: \(chip.emptyText)")
        }
    }

    func testResultCountText() {
        XCTAssertEqual(InboxFilter.resultCountText(chip: .incident, count: 1), "오류 분석 중 1개")
        XCTAssertEqual(InboxFilter.resultCountText(chip: .all, count: 12), "전체 중 12개")
    }

    func testChipTitlesInOrder() {
        XCTAssertEqual(InboxChip.allCases.map(\.title), ["전체", "안 읽음", "확인 필요", "오류 분석", "작업 결과"])
    }
}

private extension InboxChip {
    /// 저장된 값이 모르는 값이면 화면은 `전체`로 읽는다(InboxView.chip과 같은 규칙).
    static var unknownSafe: InboxChip { InboxChip(rawValue: "removed-chip") ?? .all }
}

// MARK: 요약 줄

final class InboxSummaryTests: XCTestCase {
    func testIncidentHeadingAndFirstFinding() {
        XCTAssertEqual(InboxSummary.line(for: sample[0]),
                       "NAS NFS 마운트 감시 · media, files, docs, archive 공유 4개를 확인하지 못해 감시 작업이 종료 코드 1로 끝났습니다")
        XCTAssertEqual(InboxSummary.line(for: sample[2]),
                       "Server backup daily check · 백업 서버 토큰이 만료돼 401로 실패했습니다")
    }

    func testIncidentHeadingVariants() {
        func line(_ body: String) -> String { InboxSummary.line(for: item("x", kind: "incident", title: analyst, body: body)) }
        XCTAssertEqual(line("## 🔍 리포트 백업 — 오류 분석\n\n디스크 공간이 부족합니다."), "리포트 백업 · 디스크 공간이 부족합니다")
        XCTAssertEqual(line("# ⚠️ 게이트웨이 재시작 실패\n\n```\nexit 1\n```\n\n서비스가 떠 있지 않습니다."),
                       "게이트웨이 재시작 실패 · 서비스가 떠 있지 않습니다", "코드 블록은 건너뛴다")
        XCTAssertEqual(line("# 분석\n\n원인 불명."), "분석 · 원인 불명", "꼬리를 떼면 빈 제목이면 그대로")
        XCTAssertEqual(line("# Hermes 오류 원인 분석\n\n리포트 백업 작업이 디스크 공간 부족으로 실패했습니다."),
                       "리포트 백업 작업이 디스크 공간 부족으로 실패했습니다", "항목 제목과 같은 보고서 제목은 쓰지 않는다")
        XCTAssertEqual(line("디스크가 가득 찼습니다. 정리 필요."), "디스크가 가득 찼습니다", "제목이 없으면 첫 문장")
        XCTAssertEqual(line("# 🔍 NAS 감시 오류 분석"), "NAS 감시", "발견이 없으면 제목만")
        XCTAssertEqual(line("# 📈 v1.5 배포 오류 분석\n\n02:00 실행이 1.5초 만에 끝났습니다"), "v1.5 배포 · 02:00 실행이 1.5초 만에 끝났습니다")
    }

    func testSpecificTitleShowsOnlyFinding() {
        func line(_ title: String, _ body: String) -> String {
            InboxSummary.line(for: item("x", kind: "incident", title: title, body: body))
        }
        XCTAssertEqual(line("NAS NFS 마운트 감시 오류 분석", nasReport),
                       "media, files, docs, archive 공유 4개를 확인하지 못해 감시 작업이 종료 코드 1로 끝났습니다", "제목 반복 없음")
        XCTAssertEqual(line("Server backup daily check 실패 원인 분석", haReport), "백업 서버 토큰이 만료돼 401로 실패했습니다")
        XCTAssertEqual(line("nas 감시 오류 분석", "# 🔍 NAS  감시 오류 분석\n\n응답이 없습니다."), "응답이 없습니다", "대소문자·공백·이모지 무시")
        XCTAssertEqual(line("NAS 감시 외 1건 오류 분석", "# NAS 감시 오류 분석\n\n응답이 없습니다."), "응답이 없습니다", "외 N건은 첫 제목과 같게 본다")
        XCTAssertEqual(line("백업 오류 분석", "**🔍 [백업] 오류 분석**\n- 디스크가 부족합니다."), "디스크가 부족합니다", "굵은 제목 줄")
        XCTAssertEqual(line("백업 오류 분석", "# 다른 작업 오류 분석\n\n디스크가 부족합니다."), "다른 작업 · 디스크가 부족합니다", "제목이 다르면 지금까지처럼")
        XCTAssertEqual(line("NAS 감시 오류 분석", "# NAS 감시 오류 분석"), "NAS 감시 오류 분석", "발견이 없으면 본문 미리보기")
    }

    func testFindingSkipsSubHeadings() {
        func line(_ body: String, kind: String = "incident") -> String {
            InboxSummary.line(for: item("x", kind: kind, title: analyst, body: body))
        }
        XCTAssertEqual(line("# T\n\n## 요약\n본문입니다."), "T · 본문입니다")
        XCTAssertEqual(line("# 🔍 NAS 감시 오류 분석\n\n## 요약\n\n- **원인**: 응답 없음. 다음"), "NAS 감시 · 응답 없음")
        XCTAssertEqual(line("# 🔍 NAS 감시 오류 분석\n\n## 요약\n### 상세"), "NAS 감시", "소제목만 있으면 제목만")
        XCTAssertEqual(InboxSummary.line(for: item("c", kind: "cron", title: "백업", body: "## 결과\n정상 종료. 3건")), "백업 · 정상 종료")
    }

    func testLongHeadingIsCapped() {
        let body = "# 🔍 NAS 업데이트 패키지 센터의 자동 업데이트 일정 감시 작업 오류 분석\n\n디스크가 가득 찼습니다."
        let line = InboxSummary.line(for: item("x", kind: "incident", title: analyst, body: body))
        let subject = line.components(separatedBy: InboxSummary.separator)[0]
        XCTAssertTrue(subject.hasSuffix("…"), subject)
        XCTAssertLessThanOrEqual(subject.count, InboxSummary.subjectLimit)
        XCTAssertTrue(line.hasSuffix(" · 디스크가 가득 찼습니다"), line)
        XCTAssertEqual(InboxSummary.line(for: sample[2]).components(separatedBy: InboxSummary.separator)[0],
                       "Server backup daily check", "25자는 그대로")
    }

    func testSummaryCacheKeysOnJobNameAndBody() {
        var cron = item("cache-1", kind: "cron", title: "백업", body: "첫 결과.")
        XCTAssertEqual(InboxSummary.line(for: cron), "백업 · 첫 결과")
        XCTAssertEqual(InboxSummary.line(for: cron), "백업 · 첫 결과")
        XCTAssertEqual(InboxSummary.line(for: cron, jobName: "야간 백업"), "야간 백업 · 첫 결과")
        cron.body = "둘째 결과."
        XCTAssertEqual(InboxSummary.line(for: cron), "백업 · 둘째 결과", "본문이 바뀌면 다시 만든다")
    }

    func testRawOnlyMatchShowsVisibleSnippet() {
        let link = item("l", kind: "cron", title: "문서", body: "가이드는 [문서](https://example.com/nas-guide)에 있습니다.")
        XCTAssertTrue(InboxFilter.matches(link, query: "nas-guide"))
        let line = InboxSummary.searchLine(for: link, query: "NAS-GUIDE")
        XCTAssertTrue(line.localizedCaseInsensitiveContains("nas-guide"), line)
        let long = item("g", kind: "cron", title: "로그", body: String(repeating: "정상 기록 ", count: 400) + "희귀단어 발견")
        XCTAssertTrue(InboxFilter.matches(long, query: "희귀단어"), "앞 2000자 뒤도 찾는다")
        let snippet = InboxSummary.searchLine(for: long, query: "희귀단어")
        XCTAssertTrue(snippet.hasPrefix("…") && snippet.contains("희귀단어"), snippet)
        XCTAssertLessThanOrEqual(snippet.count, 121)
        func marked(_ a: AttributedString) -> [String] {
            a.runs.compactMap { $0.foregroundColor != nil ? String(a[$0.range].characters) : nil }
        }
        XCTAssertEqual(marked(InboxSummary.highlighted(snippet, query: "희귀단어")), ["희귀단어"])
    }

    func testCronUsesJobNameAndFirstSentence() {
        XCTAssertEqual(InboxSummary.line(for: sample[3], jobName: "11월 자막 정리"), "11월 자막 정리 · 11월 자막 파일 3개를 합쳤습니다")
        XCTAssertEqual(InboxSummary.line(for: sample[3]), "자막 정리 · 11월 자막 파일 3개를 합쳤습니다", "모르는 작업은 항목 제목")
        XCTAssertEqual(InboxSummary.line(for: sample[4]), "M8 실서버 시험 · 정상 종료", "이름표(상태:) 뒤만")
        XCTAssertEqual(InboxSummary.line(for: item("c", kind: "cron", title: "아침 뉴스", body: "")), "아침 뉴스")
        XCTAssertEqual(InboxSummary.line(for: item("c", kind: "cron", title: "백업", body: "02:00 백업 완료")), "백업 · 02:00 백업 완료")
    }

    func testPromptAndNoticeKeepPlainPreview() {
        XCTAssertEqual(InboxSummary.line(for: sample[1]), "게이트웨이 재시작")
        XCTAssertEqual(InboxSummary.line(for: item("n", kind: "notice", body: "**경고**: 연결 끊김")), "경고: 연결 끊김")
    }

    func testFirstSentence() {
        XCTAssertEqual(InboxSummary.firstSentence("끝났습니다. 다음"), "끝났습니다")
        XCTAssertEqual(InboxSummary.firstSentence("정말요? 네"), "정말요?")
        XCTAssertEqual(InboxSummary.firstSentence("v1.5 배포"), "v1.5 배포")
        XCTAssertEqual(InboxSummary.firstSentence("마침표 없음"), "마침표 없음")
    }

    func testSearchLineShowsBodySnippetWhenSummaryMisses() {
        let nas = sample[0]
        XCTAssertEqual(InboxSummary.searchLine(for: nas, query: ""), InboxSummary.line(for: nas))
        XCTAssertEqual(InboxSummary.searchLine(for: nas, query: "NFS"), InboxSummary.line(for: nas), "요약에 있으면 요약")
        let snippet = InboxSummary.searchLine(for: nas, query: "timeout 30")
        XCTAssertTrue(snippet.hasPrefix("…"), snippet)
        XCTAssertTrue(snippet.contains("timeout 30"), snippet)
        XCTAssertLessThan(snippet.distance(from: snippet.startIndex, to: snippet.range(of: "timeout 30")!.lowerBound), 16)
    }

    func testHighlightAccentRuns() {
        func marked(_ a: AttributedString) -> [String] {
            a.runs.compactMap { $0.foregroundColor != nil ? String(a[$0.range].characters) : nil }
        }
        let a = InboxSummary.highlighted("NAS NFS 마운트 · nas 공유", query: "nas")
        XCTAssertEqual(marked(a), ["NAS", "nas"])
        XCTAssertEqual(String(a.characters), "NAS NFS 마운트 · nas 공유")
        XCTAssertEqual(marked(InboxSummary.highlighted("공유 4개 읽기 시간 초과", query: "시간 초과")), ["시간 초과"])
        XCTAssertTrue(marked(InboxSummary.highlighted("abc", query: " ")).isEmpty)
    }
}

// MARK: 칩 기억·스토어 열림 상태

@MainActor
final class InboxFilterStateTests: XCTestCase {
    /// 칩은 앱이 켜져 있는 동안만 기억한다: 다시 켜면(새 AppSettings) `전체`로 시작한다(사용자 요청 2026-11-25).
    func testSelectedChipResetsOnRelaunch() {
        let suite = "inbox-chip-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let s = AppSettings(defaults: defaults)
        XCTAssertEqual(s.inboxChip, InboxChip.all.rawValue)
        s.inboxChip = InboxChip.incident.rawValue
        XCTAssertEqual(s.inboxChip, "incident")
        XCTAssertEqual(AppSettings(defaults: defaults).inboxChip, InboxChip.all.rawValue)
    }

    /// 예전 빌드가 저장해 둔 칩이 있어도 `전체`로 시작하고, 남은 값은 지운다.
    func testStoredChipFromOlderBuildIsIgnoredAndCleared() {
        let suite = "inbox-chip-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("incident", forKey: "inbox.chip")
        XCTAssertEqual(AppSettings(defaults: defaults).inboxChip, InboxChip.all.rawValue)
        XCTAssertNil(defaults.string(forKey: "inbox.chip"))
    }

    func testSearchMemoMatchesApplyAndReusesResults() {
        let memo = InboxSearchMemo()
        for chip in InboxChip.allCases {
            for q in ["", "NAS", "오류 원인", "토큰", "없는말"] {
                XCTAssertEqual(memo.apply(sample, chip: chip, job: nil, query: q, isOpen: isOpen).map(\.id),
                               InboxFilter.apply(sample, chip: chip, job: nil, query: q, isOpen: isOpen).map(\.id), "\(chip) \(q)")
            }
        }
        let before = memo.computeCount
        _ = memo.apply(sample, chip: .incident, job: "j_an", query: "토큰", isOpen: isOpen)
        _ = memo.apply(sample, chip: .all, job: nil, query: "토큰", isOpen: isOpen)
        _ = memo.apply(sample, chip: .unread, job: nil, query: " 토큰 ", isOpen: isOpen)
        XCTAssertEqual(memo.computeCount, before + 1, "같은 검색어·항목이면 본문 검색은 한 번")
        var changed = sample
        changed[3].body = "토큰 갱신 완료"
        XCTAssertEqual(memo.apply(changed, chip: .all, job: nil, query: "토큰", isOpen: isOpen).map(\.id), ["i_ha", "i_sub"])
        XCTAssertEqual(memo.computeCount, before + 2, "항목이 바뀌면 다시 찾는다")
    }

    func testNeedsActionFollowsResolvedPrompt() async {
        let api = FakeAPI()
        api.inboxItems = sample
        let store = InboxStore(api: api)
        await store.refresh()
        XCTAssertEqual(InboxFilter.counts(store.items, job: nil, isOpen: store.isOpen)[.needsAction], 1)
        store.apply(.promptResolved(openPrompt("p_open", state: "answered")))
        XCTAssertEqual(InboxFilter.counts(store.items, job: nil, isOpen: store.isOpen)[.needsAction], 0)
        XCTAssertEqual(InboxFilter.apply(store.items, chip: .needsAction, job: nil, query: "", isOpen: store.isOpen), [])
    }
}

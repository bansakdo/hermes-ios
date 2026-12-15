import XCTest
@testable import Hermes

final class ComposerToolbarTests: XCTestCase {
    private func buttons(_ content: Bool, rec: Bool = false, answering: Bool = false, profile: Bool = true,
                         voiceCall: Bool = false) -> [ComposerButton] {
        ComposerTrailing.buttons(hasContent: content, isRecording: rec, answering: answering,
                                 profileAvailable: profile, voiceCall: voiceCall)
    }

    /// 음성 통화 꺼짐: 빈 입력창은 마이크 하나, 글이 있으면 마이크와 보내기가 나란히.
    func testButtonsWithVoiceCallOff() {
        XCTAssertEqual(buttons(false), [.mic])
        XCTAssertEqual(buttons(true), [.mic, .send], "글이 있어도 마이크가 남아 받아쓰기를 다시 켤 수 있다")
        XCTAssertEqual(buttons(false, rec: true), [.recording])
        XCTAssertEqual(buttons(true, rec: true), [.recording, .send], "받아쓰기 중에도 보내기가 옆에 남는다")
        XCTAssertEqual(buttons(false, answering: true), [.mic, .stop(prominent: true)], "답변 중 빈 입력창: 멈추기가 보내기 자리")
        XCTAssertEqual(buttons(true, answering: true), [.stop(prominent: false), .mic, .send])
        XCTAssertEqual(buttons(false, rec: true, answering: true), [.recording, .stop(prominent: true)])
        XCTAssertEqual(buttons(true, rec: true, answering: true), [.stop(prominent: false), .recording, .send])
    }

    /// 버튼 상태 표: 입력창(빈칸·글·첨부·공백만) × 답변 중 × 프로필 사용 가능 × 깃발. 통화는 빈 입력창·답변 아님·프로필 사용 가능·깃발 켬일 때만.
    func testCallButtonStateTable() {
        struct Row { let name: String; let draft: String; let attachments: Int; var preparing = 0; let answering: Bool; let profile: Bool; let flag: Bool; let expected: [ComposerButton] }
        let rows: [Row] = [
            Row(name: "빈칸", draft: "", attachments: 0, answering: false, profile: true, flag: true, expected: [.mic, .voiceCall]),
            Row(name: "공백만", draft: "  \n", attachments: 0, answering: false, profile: true, flag: true, expected: [.mic, .voiceCall]),
            Row(name: "글", draft: "안녕", attachments: 0, answering: false, profile: true, flag: true, expected: [.mic, .send]),
            Row(name: "첨부", draft: "", attachments: 1, answering: false, profile: true, flag: true, expected: [.mic, .send]),
            // 고른 사진이 아직 준비 중(첨부 0개): 통화가 나오지 않고 보내기(꺼짐) 자리다.
            Row(name: "첨부 준비 중", draft: "", attachments: 0, preparing: 1, answering: false, profile: true, flag: true, expected: [.mic, .send]),
            Row(name: "답변 중 첨부 준비 중", draft: "", attachments: 0, preparing: 2, answering: true, profile: true, flag: true,
                expected: [.stop(prominent: false), .mic, .send]),
            Row(name: "답변 중 빈칸", draft: "", attachments: 0, answering: true, profile: true, flag: true, expected: [.mic, .stop(prominent: true)]),
            Row(name: "답변 중 글", draft: "더", attachments: 0, answering: true, profile: true, flag: true, expected: [.stop(prominent: false), .mic, .send]),
            Row(name: "답변 중 첨부", draft: "", attachments: 2, answering: true, profile: true, flag: true, expected: [.stop(prominent: false), .mic, .send]),
            Row(name: "프로필 못 씀", draft: "", attachments: 0, answering: false, profile: false, flag: true, expected: [.mic]),
            Row(name: "프로필 못 씀 글", draft: "안녕", attachments: 0, answering: false, profile: false, flag: true, expected: [.mic, .send]),
            Row(name: "깃발 끔", draft: "", attachments: 0, answering: false, profile: true, flag: false, expected: [.mic]),
            Row(name: "깃발 끔 첨부", draft: "", attachments: 1, answering: false, profile: true, flag: false, expected: [.mic, .send]),
            Row(name: "깃발 끔 답변 중", draft: "", attachments: 0, answering: true, profile: true, flag: false, expected: [.mic, .stop(prominent: true)]),
        ]
        for r in rows {
            let content = ComposerTrailing.hasContent(draft: r.draft, attachmentCount: r.attachments, preparingCount: r.preparing)
            XCTAssertEqual(buttons(content, answering: r.answering, profile: r.profile, voiceCall: r.flag), r.expected, r.name)
        }
        XCTAssertEqual(buttons(false, rec: true, voiceCall: true), [.recording], "녹음 중에는 파형 두 개가 나란히 서지 않는다")
        XCTAssertEqual(buttons(true, rec: true, voiceCall: true), [.recording, .send])
        // 보내기 가능 여부(canSend)는 준비된 첨부만 센다.
        XCTAssertFalse(ComposerTrailing.hasContent(draft: "", attachmentCount: 0))
        XCTAssertTrue(ComposerTrailing.hasContent(draft: "", attachmentCount: 0, preparingCount: 1))
    }

    /// 받아쓰기 원(마이크 또는 파형)은 어떤 상태에서도 빠지지 않고, 보내기는 글이 있을 때만, 통화는 비었을 때만 있다.
    func testDictationAlwaysPresentAndSendOnlyWithText() {
        for content in [false, true] {
            for rec in [false, true] {
                for answering in [false, true] {
                    for profile in [false, true] {
                        for voiceCall in [false, true] {
                            let b = buttons(content, rec: rec, answering: answering, profile: profile, voiceCall: voiceCall)
                            XCTAssertEqual(b.filter { $0 == .mic || $0 == .recording }, [rec ? .recording : .mic])
                            XCTAssertEqual(b.contains(.send), content)
                            XCTAssertEqual(b.last == .send, content, "보내기는 맨 오른쪽")
                            XCTAssertEqual(b.contains(.voiceCall), !content && !answering && !rec && profile && voiceCall)
                            XCTAssertEqual(Set(b).count, b.count)
                        }
                    }
                }
            }
        }
    }

    /// M14부터 깃발은 모든 빌드에서 켜져 있다(기본 인자도 깃발을 따른다).
    func testVoiceCallFlagIsOn() {
        XCTAssertTrue(FeatureFlags.voiceCall)
        XCTAssertEqual(ComposerTrailing.buttons(hasContent: false, isRecording: false, answering: false), [.mic, .voiceCall])
    }

    /// 통화 아이콘: 높낮이가 다른 막대 6개.
    func testCallWaveIconHasSixIrregularBars() {
        XCTAssertEqual(CallWaveShape.heights.count, 6)
        XCTAssertEqual(Set(CallWaveShape.heights).count, 6, "막대 높이가 모두 다르다")
        XCTAssertNotEqual(CallWaveShape.heights, CallWaveShape.heights.reversed(), "좌우 대칭이 아니다")
    }

    /// 아래 줄: 칩과 원들이 본래 너비로 들어갈 때만 한 줄, 아니면 원들을 아랫줄로(칩을 자르지 않는다).
    func testBarWrapsInsteadOfTruncatingChip() {
        XCTAssertTrue(ComposerBarLayout.fitsOneRow(leading: 200, trailing: 88, width: 300))
        XCTAssertTrue(ComposerBarLayout.fitsOneRow(leading: 204, trailing: 88, width: 300), "사이 8pt까지")
        XCTAssertFalse(ComposerBarLayout.fitsOneRow(leading: 205, trailing: 88, width: 300))
        XCTAssertFalse(ComposerBarLayout.fitsOneRow(leading: 200, trailing: 132, width: 300), "답변 중 원 3개")
    }

    /// 줄어드는 왼쪽 묶음(모델 칩): 남는 너비로 줄여도 한 줄 높이면 한 줄, 넘치거나 줄이 늘면 원들을 아랫줄로.
    func testBarCompressesModelChipBeforeWrapping() {
        let lead = CGSize(width: 260, height: 44)
        XCTAssertEqual(ComposerBarLayout.arrangement(leading: CGSize(width: 200, height: 44), squeezed: nil, trailing: 88, width: 300),
                       .oneRow(leadingWidth: 200), "본래 너비로 들어가면 그대로")
        XCTAssertEqual(ComposerBarLayout.arrangement(leading: lead, squeezed: nil, trailing: 88, width: 300), .twoRows,
                       "줄어들지 않는 칩(프로필)은 자르지 않고 내린다")
        XCTAssertEqual(ComposerBarLayout.arrangement(leading: lead, squeezed: CGSize(width: 204, height: 44), trailing: 88, width: 300),
                       .oneRow(leadingWidth: 204), "모델 이름을 줄여 들어가면 한 줄")
        XCTAssertEqual(ComposerBarLayout.arrangement(leading: lead, squeezed: CGSize(width: 230, height: 44), trailing: 88, width: 300),
                       .twoRows, "모델 이름 최소 너비로도 넘치면(큰 글씨) 아랫줄")
        XCTAssertEqual(ComposerBarLayout.arrangement(leading: lead, squeezed: CGSize(width: 200, height: 70), trailing: 88, width: 300),
                       .twoRows, "줄여서 두 줄이 되면 아랫줄")
    }

    /// 새 대화의 모델 칩(따로 놓는 칩): 한 줄 → 프로필 칩 옆 → 원들 왼쪽 순으로 본래 너비가 들어가는 자리,
    /// 둘 다 모자라면 더 넓은 줄의 너비로 줄인다. 왼쪽 묶음(`+`·프로필 칩)은 자르지 않는다.
    func testNewChatModelChipTakesWidestRow() {
        // 너비 350, `+`·프로필 칩 150, 원 둘 88: 윗줄 칩 자리 196, 아랫줄 칩 자리 254.
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 100, minimumChip: 150, trailing: 88, width: 350),
                       .oneRow(chipWidth: 100), "모두 들어가면 한 줄")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 196, minimumChip: 150, trailing: 88, width: 350),
                       .chipOnTop(chipWidth: 196), "프로필 칩 옆에 다 들어가면 윗줄")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 240, minimumChip: 150, trailing: 88, width: 350),
                       .chipBelow(chipWidth: 240), "윗줄에서 잘릴 이름은 원들 왼쪽(아랫줄)에서 다 보인다")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 400, minimumChip: 150, trailing: 88, width: 350),
                       .chipBelow(chipWidth: 254), "둘 다 모자라면 더 넓은 줄에서 줄인다")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 400, minimumChip: 150, trailing: 220, width: 350),
                       .chipOnTop(chipWidth: 196), "원이 많아 아랫줄이 좁으면 윗줄")
        // 넓은 화면(iPad)에서는 긴 이름도 한 줄에 그대로.
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 150, chip: 330, minimumChip: 150, trailing: 88, width: 700),
                       .oneRow(chipWidth: 330))
    }

    /// 두 줄 어디에도 칩의 최소 너비(가장 줄인 너비)가 남지 않으면(좁은 화면·큰 글씨) 칩을 혼자 한 줄에 둔다:
    /// 아랫줄에 두면 원들(받아쓰기·보내기)을 덮는다.
    func testNewChatModelChipGetsOwnRowWhenNoRowFitsItsMinimum() {
        // 너비 320, 왼쪽 묶음 200, 원 둘 120(큰 글씨): 윗줄 116, 아랫줄 192. 칩 최소 210.
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 200, chip: 400, minimumChip: 210, trailing: 120, width: 320),
                       .chipAlone(chipWidth: 320), "어느 줄에도 최소 너비가 없으면 혼자 한 줄(줄 너비까지)")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 200, chip: 250, minimumChip: 210, trailing: 120, width: 320),
                       .chipAlone(chipWidth: 250), "혼자 한 줄에서는 본래 너비")
        XCTAssertEqual(ComposerBarLayout.chipArrangement(leading: 200, chip: 400, minimumChip: 190, trailing: 120, width: 320),
                       .chipBelow(chipWidth: 192), "최소 너비가 남는 줄이 있으면 그 줄에서 줄인다")
    }

    // MARK: - 모델 칩 한 줄

    /// 칩은 `모델`과 줄지 않는 ` · 강도`로 나뉜다. VoiceOver는 줄이지 않은 전체를 읽는다.
    func testModelChipParts() {
        let long = ModelChip.parts(settings: ChatSettings(model: ModelRef(provider: "codex", id: "claude-opus-5-5-thinking-preview"), reasoning: "high"),
                                   catalog: nil)
        XCTAssertEqual(long, ModelChip.Parts(model: "claude-opus-5-5-thinking-preview", effort: "high"))
        XCTAssertEqual(long.suffix, " · high")
        XCTAssertEqual(long.text, "claude-opus-5-5-thinking-preview · high")
        let plain = ModelChip.parts(settings: ChatSettings(model: ModelRef(provider: "local", id: "qwen3.6"), reasoning: nil), catalog: testCatalog)
        XCTAssertEqual(plain, ModelChip.Parts(model: "qwen3.6", effort: nil), "추론 강도를 지원하지 않는 모델은 이름만")
        XCTAssertEqual(plain.suffix, "")
        XCTAssertEqual(ModelChip.parts(settings: nil, catalog: testCatalog).text, ModelChip.text(settings: nil, catalog: testCatalog))
    }

    /// 너비가 모자라면 모델 이름만 줄고(가운데가 `…`), 강도 쪽은 늘 제 너비다. 모델 이름은 최소 너비 아래로 줄지 않는다.
    func testModelChipTruncatesOnlyModelName() {
        let min = ModelChip.minimumModelWidth(lineHeight: 18)
        XCTAssertEqual(min, 63)
        // 넉넉하면 그대로.
        XCTAssertTrue(ModelChip.widths(model: 90, fixed: 70, available: 200, minimumModel: min) == (90, 70))
        XCTAssertTrue(ModelChip.widths(model: 90, fixed: 70, available: nil, minimumModel: min) == (90, 70), "너비 제안 없음: 본래 너비")
        XCTAssertTrue(ModelChip.widths(model: 90, fixed: 70, available: .infinity, minimumModel: min) == (90, 70))
        // 모자라면 모델 이름만 준다.
        XCTAssertTrue(ModelChip.widths(model: 240, fixed: 70, available: 200, minimumModel: min) == (130, 70))
        // 아주 좁아도 강도는 그대로, 모델 이름은 최소 너비에서 멈춘다(칩이 넘친다 → 아래 줄 배치가 원들을 내린다).
        XCTAssertTrue(ModelChip.widths(model: 240, fixed: 70, available: 100, minimumModel: min) == (63, 70))
        XCTAssertTrue(ModelChip.widths(model: 240, fixed: 70, available: 0, minimumModel: min) == (63, 70))
        // 원래 짧은 이름은 최소 너비까지 늘리지 않는다.
        XCTAssertTrue(ModelChip.widths(model: 40, fixed: 70, available: 60, minimumModel: min) == (40, 70))
    }

    func testRowAccessibilityText() {
        XCTAssertEqual(AccessibilityText.row(title: "제목", subtitle: "아래"), "제목, 아래")
        XCTAssertEqual(AccessibilityText.row(title: "제목", subtitle: ""), "제목")
        XCTAssertEqual(AccessibilityText.row(title: "제목", subtitle: nil), "제목")
    }
}

final class ComposerGrowthTests: XCTestCase {
    func testCapIsSixtyPercentOfAvailable() {
        XCTAssertEqual(ComposerGrowth.maxTextHeight(available: 500), 300, accuracy: 0.01)
    }
    func testKeyboardOrSafeInsetShrinksCap() {
        XCTAssertEqual(ComposerGrowth.maxTextHeight(available: 800, keyboardInset: 300), 300, accuracy: 0.01)
        XCTAssertEqual(ComposerGrowth.maxTextHeight(available: 800, keyboardInset: 0, safeBottomInset: 34), 459.6, accuracy: 0.01)
    }
    func testNeverNegative() {
        XCTAssertEqual(ComposerGrowth.maxTextHeight(available: 100, keyboardInset: 400), 0)
    }
    func testLinesNotBelowOldSix() {
        XCTAssertEqual(ComposerGrowth.maxLines(maxTextHeight: 40, lineHeight: 22), 6)
        XCTAssertEqual(ComposerGrowth.maxLines(maxTextHeight: 300, lineHeight: 20), 15)
        XCTAssertEqual(ComposerGrowth.maxLines(maxTextHeight: 300, lineHeight: 0), 6)
    }

    /// 외부 키보드: Enter는 보내기, Shift+Enter는 줄바꿈(사용자 요청 2026-11-25). 보낼 게 없으면 Enter는 아무것도 안 한다.
    func testHardwareReturnKey() {
        XCTAssertEqual(ComposerReturnKey.action(shift: false, canSend: true), .send)
        XCTAssertEqual(ComposerReturnKey.action(shift: true, canSend: true), .newline)
        XCTAssertEqual(ComposerReturnKey.action(shift: true, canSend: false), .newline)
        XCTAssertEqual(ComposerReturnKey.action(shift: false, canSend: false), .ignore)
    }
}


import XCTest
import UIKit
@testable import Hermes

// M13 Task 5: 프로필 상세의 앱 대화 토글·설명 자동 생성·아이콘 편집.

private func m13Summary(name: String = "work-dev", isDefault: Bool = false, standalone: Bool = false,
                        parked: Bool = false, desc: String = "업무 자료", icon: ProfileIcon? = ProfileIcon(),
                        appChat: ProfileAppChat? = ProfileAppChat(enabled: false, autoRoute: false),
                        descriptionAuto: Bool? = false) -> ProfileSummary {
    var s = ProfileSummary(name: name, displayName: "업무 개발", description: desc, isDefault: isDefault, model: "gpt-6.2-sol",
                           provider: "openai-codex", standalone: standalone, parked: parked, served: !parked && !standalone,
                           skillCount: 1, cronCount: 0, alias: nil)
    s.icon = icon
    s.appChat = appChat
    s.descriptionAuto = descriptionAuto
    return s
}

@MainActor
final class ProfileDetailM13Tests: XCTestCase {
    private func makeEditor(_ api: FakeAPI, summary: ProfileSummary = m13Summary(),
                            recheck: Duration = .seconds(60)) async -> ProfileEditor {
        api.profileDetails[summary.name] = ProfileDetail(summary: summary, etag: "e1")
        let editor = ProfileEditor(api: api, name: summary.name, busyRecheck: recheck)
        await editor.load()
        return editor
    }

    // MARK: 앱 대화

    func testEnableAppChatSendsBothFlagsAndAdoptsDetail() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        await editor.setAppChat(enabled: true, autoRoute: true)
        XCTAssertEqual(api.appChatCalls.count, 1)
        XCTAssertEqual(api.appChatCalls.first?.enabled, true)
        XCTAssertEqual(api.appChatCalls.first?.autoRoute, true)
        XCTAssertEqual(editor.detail?.summary.appChat, ProfileAppChat(enabled: true, autoRoute: true))
        XCTAssertEqual(editor.appChat, ProfileAppChat(enabled: true, autoRoute: true))
        XCTAssertFalse(editor.appChatSaving)
        XCTAssertEqual(editor.notice?.text, "저장됨")
        XCTAssertFalse(editor.restartPending)
    }

    func testDisableAppChatDoesNotSendAutoRoute() async {
        let api = FakeAPI()
        let editor = await makeEditor(api, summary: m13Summary(appChat: ProfileAppChat(enabled: true, autoRoute: true)))
        await editor.setAppChat(enabled: false, autoRoute: true)
        XCTAssertEqual(api.appChatCalls.first?.enabled, false)
        XCTAssertNil(api.appChatCalls.first?.autoRoute, "끌 때는 auto_route를 보내지 않는다(서버가 함께 끈다)")
        XCTAssertEqual(editor.appChat, ProfileAppChat(enabled: false, autoRoute: false))
    }

    func testRestartRequiredShowsRestartCopyAndKeepsIt() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        var d = api.profileDetails["work-dev"]!
        d.summary.appChat = ProfileAppChat(enabled: true, autoRoute: false)
        api.appChatResult = ProfileAppChatResult(detail: d, restartRequired: true)
        await editor.setAppChat(enabled: true, autoRoute: false)
        XCTAssertTrue(editor.restartPending)
        XCTAssertEqual(editor.notice?.text, "저장됨 · 게이트웨이 재시작 후 적용")
        XCTAssertEqual(ProfileEditor.restartText, "게이트웨이 재시작 후 적용")
        // 이어서 재시작이 필요 없는 저장을 해도 안내는 남는다(앞 변경은 여전히 재시작해야 적용).
        api.appChatResult = ProfileAppChatResult(detail: d, restartRequired: false)
        await editor.setAppChat(enabled: true, autoRoute: true)
        XCTAssertTrue(editor.restartPending)
    }

    func testAppChatFailureNamesTheReasonAndRevertsToggle() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.appChatError = .badRequest("parked profile")
        await editor.setAppChat(enabled: true, autoRoute: false)
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 꺼진 프로필")
        XCTAssertEqual(editor.appChat, ProfileAppChat(enabled: false, autoRoute: false), "실패하면 서버 값으로 돌아간다")
        api.appChatError = .profileConflict("app plugin disabled")
        await editor.setAppChat(enabled: true, autoRoute: false)
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 앱 플러그인 꺼짐")
        XCTAssertEqual(ProfileEditor.appChatReason(APIError.badRequest("standalone profile")), "별도 게이트웨이")
        XCTAssertEqual(ProfileEditor.appChatReason(APIError.profileConflict("app plugin not installed")), "앱 플러그인 없음")
        XCTAssertEqual(ProfileEditor.appChatReason(APIError.unreachable), "서버 연결 확인 필요")
    }

    // MARK: 설명 자동 생성

    func testDescribeAdoptsGeneratedDescription() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        await editor.describe()
        XCTAssertEqual(api.describeCalls.first?.overwrite, false)
        XCTAssertEqual(editor.detail?.summary.description, "자동 생성 설명")
        XCTAssertEqual(editor.detail?.summary.descriptionAuto, true)
        XCTAssertEqual(editor.notice?.text, "설명 생성됨")
        XCTAssertFalse(editor.describeInProgress)
    }

    func testDescribeShowsProgressWhileRunning() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let gate = AsyncGate()
        api.describeGate = { await gate.wait() }
        let task = Task { await editor.describe() }
        while api.describeCalls.isEmpty { await Task.yield() }
        XCTAssertTrue(editor.describing)
        XCTAssertTrue(editor.describeInProgress)
        // 진행 중에는 다시 보내지 않는다.
        await editor.describe()
        XCTAssertEqual(api.describeCalls.count, 1)
        await gate.open()
        await task.value
        XCTAssertFalse(editor.describeInProgress)
    }

    func testUserDescriptionAsksThenOverwrites() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.describeErrors = [.profileConflict("user description")]
        await editor.describe()
        XCTAssertTrue(editor.overwritePrompt)
        XCTAssertEqual(editor.detail?.summary.description, "업무 자료", "확인 전에는 그대로")
        XCTAssertNil(editor.notice)
        editor.overwritePrompt = false
        await editor.describe(overwrite: true)
        XCTAssertEqual(api.describeCalls.map(\.overwrite), [false, true])
        XCTAssertEqual(editor.detail?.summary.description, "자동 생성 설명")
    }

    func testDescribeRunningShowsBusyThenRechecks() async throws {
        let api = FakeAPI()
        let editor = await makeEditor(api, recheck: .milliseconds(50))
        api.describeErrors = [.profileConflict("describe running")]
        await editor.describe()
        XCTAssertTrue(editor.describeBusy)
        XCTAssertTrue(editor.describeInProgress)
        // 그사이 다른 쪽 생성이 끝나 설명이 바뀌었다: 다시 받기에서 반영되고 표시가 풀린다.
        api.profileDetails["work-dev"]?.summary.description = "늦게 생성된 설명"
        try await waitUntil { !editor.describeBusy }
        XCTAssertEqual(editor.detail?.summary.description, "늦게 생성된 설명")
    }

    func testDescribeTimeoutShowsNoticeAndRefreshesTwice() async throws {
        let api = FakeAPI()
        let editor = await makeEditor(api, recheck: .milliseconds(50))
        api.describeErrors = [.server(504)]
        api.profileDetails["work-dev"]?.summary.description = "시간 초과 직후 상세"
        await editor.describe()
        XCTAssertEqual(editor.notice?.text, "설명 생성 시간 초과")
        XCTAssertEqual(editor.detail?.summary.description, "시간 초과 직후 상세", "바로 상세를 다시 받는다")
        api.profileDetails["work-dev"]?.summary.description = "늦게 들어온 설명"
        try await waitUntil { editor.detail?.summary.description == "늦게 들어온 설명" }
    }

    func testDescribeFailureCopy() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.describeErrors = [.server(502)]
        await editor.describe()
        XCTAssertEqual(editor.notice?.text, "설명 생성 실패")
        api.describeErrors = [.unreachable]
        await editor.describe()
        XCTAssertEqual(editor.notice?.text, "설명 생성 실패 · 서버 연결 확인 필요")
        XCTAssertFalse(editor.notice?.isSuccess ?? true)
    }

    func testMetaSaveDuringDescribeKeepsInputRetryable() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.profileEditError = .profileConflict("describe running")
        let ok = await editor.saveMeta(displayName: "업무 개발", description: "내가 쓴 설명")
        XCTAssertFalse(ok, "화면이 닫히지 않아 입력이 남는다")
        XCTAssertEqual(editor.notice?.text, "설명 생성 중 · 저장 안 됨")
        XCTAssertTrue(editor.describeInProgress)
        api.profileEditError = nil
        let retried = await editor.saveMeta(displayName: "업무 개발", description: "내가 쓴 설명")
        XCTAssertTrue(retried)
        XCTAssertEqual(api.metaSaves.count, 2)
    }

    // MARK: 아이콘

    func testSaveIconSendsEmojiColorAndEtag() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let ok = await editor.saveIcon(emoji: "📈", color: "#0E7C86", photo: .keep)
        XCTAssertTrue(ok)
        XCTAssertEqual(api.iconSaves.count, 1)
        XCTAssertEqual(api.iconSaves.first?.emoji, "📈")
        XCTAssertEqual(api.iconSaves.first?.color, "#0E7C86")
        XCTAssertEqual(api.iconSaves.first?.etag, "e1")
        XCTAssertEqual(editor.detail?.summary.icon?.emoji, "📈")
        XCTAssertEqual(editor.notice?.text, "저장됨")
        XCTAssertTrue(api.avatarUploads.isEmpty)
    }

    func testUnchangedIconDoesNotCallServer() async {
        let api = FakeAPI()
        let editor = await makeEditor(api, summary: m13Summary(icon: ProfileIcon(emoji: "📈", color: "#0E7C86")))
        let ok = await editor.saveIcon(emoji: "📈", color: "#0E7C86", photo: .keep)
        XCTAssertTrue(ok)
        XCTAssertTrue(api.iconSaves.isEmpty)
        XCTAssertNil(editor.notice)
    }

    func testEmptyEmojiClearsIt() async {
        let api = FakeAPI()
        let editor = await makeEditor(api, summary: m13Summary(icon: ProfileIcon(emoji: "📈", color: "#0E7C86")))
        _ = await editor.saveIcon(emoji: "", color: "#0E7C86", photo: .keep)
        XCTAssertEqual(api.iconSaves.count, 1)
        XCTAssertNil(api.iconSaves.first?.emoji ?? nil, "빈 이모지는 null로 지운다")
    }

    func testPhotoOnlyUploadsWithoutIconCall() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        let ok = await editor.saveIcon(emoji: nil, color: nil, photo: .replace(Data([1, 2, 3])))
        XCTAssertTrue(ok)
        XCTAssertTrue(api.iconSaves.isEmpty)
        XCTAssertEqual(api.avatarUploads.first?.mime, "image/jpeg")
        XCTAssertEqual(api.avatarUploads.first?.bytes, 3)
        XCTAssertEqual(editor.detail?.summary.icon?.avatarEtag, "a1")
    }

    func testRemovePhotoDeletes() async {
        let api = FakeAPI()
        let editor = await makeEditor(api, summary: m13Summary(icon: ProfileIcon(avatarEtag: "old")))
        let ok = await editor.saveIcon(emoji: nil, color: nil, photo: .remove)
        XCTAssertTrue(ok)
        XCTAssertEqual(api.avatarDeletes, ["work-dev"])
        XCTAssertNil(editor.detail?.summary.icon?.avatarEtag)
    }

    func testIconSaveDuringDescribeIsRetryableAndSkipsPhoto() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.iconError = .profileConflict("describe running")
        let ok = await editor.saveIcon(emoji: "🚀", color: "#5C7CFA", photo: .replace(Data([1])))
        XCTAssertFalse(ok)
        XCTAssertEqual(editor.notice?.text, "설명 생성 중 · 저장 안 됨")
        XCTAssertTrue(editor.describeBusy)
        XCTAssertTrue(api.avatarUploads.isEmpty, "아이콘이 거절되면 사진도 보내지 않는다")
    }

    func testPhotoFailureAfterIconSavedRetriesOnlyThePhoto() async {
        let api = FakeAPI()
        let editor = await makeEditor(api)
        api.avatarUploadError = .badRequest("file too large")
        let first = await editor.saveIcon(emoji: "🚀", color: "#5C7CFA", photo: .replace(Data([1])))
        XCTAssertFalse(first)
        XCTAssertEqual(editor.notice?.text, "저장 실패 · 2MB 초과")
        XCTAssertEqual(editor.detail?.summary.icon?.emoji, "🚀", "아이콘은 저장된 값을 들고 있다")
        api.avatarUploadError = nil
        let second = await editor.saveIcon(emoji: "🚀", color: "#5C7CFA", photo: .replace(Data([1])))
        XCTAssertTrue(second)
        XCTAssertEqual(api.iconSaves.count, 1, "다시 저장하면 사진만 보낸다")
        XCTAssertEqual(api.avatarUploads.count, 2)
    }

    func testIconErrorReasons() {
        XCTAssertEqual(ProfileEditor.reason(APIError.badRequest("invalid emoji")), "이모지 확인 필요")
        XCTAssertEqual(ProfileEditor.reason(APIError.badRequest("invalid color")), "색상 코드 확인 필요")
        XCTAssertEqual(ProfileEditor.reason(APIError.badRequest("unsupported image")), "사진 형식 확인 필요")
        XCTAssertEqual(ProfileEditor.reason(APIError.profileConflict("describe running")), "설명 생성 중")
    }

    // MARK: 화면 문구·표시 조건

    func testCopyIsVerbatim() {
        XCTAssertEqual(ProfilePresentation.appChatNote,
                       "허용하면 새 대화에서 고를 수 있음. 자동 연결 후보면 첫 메시지 주제로 이 프로필을 고를 수 있음.")
        XCTAssertEqual(ProfilePresentation.describeNote, "설명은 자동 연결 판단에 쓰임.")
        XCTAssertEqual(ProfileNotice.describeTimeout.text, "설명 생성 시간 초과")
        XCTAssertEqual(ProfileNotice.describeFailed(nil).text, "설명 생성 실패")
        XCTAssertEqual(ProfileNotice.described.text, "설명 생성됨")
        XCTAssertTrue(ProfileNotice.described.isSuccess)
        XCTAssertFalse(ProfileNotice.describeRunning.isSuccess)
    }

    func testSectionVisibility() {
        XCTAssertTrue(ProfilePresentation.showsAppChat(m13Summary()))
        XCTAssertFalse(ProfilePresentation.showsAppChat(m13Summary(name: "default", isDefault: true,
                                                                   appChat: ProfileAppChat(enabled: true, autoRoute: false))),
                       "default는 늘 허용이라 섹션이 없다")
        XCTAssertFalse(ProfilePresentation.showsAppChat(m13Summary(appChat: nil)), "옛 서버")
        XCTAssertTrue(ProfilePresentation.showsDescribe(m13Summary()))
        XCTAssertFalse(ProfilePresentation.showsDescribe(m13Summary(name: "default", isDefault: true)))
        XCTAssertFalse(ProfilePresentation.showsDescribe(m13Summary(descriptionAuto: nil)))
        XCTAssertTrue(ProfilePresentation.showsIconEditing(m13Summary(name: "default", isDefault: true)), "기본도 아이콘을 바꿀 수 있다")
        XCTAssertFalse(ProfilePresentation.showsIconEditing(m13Summary(icon: nil)))
    }

    func testAppChatGuidanceForStandaloneAndParked() {
        XCTAssertNil(ProfilePresentation.appChatGuidance(m13Summary()))
        XCTAssertEqual(ProfilePresentation.appChatGuidance(m13Summary(standalone: true)), "별도 게이트웨이 프로필은 앱 대화를 쓸 수 없음")
        XCTAssertEqual(ProfilePresentation.appChatGuidance(m13Summary(parked: true)), "꺼진 프로필은 켠 뒤 바꿀 수 있음")
    }

    // MARK: 도우미

    private func waitUntil(timeout: TimeInterval = 3, _ condition: @MainActor () -> Bool) async throws {
        let end = Date().addingTimeInterval(timeout)
        while !condition() {
            if Date() > end { XCTFail("시간 초과"); return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// 테스트가 열 때까지 기다리게 하는 문.
private actor AsyncGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

final class ProfileIconChoicesTests: XCTestCase {
    func testPaletteHas24DistinctValidColorsAnd12Emoji() {
        XCTAssertEqual(ProfileIconChoices.colors.count, 24)
        XCTAssertEqual(Set(ProfileIconChoices.colors).count, 24)
        for hex in ProfileIconChoices.colors {
            XCTAssertEqual(ProfileIconChoices.normalizedHex(hex), hex, hex)
        }
        XCTAssertEqual(ProfileIconChoices.emoji.count, 12)
        XCTAssertEqual(Set(ProfileIconChoices.emoji).count, 12)
        for e in ProfileIconChoices.emoji {
            XCTAssertEqual(e.count, 1, e)
            XCTAssertTrue(ProfileIconChoices.isEmoji(Character(e)), e)
        }
    }

    func testNormalizedHex() {
        XCTAssertEqual(ProfileIconChoices.normalizedHex("#0e7c86"), "#0E7C86")
        XCTAssertEqual(ProfileIconChoices.normalizedHex("0E7C86"), "#0E7C86")
        XCTAssertEqual(ProfileIconChoices.normalizedHex("  #a1b2c3 "), "#A1B2C3")
        for bad in ["", "#", "#12345", "#1234567", "#GGGGGG", "red", "#12 456", "##123456"] {
            XCTAssertNil(ProfileIconChoices.normalizedHex(bad), bad)
        }
        XCTAssertFalse(ProfileIconChoices.hexInvalid(""))
        XCTAssertFalse(ProfileIconChoices.hexInvalid("#0E7C86"))
        XCTAssertTrue(ProfileIconChoices.hexInvalid("#0E7C8"))
        XCTAssertTrue(ProfileIconChoices.hexInvalid("blue"))
    }

    func testStoredColorIsNormalizedSoAnUneditedSheetIsNotChanged() {
        XCTAssertEqual(ProfileIconChoices.editableColor("#a1b2c3"), "#A1B2C3")
        XCTAssertEqual(ProfileIconChoices.editableColor("#A1B2C3"), "#A1B2C3")
        XCTAssertNil(ProfileIconChoices.editableColor(nil))
        let saved = ProfileIcon(emoji: "📈", color: "#a1b2c3", avatarEtag: "e")
        let opened = ProfileIconChoices.editableColor(saved.color)
        XCTAssertFalse(ProfileIconChoices.iconChanged(emoji: "📈", color: opened, photo: .keep, saved: saved))
        XCTAssertTrue(ProfileIconChoices.iconChanged(emoji: "💬", color: opened, photo: .keep, saved: saved))
        XCTAssertTrue(ProfileIconChoices.iconChanged(emoji: "📈", color: "#112233", photo: .keep, saved: saved))
        XCTAssertTrue(ProfileIconChoices.iconChanged(emoji: "📈", color: opened, photo: .remove, saved: saved))
        XCTAssertFalse(ProfileIconChoices.iconChanged(emoji: nil, color: nil, photo: .keep, saved: ProfileIcon()))
    }

    func testHexFromColorRoundTrips() {
        for hex in ProfileIconChoices.colors {
            let rgb = ProfileAvatarColor.rgb(hex)!
            let ui = UIColor(red: rgb.r, green: rgb.g, blue: rgb.b, alpha: 1)
            XCTAssertEqual(ProfileIconChoices.hex(from: ui), hex)
        }
        XCTAssertEqual(ProfileIconChoices.hex(from: UIColor(white: 1, alpha: 1)), "#FFFFFF")
        // 넓은 색역 값은 sRGB 범위로 자른다.
        XCTAssertEqual(ProfileIconChoices.hex(from: UIColor(displayP3Red: 1, green: 0, blue: 0, alpha: 1)).count, 7)
    }

    func testEmojiDetection() {
        for ok in ["😀", "🛠️", "❤️", "✌🏽", "👨‍👩‍👧", "🇰🇷", "1️⃣"] {
            XCTAssertTrue(ProfileIconChoices.isEmoji(Character(ok)), ok)
        }
        for bad in ["a", "가", "1", "❤", "#"] {
            XCTAssertFalse(ProfileIconChoices.isEmoji(Character(bad)), bad)
        }
        XCTAssertEqual(ProfileIconChoices.lastEmoji(in: "😀🚀"), "🚀")
        XCTAssertEqual(ProfileIconChoices.lastEmoji(in: "a🚀b"), "🚀")
        XCTAssertNil(ProfileIconChoices.lastEmoji(in: "abc"))
    }

    func testInitialsContrastOnPaletteColors() {
        // 이름 앞 2글자는 배경 밝기에 따라 흰/검정: 진한 청록은 흰 글자, 밝은 노랑은 검은 글자.
        XCTAssertTrue(ProfileAvatarColor.prefersWhiteText("#0E7C86"))
        XCTAssertTrue(ProfileAvatarColor.prefersWhiteText("#3A3A44"))
        XCTAssertFalse(ProfileAvatarColor.prefersWhiteText("#C9A227"))
        XCTAssertFalse(ProfileAvatarColor.prefersWhiteText("#F08C00"))
    }
}

final class SquareAvatarTests: XCTestCase {
    /// 세로 줄 세 개(빨강|초록|파랑)로 된 가로로 긴 사진.
    private func stripes(width: Int, height: Int) -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { ctx in
            let third = CGFloat(width) / 3
            for (i, color) in [UIColor.red, UIColor.green, UIColor.blue].enumerated() {
                color.setFill()
                ctx.fill(CGRect(x: CGFloat(i) * third, y: 0, width: third, height: CGFloat(height)))
            }
        }
        return image.pngData()!
    }

    private func pixel(_ image: UIImage, x: Int, y: Int) -> (r: UInt8, g: UInt8, b: UInt8) {
        let cg = image.cgImage!
        var data = [UInt8](repeating: 0, count: 4)
        let ctx = CGContext(data: &data, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(cg, in: CGRect(x: -x, y: -(cg.height - 1 - y), width: cg.width, height: cg.height))
        return (data[0], data[1], data[2])
    }

    func testWidePhotoBecomesCenterSquare256Jpeg() throws {
        let out = try XCTUnwrap(AttachmentPrep.squareAvatar(from: stripes(width: 1200, height: 400)))
        XCTAssertEqual(Array(out.prefix(2)), [0xFF, 0xD8], "JPEG")
        XCTAssertLessThan(out.count, 2 * 1024 * 1024)
        let image = try XCTUnwrap(UIImage(data: out))
        XCTAssertEqual(image.cgImage?.width, 256)
        XCTAssertEqual(image.cgImage?.height, 256)
        // 가운데(초록 줄)만 남는다: 양 끝도 초록.
        for x in [4, 128, 251] {
            let p = pixel(image, x: x, y: 128)
            XCTAssertGreaterThan(p.g, 200, "x=\(x)")
            XCTAssertLessThan(p.r, 60, "x=\(x)")
            XCTAssertLessThan(p.b, 60, "x=\(x)")
        }
    }

    func testSmallPhotoIsScaledUpTo256() throws {
        let out = try XCTUnwrap(AttachmentPrep.squareAvatar(from: stripes(width: 90, height: 60)))
        let image = try XCTUnwrap(UIImage(data: out))
        XCTAssertEqual(image.cgImage?.width, 256)
        XCTAssertEqual(image.cgImage?.height, 256)
    }

    func testUnreadableDataIsNil() {
        XCTAssertNil(AttachmentPrep.squareAvatar(from: Data("not an image".utf8)))
    }
}

@MainActor
final class ProfileAvatarInvalidateTests: XCTestCase {
    func testInvalidateDropsCachedPhotoAndFailures() async {
        let api = FakeAPI()
        let loader = ProfileAvatarLoader(api: api)
        let png = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }.pngData()!
        api.avatars["ops"] = ("e1", png)
        _ = await loader.image(name: "ops", etag: "e1")
        XCTAssertNotNil(loader.cached(name: "ops", etag: "e1"))
        _ = await loader.image(name: "gone", etag: "x")
        loader.invalidate(name: "ops")
        loader.invalidate(name: "gone")
        XCTAssertNil(loader.cached(name: "ops", etag: "e1"))
        _ = await loader.image(name: "ops", etag: "e1")
        XCTAssertNil(api.avatarCalls.last?.etag, "버린 뒤에는 If-None-Match 없이 새로 받는다")
        let before = api.avatarCalls.count
        _ = await loader.image(name: "gone", etag: "x")
        XCTAssertEqual(api.avatarCalls.count, before + 1, "실패 기록도 버려 바로 다시 받는다")
    }
}

final class ProfileM13APITests: XCTestCase {
    private var suite: String!
    private var keychain: Keychain!
    private var settings: AppSettings!
    private var client: APIClient!

    private let detail = #"""
    {"name":"ops","display_name":"운영","description":"","is_default":false,"model":null,"provider":null,"standalone":false,"parked":false,"served":true,"skill_count":0,"cron_count":0,"alias":null,"app_chat":{"enabled":true,"auto_route":true},"icon":{"emoji":"📈","color":"#0E7C86","avatar_etag":"abc"},"description_auto":true,"reasoning_effort":null,"soul_bytes":0,"memory_bytes":0,"channels":[],"routed_channels":0,"toolsets":[],"toolsets_platform":"cli","etag":"e9"
    """#

    override func setUpWithError() throws {
        suite = "hermes.tests.\(UUID().uuidString)"
        keychain = Keychain(service: suite)
        settings = AppSettings(defaults: UserDefaults(suiteName: suite)!, keychain: keychain)
        settings.serverURL = URL(string: "https://h/app")!
        try settings.saveToken("t")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        client = APIClient(settings: settings, session: URLSession(configuration: cfg))
        StubURLProtocol.handler = nil
        StubURLProtocol.lastBody = nil
        StubURLProtocol.responseHeaders = nil
    }

    override func tearDown() {
        try? keychain.set("", for: "token")
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
    }

    private func body() throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(StubURLProtocol.lastBody)) as? [String: Any])
    }

    func testAppChatBodyAndRestartRequired() async throws {
        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + #","restart_required":true}"#).utf8)) }
        let result = try await client.setProfileAppChat(name: "ops", enabled: true, autoRoute: true)
        XCTAssertTrue(result.restartRequired)
        XCTAssertEqual(result.detail.summary.appChat, ProfileAppChat(enabled: true, autoRoute: true))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/ops/app-chat")
        XCTAssertEqual(try body()["enabled"] as? Bool, true)
        XCTAssertEqual(try body()["auto_route"] as? Bool, true)

        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + "}").utf8)) }
        let off = try await client.setProfileAppChat(name: "ops", enabled: false, autoRoute: true)
        XCTAssertFalse(off.restartRequired, "없으면 false")
        XCTAssertEqual(try body()["enabled"] as? Bool, false)
        XCTAssertNil(try body()["auto_route"], "끌 때는 보내지 않는다(서버 400 auto_route needs enabled)")
    }

    func testDescribeUsesLongTimeoutAndMapsErrors() async throws {
        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + "}").utf8)) }
        let d = try await client.describeProfile(name: "ops", overwrite: true)
        XCTAssertEqual(d.summary.descriptionAuto, true)
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "POST")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/ops/describe")
        XCTAssertEqual(StubURLProtocol.lastRequest?.timeoutInterval, APIClient.describeTimeout)
        XCTAssertGreaterThan(APIClient.describeTimeout, 60)
        XCTAssertEqual(try body()["overwrite"] as? Bool, true)

        for (status, error, expected) in [(409, "user description", APIError.profileConflict("user description")),
                                          (409, "describe running", .profileConflict("describe running")),
                                          (504, "describe timeout", .server(504)),
                                          (502, "describe failed", .server(502))] {
            StubURLProtocol.handler = { _ in (status, Data(#"{"error":"\#(error)"}"#.utf8)) }
            do { _ = try await client.describeProfile(name: "ops", overwrite: false); XCTFail(error) } catch {
                XCTAssertEqual(error as? APIError, expected)
            }
        }
    }

    func testStaleEtagStaysPlainConflict() async {
        StubURLProtocol.handler = { _ in (409, Data(#"{"error":"stale etag"}"#.utf8)) }
        do { _ = try await client.saveProfileIcon(name: "ops", emoji: nil, color: nil, etag: "e1"); XCTFail("409") } catch {
            XCTAssertEqual(error as? APIError, .conflict(nil))
        }
    }

    func testIconBodySendsNullsAndEtag() async throws {
        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + "}").utf8)) }
        let d = try await client.saveProfileIcon(name: "ops", emoji: "📈", color: nil, etag: "e1")
        XCTAssertEqual(d.summary.icon, ProfileIcon(emoji: "📈", color: "#0E7C86", avatarEtag: "abc"))
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "PUT")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/ops/icon")
        let b = try body()
        XCTAssertEqual(b["emoji"] as? String, "📈")
        XCTAssertTrue(b["color"] is NSNull, "nil은 null로 보내 지운다")
        XCTAssertEqual(b["etag"] as? String, "e1")
    }

    func testAvatarUploadIsMultipartPutAndDeleteIsDelete() async throws {
        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + "}").utf8)) }
        _ = try await client.uploadProfileAvatar(name: "ops", data: Data([0xFF, 0xD8, 0xFF]), mime: "image/jpeg")
        let req = try XCTUnwrap(StubURLProtocol.lastRequest)
        XCTAssertEqual(req.httpMethod, "PUT")
        XCTAssertEqual(req.url?.path, "/app/profiles/ops/avatar")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer t")
        XCTAssertTrue(req.value(forHTTPHeaderField: "Content-Type")?.hasPrefix("multipart/form-data; boundary=") == true)
        let sent = String(decoding: try XCTUnwrap(StubURLProtocol.lastBody), as: UTF8.self)
        XCTAssertTrue(sent.contains("name=\"file\"; filename=\"avatar.jpg\""), sent)
        XCTAssertTrue(sent.contains("Content-Type: image/jpeg"))

        StubURLProtocol.handler = { _ in (400, Data(#"{"error":"file too large"}"#.utf8)) }
        do { _ = try await client.uploadProfileAvatar(name: "ops", data: Data([1]), mime: "image/jpeg"); XCTFail("400") } catch {
            XCTAssertEqual(error as? APIError, .badRequest("file too large"))
        }

        StubURLProtocol.handler = { [detail] _ in (200, Data((detail + "}").utf8)) }
        _ = try await client.deleteProfileAvatar(name: "ops")
        XCTAssertEqual(StubURLProtocol.lastRequest?.httpMethod, "DELETE")
        XCTAssertEqual(StubURLProtocol.lastRequest?.url?.path, "/app/profiles/ops/avatar")
    }
}

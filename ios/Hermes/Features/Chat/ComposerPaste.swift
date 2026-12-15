// 구현 목적: 입력창에 사진을 붙여넣으면(길게 눌러 `붙여넣기`, 하드웨어 키보드 ⌘V) 사진 보관함에서 고른 것처럼 첨부로 담는다.
// 디자인 패턴: SwiftUI TextField는 이미지 붙여넣기를 열어 주지 않는다(pasteDestination·onPasteCommand는 iOS 27부터).
// 그래서 글 칸 뒤에 보이지 않는 표식 뷰를 깔고, 그 근처의 UIKit 글 입력 뷰를 찾아 pasteConfiguration에 이미지 형식을 더하고
// pasteDelegate(UITextPasteDelegate)를 가로챈다. 글은 원래 경로(기본 결과)로 그대로 들어가고, 이미지 항목만 꺼내 첨부로 돌린다.
// 붙여넣기 내용은 사용자가 붙여넣기를 고른 순간에만 시스템이 넘겨준다(자동 감지·배너 없음).
//
// 글과 이미지가 함께 있을 때(Messages와 같다): 이미지 형식이 있는 항목은 이미지로 첨부하고 그 항목의 글 표현(사파리 이미지 복사의 URL 등)은
// 넣지 않는다. 이미지가 없는 다른 항목의 글은 평소처럼 글 칸에 들어간다.
import ObjectiveC
import SwiftUI
import UIKit
import UniformTypeIdentifiers

/// 붙여넣기 항목 → 할 일. 형식 식별자만 보고 정하는 순수 로직(단위 테스트 대상).
enum ComposerPaste {
    enum Action: Equatable {
        /// 이미지 데이터: 사진 첨부(JPEG 변환).
        case image
        /// 파일 URL: 가리키는 파일이 이미지면 첨부, 아니면 글로 넣는다(읽은 뒤에 안다).
        case fileURL
        /// 글: 글 칸이 원래 하던 대로.
        case text
    }

    /// 항목 하나의 할 일. 이미지 형식이 하나라도 있으면 이미지가 이긴다.
    static func action(for types: [String]) -> Action {
        let utTypes = types.compactMap(UTType.init)
        if utTypes.contains(where: { $0.conforms(to: .image) }) { return .image }
        if utTypes.contains(where: { $0 == .fileURL }) { return .fileURL }
        return .text
    }

    /// 항목 하나의 결정. reject = 자리가 없어 버림.
    enum Decision: Equatable {
        case attach(Action)
        case text
        case reject
    }

    /// 여러 항목의 결정. 첨부 후보(이미지·파일 URL)는 남은 자리(room)만큼 앞에서부터 받고 나머지는 버린다.
    static func plan(_ items: [[String]], room: Int) -> [Decision] {
        var left = max(0, room)
        return items.map { types in
            let action = action(for: types)
            guard action != .text else { return .text }
            guard left > 0 else { return .reject }
            left -= 1
            return .attach(action)
        }
    }

    /// 이미지로 읽을 형식: 항목이 가진 것 중 처음 나오는 이미지 형식.
    static func imageType(in types: [String]) -> String? {
        types.first { UTType($0)?.conforms(to: .image) == true }
    }

    /// 글 칸에 이미지 붙여넣기를 허용할 형식(기존 형식 + 이미지 + 파일 URL).
    static func acceptableTypes(existing: [String]) -> [String] {
        var types = existing
        for extra in [UTType.image.identifier, UTType.fileURL.identifier] where !types.contains(extra) {
            types.append(extra)
        }
        return types
    }

    /// 붙여넣은 항목 하나를 만든 결과.
    enum Outcome {
        case attach(DraftAttachment)
        /// 사용자에게 보일 실패 문구(명사형).
        case failed(String)
        /// 이미지가 아닌 파일 URL: 아무것도 하지 않는다.
        case ignore
    }

    static let readFailedMessage = "붙여넣기 실패"

    /// 붙여넣은 항목을 첨부로 만든다. 이미지는 사진 보관함과 같은 길(AttachmentLoader.photo: HEIC 등 → JPEG, 용량 검사),
    /// 파일 URL은 파일 앱과 같은 길(AttachmentLoader.file).
    static func load(_ provider: NSItemProvider, action: Action) async -> Outcome {
        switch action {
        case .image:
            guard let type = imageType(in: provider.registeredTypeIdentifiers),
                  let raw = await data(provider, type: type) else { return .failed(readFailedMessage) }
            return outcome(await AttachmentLoader.photo(raw))
        case .fileURL:
            guard let url = await fileURL(provider) else { return .failed(readFailedMessage) }
            guard isImageFile(url) else { return .ignore }
            return outcome(await AttachmentLoader.file(url))
        case .text:
            return .ignore
        }
    }

    static func outcome(_ result: Result<DraftAttachment, AttachmentError>) -> Outcome {
        switch result {
        case .success(let draft): .attach(draft)
        case .failure(let error): .failed(error.message)
        }
    }

    static func isImageFile(_ url: URL) -> Bool {
        UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true
    }

    private static func data(_ provider: NSItemProvider, type: String) async -> Data? {
        await withCheckedContinuation { continuation in
            _ = provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in continuation.resume(returning: data) }
        }
    }

    private static func fileURL(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: URL.self) { url, _ in continuation.resume(returning: url) }
        }
    }
}

// MARK: - UIKit 연결

extension View {
    /// 이 글 칸에 이미지 붙여넣기를 연다. room: 지금 더 담을 수 있는 첨부 수. onPaste: 첨부할 항목(남은 자리 안), onReject: 버린 개수.
    func composerImagePaste(room: Int,
                            onPaste: @escaping ([(NSItemProvider, ComposerPaste.Action)]) -> Void,
                            onReject: @escaping (Int) -> Void) -> some View {
        background(ComposerPasteHook(room: room, onPaste: onPaste, onReject: onReject)
            .allowsHitTesting(false)
            .accessibilityHidden(true))
    }
}

/// 글 칸 뒤에 까는 보이지 않는 표식. 창에 들어오면 겹치는 UIKit 글 입력 뷰를 찾아 붙여넣기를 가로챈다.
private struct ComposerPasteHook: UIViewRepresentable {
    let room: Int
    let onPaste: ([(NSItemProvider, ComposerPaste.Action)]) -> Void
    let onReject: (Int) -> Void

    func makeCoordinator() -> ComposerPasteDelegate { ComposerPasteDelegate() }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.isUserInteractionEnabled = false
        view.delegate = context.coordinator
        return view
    }

    func updateUIView(_ view: AnchorView, context: Context) {
        context.coordinator.room = room
        context.coordinator.onPaste = onPaste
        context.coordinator.onReject = onReject
        view.setNeedsLayout()
    }

    final class AnchorView: UIView {
        weak var delegate: ComposerPasteDelegate?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            setNeedsLayout()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard window != nil, delegate?.isAttached == false else { return }
            // SwiftUI가 글 칸을 이 뷰와 같은 차례에 붙이므로 한 박자 뒤에 찾는다.
            DispatchQueue.main.async { [weak self] in self?.hook() }
        }

        private func hook() {
            guard let delegate, !delegate.isAttached, let window else { return }
            let frame = convert(bounds, to: window)
            var ancestor = superview
            for _ in 0..<8 {
                guard let current = ancestor else { break }
                if let input = Self.textInput(in: current, overlapping: frame, window: window) {
                    delegate.attach(to: input)
                    return
                }
                ancestor = current.superview
            }
        }

        /// root 아래에서 frame과 가장 많이 겹치는 글 입력 뷰.
        private static func textInput(in root: UIView, overlapping frame: CGRect,
                                      window: UIWindow) -> (UIView & UITextPasteConfigurationSupporting)? {
            var best: (view: UIView & UITextPasteConfigurationSupporting, area: CGFloat)?
            var stack = [root]
            while let view = stack.popLast() {
                if let input = view as? UIView & UITextPasteConfigurationSupporting, view is UITextInput {
                    let overlap = input.convert(input.bounds, to: window).intersection(frame)
                    let area = overlap.isNull ? 0 : overlap.width * overlap.height
                    if area > 0, area > (best?.area ?? 0) { best = (input, area) }
                    continue
                }
                stack.append(contentsOf: view.subviews)
            }
            return best?.view
        }
    }
}

/// 글 입력 뷰의 pasteDelegate를 대신한다. 이미지 항목은 첨부로 돌리고, 나머지는 원래 대리자(SwiftUI의 것, 있으면)나 기본 결과로 보낸다.
final class ComposerPasteDelegate: NSObject, UITextPasteDelegate {
    var room = 0
    var onPaste: ([(NSItemProvider, ComposerPaste.Action)]) -> Void = { _ in }
    var onReject: (Int) -> Void = { _ in }
    private weak var input: (UIView & UITextPasteConfigurationSupporting)?
    private weak var inner: UITextPasteDelegate?
    /// 한 번의 붙여넣기 안에서 이미 쓴 자리와 버린 수. 항목마다 transform이 따로 불린다.
    private var batch: (used: Int, rejected: Int, items: [(NSItemProvider, ComposerPaste.Action)])?

    var isAttached: Bool { input?.window != nil }

    func attach(to input: UIView & UITextPasteConfigurationSupporting) {
        self.input = input
        if input.pasteDelegate !== self { inner = input.pasteDelegate }
        input.pasteDelegate = self
        let existing = input.pasteConfiguration?.acceptableTypeIdentifiers ?? [UTType.plainText.identifier, UTType.text.identifier]
        input.pasteConfiguration = UIPasteConfiguration(acceptableTypeIdentifiers: ComposerPaste.acceptableTypes(existing: existing))
        ImagePasteMenu.enable(on: input)
    }

    // 원래 대리자가 구현한 다른 메서드(글 다듬기·범위 등)는 그대로 넘긴다.
    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || (inner?.responds(to: selector) ?? false)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        inner?.responds(to: selector) == true ? inner : super.forwardingTarget(for: selector)
    }

    func textPasteConfigurationSupporting(_ textPasteConfigurationSupporting: UITextPasteConfigurationSupporting,
                                          transform item: UITextPasteItem) {
        let provider = item.itemProvider
        let decision = ComposerPaste.plan([provider.registeredTypeIdentifiers], room: room - (batch?.used ?? 0)).first ?? .text
        switch decision {
        case .text:
            if let inner, inner.responds(to: #selector(UITextPasteDelegate.textPasteConfigurationSupporting(_:transform:))) {
                inner.textPasteConfigurationSupporting?(textPasteConfigurationSupporting, transform: item)
            } else {
                item.setDefaultResult()
            }
            return
        case .attach(.fileURL):
            // 파일 URL은 가리키는 파일을 봐야 안다: 이미지면 첨부, 아니면 원래대로 글(경로)로 넣는다. 자리는 미리 잡아 둔다.
            var current = batch ?? (0, 0, [])
            current.used += 1
            batch = current
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                DispatchQueue.main.async { [weak self] in
                    if let url, ComposerPaste.isImageFile(url) {
                        item.setNoResult()
                        self?.onPaste([(provider, .fileURL)])
                    } else {
                        item.setDefaultResult()
                    }
                }
            }
            DispatchQueue.main.async { [weak self] in self?.flush() }
            return
        case .attach(let action):
            var current = batch ?? (0, 0, [])
            current.used += 1
            current.items.append((provider, action))
            batch = current
        case .reject:
            var current = batch ?? (0, 0, [])
            current.rejected += 1
            batch = current
        }
        item.setNoResult()
        // 같은 붙여넣기의 항목들이 모두 지나간 뒤 한 번에 넘긴다(자리표시·안내가 한 번만 나오게).
        DispatchQueue.main.async { [weak self] in self?.flush() }
    }

    private func flush() {
        guard let done = batch else { return }
        batch = nil
        if !done.items.isEmpty { onPaste(done.items) }
        if done.rejected > 0 { onReject(done.rejected) }
    }
}

/// 글 칸의 `붙여넣기`가 이미지만 있을 때도 보이고 동작하게 한다.
/// UIKit 글 칸은 붙여넣기 보드에 글이 없으면 메뉴에서 `붙여넣기`를 빼고, 눌러도 글만 읽는다. SwiftUI가 만든 글 칸이라 하위 클래스를
/// 직접 쓸 수 없으므로, 그 인스턴스만 런타임 하위 클래스로 바꿔(KVO와 같은 방식) 두 메서드를 덧씌운다.
/// - canPerformAction(paste:): 원래 답이 false여도 보드에 이미지가 있으면 true(hasImages는 내용을 읽지 않아 허용 알림이 없다).
/// - paste(_:): 보드에 글이 없고 이미지가 있으면 paste(itemProviders:)로 보낸다 → pasteDelegate(위)가 첨부로 돌린다.
///   글이 있으면 원래 붙여넣기(글·이미지 섞인 경우도 원래 경로가 항목마다 대리자를 부른다).
enum ImagePasteMenu {
    private static let prefix = "HermesImagePaste_"

    static func enable(on view: UIView) {
        guard let original = object_getClass(view) else { return }
        let originalName = NSStringFromClass(original)
        guard !originalName.hasPrefix(prefix) else { return }
        let name = prefix + originalName
        let subclass: AnyClass
        if let existing = NSClassFromString(name) {
            subclass = existing
        } else {
            guard let made = objc_allocateClassPair(original, name, 0) else { return }
            addCanPerform(to: made, original: original)
            addPaste(to: made, original: original)
            addClass(to: made, original: original)
            objc_registerClassPair(made)
            subclass = made
        }
        object_setClass(view, subclass)
    }

    /// 보드에 이미지가 있고 글은 없다(이 경우만 손댄다). 형식만 보므로 허용 알림이 뜨지 않는다.
    static var imageOnly: Bool {
        let board = UIPasteboard.general
        return board.hasImages && !board.hasStrings
    }

    private static func addCanPerform(to subclass: AnyClass, original: AnyClass) {
        let selector = #selector(UIResponder.canPerformAction(_:withSender:))
        guard let method = class_getInstanceMethod(original, selector) else { return }
        typealias Super = @convention(c) (AnyObject, Selector, Selector, AnyObject?) -> Bool
        let block: @convention(block) (AnyObject, Selector, AnyObject?) -> Bool = { object, action, sender in
            let base = unsafeBitCast(class_getMethodImplementation(original, selector), to: Super.self)
            if base(object, selector, action, sender) { return true }
            guard action == #selector(UIResponderStandardEditActions.paste(_:)) else { return false }
            let editable = (object as? UITextView)?.isEditable ?? (object as? UITextField)?.isEnabled ?? false
            return editable && imageOnly
        }
        class_addMethod(subclass, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    }

    private static func addPaste(to subclass: AnyClass, original: AnyClass) {
        let selector = #selector(UIResponderStandardEditActions.paste(_:))
        guard let method = class_getInstanceMethod(original, selector) else { return }
        typealias Super = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        let block: @convention(block) (AnyObject, AnyObject?) -> Void = { object, sender in
            if imageOnly, let input = object as? UIPasteConfigurationSupporting {
                input.paste?(itemProviders: UIPasteboard.general.itemProviders)
                return
            }
            let base = unsafeBitCast(class_getMethodImplementation(original, selector), to: Super.self)
            base(object, selector, sender)
        }
        class_addMethod(subclass, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    }

    /// `class`는 원래 클래스를 돌려준다(KVO처럼 바깥에서 보이는 형식은 그대로).
    private static func addClass(to subclass: AnyClass, original: AnyClass) {
        let selector = NSSelectorFromString("class")
        guard let method = class_getInstanceMethod(original, selector) else { return }
        let block: @convention(block) (AnyObject) -> AnyClass = { _ in original }
        class_addMethod(subclass, selector, imp_implementationWithBlock(block), method_getTypeEncoding(method))
    }
}

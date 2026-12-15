// 구현 목적: SwiftTerm `TerminalView`를 SwiftUI에 올린다. 사용자 입력은 `TerminalConnection`으로, 출력은 뷰로 넣는다.
// 설계: 화면이 뷰를 직접 만지지 않도록 `TerminalHostController`가 키보드·출력·텍스트 읽기를 맡는다.
// 키보드 줄(D7)은 SwiftTerm 내장 `TerminalAccessory`에 F키 줄과 ⚡ 버튼을 넣을 수 없어 같은 키로 된 자체 `UIInputView`를 쓴다.
// 키가 늘어 한 줄에 다 들어가지 않으므로 왼쪽 키는 가로로 밀고, ⚡·키보드 숨김은 오른쪽에 고정한다.
import SwiftUI
import SwiftTerm
import UIKit

/// 터미널 뷰 하나를 다루는 손잡이. 뷰가 붙기 전에 들어온 출력은 모아 두었다가 붙을 때 넣는다.
@MainActor
final class TerminalHostController {
    private weak var view: HermesTerminalView?
    private var pending: [[UInt8]] = []
    private var menuInteraction: UIEditMenuInteraction?

    var onKeyboardVisibility: (Bool) -> Void = { _ in }

    func attach(_ view: HermesTerminalView) {
        self.view = view
        let queued = pending
        pending = []
        for chunk in queued { feed(chunk) }
    }

    func feed(_ bytes: [UInt8]) {
        guard let view else { pending.append(bytes); return }
        view.feedSender.feed(byteArray: bytes[...])
    }

    /// 원격이 붙여넣기 모드(DEC 2004)를 켰는가.
    var isBracketedPasteEnabled: Bool { view?.terminalStateSnapshot().bracketedPasteMode ?? false }

    func showKeyboard() { _ = view?.becomeFirstResponder() }
    /// 키보드를 거치지 않고 터미널에 보내기(붙여넣기·빠른 명령) 전에 부른다. 키보드가 이전 음절에 이어 조합하지 않게 한다.
    func resetTextInput() { view?.resetTextInputContext() }
    func hideKeyboard() { _ = view?.resignFirstResponder() }

    /// D11: SwiftTerm 자체 선택을 켠다. 버퍼 전체(스크롤백 포함)를 고르고 시스템 복사 메뉴를 띄운다.
    /// 이후 끝점은 길게 눌러 끌어 조정하거나 화면을 눌러 해제한다.
    func selectText() {
        guard let view else { return }
        _ = view.becomeFirstResponder()
        view.selectAll(nil)
        let anchor = CGRect(x: view.bounds.midX, y: view.bounds.midY, width: 1, height: 1)
        if menuInteraction?.view !== view {
            let interaction = UIEditMenuInteraction(delegate: nil)
            view.addInteraction(interaction)
            menuInteraction = interaction
        }
        menuInteraction?.presentEditMenu(with: UIEditMenuConfiguration(identifier: nil, sourcePoint: CGPoint(x: anchor.midX, y: anchor.midY)))
    }
}

struct TerminalHostView: UIViewRepresentable {
    let controller: TerminalHostController
    let connection: TerminalConnection
    let fontSize: Int
    let dark: Bool
    let onQuickCommands: () -> Void
    /// 연결됐을 때만 키 막대의 붙여넣기 키를 켠다.
    let canPaste: Bool
    let onPaste: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(connection: connection) }

    func makeUIView(context: Context) -> HermesTerminalView {
        let view = HermesTerminalView(frame: .zero)
        view.terminalDelegate = context.coordinator
        TerminalTheme.apply(to: view, dark: dark, fontSize: fontSize)
        context.coordinator.applied = Appearance(dark: dark, fontSize: fontSize)
        let bar = TerminalKeyBar(terminalView: view)
        bar.onQuickCommands = onQuickCommands
        bar.onPaste = onPaste
        bar.isPasteEnabled = canPaste
        bar.onHideKeyboard = { [weak controller] in controller?.hideKeyboard() }
        view.inputAccessoryView = bar
        context.coordinator.keyBar = bar
        controller.attach(view)
        return view
    }

    func updateUIView(_ view: HermesTerminalView, context: Context) {
        let wanted = Appearance(dark: dark, fontSize: fontSize)
        if context.coordinator.applied != wanted {
            context.coordinator.applied = wanted
            TerminalTheme.apply(to: view, dark: dark, fontSize: fontSize)
        }
        context.coordinator.keyBar?.onQuickCommands = onQuickCommands
        context.coordinator.keyBar?.onPaste = onPaste
        if context.coordinator.keyBar?.isPasteEnabled != canPaste { context.coordinator.keyBar?.isPasteEnabled = canPaste }
    }

    struct Appearance: Equatable {
        var dark: Bool
        var fontSize: Int
    }

    @MainActor
    final class Coordinator: NSObject, TerminalViewDelegate {
        let connection: TerminalConnection
        var applied: Appearance?
        var keyBar: TerminalKeyBar?

        init(connection: TerminalConnection) { self.connection = connection }

        func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
            connection.resize(cols: newCols, rows: newRows)
        }
        func send(source: TerminalView, data: ArraySlice<UInt8>) { connection.send(Array(data)) }
        func setTerminalTitle(source: TerminalView, title: String) {}
        func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
        func scrolled(source: TerminalView, position: Double) {}
        func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
        func clipboardCopy(source: TerminalView, content: Data) {
            // 서버가 OSC 52로 보낸 클립보드 쓰기는 무시한다(원격이 기기 클립보드를 바꾸지 못하게).
        }
        func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {}
    }
}

/// 키 막대 배치 규칙(순수 값, 테스트 대상). 왼쪽은 가로로 밀리는 키, 오른쪽 ⚡·키보드 숨김은 고정.
enum TerminalKeyBarLayout {
    static let keyWidth: CGFloat = 36
    static let spacing: CGFloat = 4
    static let sidePadding: CGFloat = 6
    static let fadeWidth: CGFloat = 24

    static let scrolling: [TerminalKeyBar.Key] = [.paste, .esc, .ctrl, .tab, .up, .down, .left, .right, .pipe, .tilde]
    static let fixed: [TerminalKeyBar.Key] = [.quickCommands, .hide]

    /// 가려진 키가 있는 쪽에만 흐림을 둔다. 튕김(음수·끝 넘어감)과 1pt 미만 차이는 가려진 키로 보지 않는다.
    static func fades(offsetX: CGFloat, visibleWidth: CGFloat, contentWidth: CGFloat) -> (leading: Bool, trailing: Bool) {
        let slack: CGFloat = 1
        return (offsetX > slack, offsetX + visibleWidth < contentWidth - slack)
    }

    /// 폭이 커져 끝을 넘은 스크롤 위치를 [0, 최대]로 되돌린다(UIScrollView는 bounds가 바뀌어도 고치지 않음).
    static func clampedOffsetX(_ offsetX: CGFloat, visibleWidth: CGFloat, contentWidth: CGFloat) -> CGFloat {
        min(max(offsetX, 0), max(contentWidth - visibleWidth, 0))
    }
}

/// 키 위에서 시작한 가로 끌기도 스크롤이 되게 한다. 기본 터치 지연(`delaysContentTouches`)을 그대로 두어
/// 바로 끌면 키에 터치가 가지 않고, 누른 뒤 끌면 버튼 터치를 취소한다(UIButton은 기본값이 취소 안 함).
final class TerminalKeyScrollView: UIScrollView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        canCancelContentTouches = true
        delaysContentTouches = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func touchesShouldCancel(in view: UIView) -> Bool {
        if view is UIControl { return true }
        return super.touchesShouldCancel(in: view)
    }
}

/// 방향키 하나의 꾹 누름 반복: 시작하면 바로 한 번, 0.4초 뒤부터 0.08초마다. 키마다 하나씩 둬서
/// 다른 키를 떼도 끊기지 않고, 런루프 `.common` 모드라 스크롤 중에도 이어진다.
@MainActor
final class KeyRepeater {
    static let initialDelay: TimeInterval = 0.4
    static let interval: TimeInterval = 0.08

    private var timer: Timer?
    var isRunning: Bool { timer != nil }

    func start(_ fire: @escaping @MainActor () -> Void) {
        stop()
        fire()
        let first = Timer(timeInterval: Self.initialDelay, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.timer != nil else { return }
                let repeating = Timer(timeInterval: Self.interval, repeats: true) { _ in
                    MainActor.assumeIsolated { fire() }
                }
                RunLoop.main.add(repeating, forMode: .common)
                self.timer = repeating
            }
        }
        RunLoop.main.add(first, forMode: .common)
        timer = first
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    deinit { timer?.invalidate() }  // 키 막대가 사라지면 런루프에 남은 타이머도 끈다.
}

/// D7 키보드 줄: [📋 · esc · ctrl(토글) · tab · ↑↓←→(꾹 누르면 반복) · | · ~](가로 스크롤) │ ⚡ · 키보드 숨김(고정).
final class TerminalKeyBar: UIInputView, UIScrollViewDelegate {
    enum Key: CaseIterable, Hashable {
        case paste, esc, ctrl, tab, up, down, left, right, pipe, tilde, quickCommands, hide

        var id: String {
            switch self {
            case .paste: "terminal.key.paste"
            case .esc: "terminal.key.esc"
            case .ctrl: "terminal.key.ctrl"
            case .tab: "terminal.key.tab"
            case .up: "terminal.key.up"
            case .down: "terminal.key.down"
            case .left: "terminal.key.left"
            case .right: "terminal.key.right"
            case .pipe: "terminal.key.pipe"
            case .tilde: "terminal.key.tilde"
            case .quickCommands: "terminal.quick.key"
            case .hide: "terminal.key.hide"
            }
        }

        var title: String? {
            switch self {
            case .esc: "esc"
            case .ctrl: "ctrl"
            case .tab: "tab"
            case .pipe: "|"
            case .tilde: "~"
            default: nil
            }
        }

        var symbol: String? {
            switch self {
            case .paste: "doc.on.clipboard"
            case .up: "arrow.up"
            case .down: "arrow.down"
            case .left: "arrow.left"
            case .right: "arrow.right"
            case .quickCommands: "bolt.fill"
            case .hide: "keyboard.chevron.compact.down"
            default: nil
            }
        }

        var accessibilityLabel: String {
            switch self {
            case .paste: return "붙여넣기"
            case .quickCommands: return "자주 쓰는 명령"
            case .hide: return "키보드 숨기기"
            default: break
            }
            return title ?? symbol ?? ""
        }

        /// 강조색 글자(붙여넣기·⚡).
        var isAccent: Bool { self == .paste || self == .quickCommands }

        /// 눌렀을 때 키보드를 거치지 않고 터미널에 바로 보내는 키.
        var sendsToTerminal: Bool { [.esc, .tab, .pipe, .tilde, .up, .down, .left, .right].contains(self) }

        /// 꾹 누르면 반복하는 방향키.
        var repeats: Bool { [.up, .down, .left, .right].contains(self) }
    }

    private weak var terminalView: HermesTerminalView?
    var onQuickCommands: () -> Void = {}
    var onHideKeyboard: () -> Void = {}
    var onPaste: () -> Void = {}
    /// 연결됐을 때만 붙여넣기 키를 켠다(꺼지면 흐리게).
    var isPasteEnabled = false { didSet { buttons[.paste]?.isEnabled = isPasteEnabled } }

    private var buttons: [Key: UIButton] = [:]
    private let scrollView = TerminalKeyScrollView()
    private let leadingFade = EdgeFadeView(leading: true)
    private let trailingFade = EdgeFadeView(leading: false)
    private var ctrlObserver: NSObjectProtocol?

    init(terminalView: HermesTerminalView) {
        self.terminalView = terminalView
        super.init(frame: CGRect(x: 0, y: 0, width: 390, height: 44), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        backgroundColor = Theme.dynamicUIColor(.chip)
        build()
        ctrlObserver = NotificationCenter.default.addObserver(forName: .terminalViewControlModifierReset, object: terminalView,
                                               queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.buttons[.ctrl]?.isSelected = false }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit {
        if let ctrlObserver { NotificationCenter.default.removeObserver(ctrlObserver) }
    }

    override var intrinsicContentSize: CGSize { CGSize(width: UIView.noIntrinsicMetric, height: 44) }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !scrollView.isTracking, !scrollView.isDecelerating {
            let x = TerminalKeyBarLayout.clampedOffsetX(scrollView.contentOffset.x, visibleWidth: scrollView.bounds.width,
                                                        contentWidth: scrollView.contentSize.width)
            if x != scrollView.contentOffset.x { scrollView.contentOffset.x = x }
        }
        updateFades(animated: false)
    }

    func scrollViewDidScroll(_ scrollView: UIScrollView) { updateFades(animated: true) }

    private func build() {
        let L = TerminalKeyBarLayout.self
        for key in Key.allCases { buttons[key] = makeButton(key) }
        buttons[.paste]?.isEnabled = isPasteEnabled

        let keys = UIStackView(arrangedSubviews: L.scrolling.compactMap { buttons[$0] })
        keys.axis = .horizontal
        keys.spacing = L.spacing
        keys.translatesAutoresizingMaskIntoConstraints = false

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.showsVerticalScrollIndicator = false
        scrollView.alwaysBounceHorizontal = true
        scrollView.alwaysBounceVertical = false
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delegate = self
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(keys)

        let separator = UIView()
        separator.backgroundColor = Theme.dynamicUIColor(.muted).withAlphaComponent(0.5)
        separator.isAccessibilityElement = false
        separator.translatesAutoresizingMaskIntoConstraints = false

        let fixed = UIStackView(arrangedSubviews: L.fixed.compactMap { buttons[$0] })
        fixed.axis = .horizontal
        fixed.spacing = L.spacing
        fixed.translatesAutoresizingMaskIntoConstraints = false

        for v in [scrollView, leadingFade, trailingFade, separator, fixed] as [UIView] { addSubview(v) }
        for fade in [leadingFade, trailingFade] {
            fade.translatesAutoresizingMaskIntoConstraints = false
            fade.alpha = 0
        }

        let content = scrollView.contentLayoutGuide
        var constraints: [NSLayoutConstraint] = [
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor),
            scrollView.topAnchor.constraint(equalTo: topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor),
            keys.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: L.sidePadding),
            keys.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            keys.topAnchor.constraint(equalTo: content.topAnchor),
            keys.bottomAnchor.constraint(equalTo: content.bottomAnchor),
            keys.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),

            separator.leadingAnchor.constraint(equalTo: scrollView.trailingAnchor, constant: L.spacing),
            separator.widthAnchor.constraint(equalToConstant: 1),
            separator.heightAnchor.constraint(equalToConstant: 28),
            separator.centerYAnchor.constraint(equalTo: centerYAnchor),

            fixed.leadingAnchor.constraint(equalTo: separator.trailingAnchor, constant: L.spacing),
            fixed.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -L.sidePadding),
            fixed.topAnchor.constraint(equalTo: topAnchor),
            fixed.bottomAnchor.constraint(equalTo: bottomAnchor),

            leadingFade.leadingAnchor.constraint(equalTo: scrollView.leadingAnchor),
            trailingFade.trailingAnchor.constraint(equalTo: scrollView.trailingAnchor),
        ]
        for fade in [leadingFade, trailingFade] {
            constraints += [
                fade.topAnchor.constraint(equalTo: scrollView.topAnchor),
                fade.bottomAnchor.constraint(equalTo: scrollView.bottomAnchor),
                fade.widthAnchor.constraint(equalToConstant: L.fadeWidth),
            ]
        }
        for button in buttons.values {
            constraints.append(button.widthAnchor.constraint(equalToConstant: L.keyWidth))
        }
        NSLayoutConstraint.activate(constraints)
    }

    private func updateFades(animated: Bool) {
        let f = TerminalKeyBarLayout.fades(offsetX: scrollView.contentOffset.x, visibleWidth: scrollView.bounds.width,
                                           contentWidth: scrollView.contentSize.width)
        let apply = {
            self.leadingFade.alpha = f.leading ? 1 : 0
            self.trailingFade.alpha = f.trailing ? 1 : 0
        }
        let changed = (leadingFade.alpha == 1) != f.leading || (trailingFade.alpha == 1) != f.trailing
        guard changed else { return }
        if animated { UIView.animate(withDuration: 0.15, animations: apply) } else { apply() }
    }

    private func perform(_ key: Key) {
        // 키보드를 거치지 않고 보내는 키는 먼저 입력 문맥을 비운다(Esc 뒤 한글이 지운 음절에 이어 조합되지 않게).
        if key.sendsToTerminal { terminalView?.resetTextInputContext() }
        switch key {
        case .paste: onPaste()
        case .esc: terminalView?.send([0x1B])
        case .ctrl:
            guard let tv = terminalView else { return }
            tv.controlModifier.toggle()
            buttons[.ctrl]?.isSelected = tv.controlModifier
        case .tab: terminalView?.send([0x09])
        case .pipe: terminalView?.send(txt: "|")
        case .tilde: terminalView?.send(txt: "~")
        case .quickCommands: onQuickCommands()
        case .hide: onHideKeyboard()
        case .up, .down, .left, .right: break  // `arrow`가 누름·반복을 맡는다.
        }
    }

    private func makeButton(_ key: Key) -> UIButton {
        if key.repeats { return arrow(key) }
        return button(key) { [weak self] in self?.perform(key) }
    }

    private func button(_ key: Key, action: @escaping () -> Void) -> UIButton {
        let baseBackground: Theme.Token = key == .paste ? .questionFill : .surface
        let baseForeground: Theme.Token = key.isAccent ? .accent : .strong
        var config = UIButton.Configuration.filled()
        config.background.cornerRadius = 6
        config.contentInsets = NSDirectionalEdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
        config.background.backgroundColor = Theme.dynamicUIColor(baseBackground)
        config.baseForegroundColor = Theme.dynamicUIColor(baseForeground)
        if let title = key.title {
            var text = AttributedString(title)
            text.font = UIFont.monospacedSystemFont(ofSize: 12, weight: .semibold)
            config.attributedTitle = text
            config.titleLineBreakMode = .byClipping
        }
        if let symbol = key.symbol { config.image = UIImage(systemName: symbol) }
        let button = UIButton(configuration: config, primaryAction: UIAction { _ in
            UIDevice.current.playInputClick()
            action()
        })
        // ctrl은 켜지면 강조색, 꺼진 키(붙여넣기)는 같은 색을 흐리게 둔다(시스템 회색 대신).
        let toggles = key == .ctrl
        button.configurationUpdateHandler = { b in
            var c = b.configuration
            let on = toggles && b.isSelected
            let background = Theme.dynamicUIColor(on ? .accent : baseBackground)
            let foreground = Theme.dynamicUIColor(on ? .onPrimary : baseForeground)
            c?.background.backgroundColor = background
            c?.baseForegroundColor = foreground
            // 꺼진 상태에서도 시스템 회색으로 바꾸지 않고 같은 색을 쓴다(흐림은 alpha로만).
            c?.background.backgroundColorTransformer = UIConfigurationColorTransformer { _ in background }
            c?.imageColorTransformer = UIConfigurationColorTransformer { _ in foreground }
            b.configuration = c
            b.alpha = b.isEnabled ? 1 : 0.4
        }
        // 어떤 키보드·글자 크기에서도 한 줄로 둔다(줄어들어도 줄바꿈하지 않음). 키 높이는 44pt 그대로.
        button.titleLabel?.numberOfLines = 1
        button.titleLabel?.lineBreakMode = .byClipping
        button.titleLabel?.adjustsFontSizeToFitWidth = true
        button.titleLabel?.minimumScaleFactor = 0.6
        button.accessibilityIdentifier = key.id
        button.accessibilityLabel = key.accessibilityLabel
        return button
    }

    /// 방향키: 눌리면(스크롤 영역의 짧은 터치 지연 뒤) 한 번, 0.4초 넘게 누르면 0.08초마다 반복.
    /// 바로 끌면 터치가 키에 오지 않아 아무것도 보내지 않고, 누른 뒤 끌어 스크롤이 되면 touchCancel로 반복을 멈춘다.
    private func arrow(_ key: Key) -> UIButton {
        let button = button(key) {}
        let repeater = KeyRepeater()  // 키마다 따로(버튼 동작이 붙잡아 둔다).
        let fire = { [weak self] in
            guard let tv = self?.terminalView else { return }
            UIDevice.current.playInputClick()
            tv.resetTextInputContext()
            switch key {
            case .up: tv.sendKeyUp()
            case .down: tv.sendKeyDown()
            case .left: tv.sendKeyLeft()
            default: tv.sendKeyRight()
            }
        }
        button.addAction(UIAction { _ in repeater.start(fire) }, for: .touchDown)
        let stop = UIAction { _ in repeater.stop() }
        for event: UIControl.Event in [.touchUpInside, .touchUpOutside, .touchCancel] {
            button.addAction(stop, for: event)
        }
        return button
    }
}

/// 스크롤 영역 가장자리의 흐림(chip 바탕색 → 투명). 화면 모드가 바뀌면 색을 다시 고른다.
private final class EdgeFadeView: UIView {
    private let leading: Bool

    override class var layerClass: AnyClass { CAGradientLayer.self }

    init(leading: Bool) {
        self.leading = leading
        super.init(frame: .zero)
        isUserInteractionEnabled = false
        isAccessibilityElement = false
        let gradient = layer as! CAGradientLayer
        gradient.startPoint = CGPoint(x: 0, y: 0.5)
        gradient.endPoint = CGPoint(x: 1, y: 0.5)
        applyColors()
        registerForTraitChanges(UITraitCollection.systemTraitsAffectingColorAppearance) { (view: EdgeFadeView, _) in
            view.applyColors()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        applyColors()  // 계층에 붙은 뒤의 화면 모드로 다시 고른다.
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func applyColors() {
        let solid = Theme.dynamicUIColor(.chip).resolvedColor(with: traitCollection)
        let clear = solid.withAlphaComponent(0)
        (layer as! CAGradientLayer).colors = (leading ? [solid, clear] : [clear, solid]).map(\.cgColor)
    }
}

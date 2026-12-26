import AppKit

/// Compact task notice with native keyboard actions and selectable detail.
@MainActor
final class InlineNotice: NSStackView {
    private let label = NSTextField(wrappingLabelWithString: "")
    private var actions: [Action] = []
    private var bar: ExactProgressBar?
    private let icon = NSImageView()

    /// An error notice carries the warning icon, so it is not
    /// told apart by color alone.
    enum Kind: Equatable { case info, error }
    private(set) var kind: Kind = .info
#if DEBUG
    /// True while the error icon is in the notice.
    var showsErrorIcon: Bool { !isHidden && icon.superview != nil && !icon.isHidden }
#endif
    var onVisibilityChanged: ((Bool) -> Void)?
    /// Height of a notice that must not change between its states (progress
    /// and result), so the photos below never jump: room for the Undo button.
    static let fixedBandHeight: CGFloat = 32

    init(fixedHeight: CGFloat? = nil) {
        super.init(frame: .zero)
        if let fixedHeight {
            heightAnchor.constraint(equalToConstant: fixedHeight).isActive = true
            // One line, so the text is as tall as its line (a wrapping label stretches
            // to the band and draws its text at the top, above the button's centre).
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
        }
        label.setContentCompressionResistancePriority(.required, for: .vertical)
        label.setContentHuggingPriority(.required, for: .vertical)
        orientation = .horizontal; spacing = 8
        edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        label.font = ChromeTypography.font(12); label.isSelectable = true
        icon.image = NSImage(systemSymbolName: ErrorLook.iconSymbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: ErrorLook.iconPointSize, weight: .regular))
        icon.contentTintColor = .systemRed
        icon.setAccessibilityElement(false)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        addArrangedSubview(icon); icon.isHidden = true
        addArrangedSubview(label); isHidden = true
    }
    required init?(coder: NSCoder) { fatalError() }
    /// The message shown ("" when hidden) and the action buttons' titles.
    var message: String { isHidden ? "" : label.stringValue }
    var buttonTitles: [String] { arrangedSubviews.compactMap { ($0 as? NSButton)?.title } }
    /// The buttons stay in place but can no longer be pressed.
    func disableButtons() { arrangedSubviews.forEach { ($0 as? NSButton)?.isEnabled = false } }
    func disableButton(titled title: String) {
        arrangedSubviews.compactMap { $0 as? NSButton }.filter { $0.title == title }.forEach { $0.isEnabled = false }
    }
#if DEBUG
    var buttonsEnabled: [Bool] { arrangedSubviews.compactMap { ($0 as? NSButton)?.isEnabled } }
#endif
    /// True while a progress bar is shown.
    var isShowingProgress: Bool { !isHidden && bar != nil }
    /// The bar's value (nil = busy, no number).
    var progressFraction: Double? { bar?.fraction }

    /// A running task: the message and a small bar. A later `show` replaces it.
    func showProgress(_ text: String, fraction: Double?) {
        let isNew = bar == nil || isHidden
        if isNew {
            show(text)
            let indicator = ExactProgressBar()
            indicator.translatesAutoresizingMaskIntoConstraints = false
            indicator.widthAnchor.constraint(equalToConstant: 140).isActive = true
            addArrangedSubview(indicator)
            bar = indicator
        }
        label.stringValue = text
        guard let bar else { return }
        bar.set(fraction: fraction, label: text)
    }

    func show(_ text: String?, kind: Kind = .info, buttons: [(String, () -> Void)] = []) {
        for view in arrangedSubviews where view !== label && view !== icon { removeArrangedSubview(view); view.removeFromSuperview() }
        self.kind = kind
        icon.isHidden = kind != .error
        bar?.stopBusy(); bar = nil
        actions = []; label.stringValue = text ?? ""; isHidden = text == nil
        label.toolTip = text   // a one-line band cuts a long text in a narrow window
        for (title, body) in buttons {
            let action = Action(body); actions.append(action)
            let button = NSButton(title: title, target: action, action: #selector(Action.run))
            button.bezelStyle = .rounded; addArrangedSubview(button)
        }
        fitButtons()
        onVisibilityChanged?(isHidden)
    }
    /// In a narrow window the text needs the room: only the first and the last
    /// button stay (Undo is in the Edit menu too).
    static let narrowWidth: CGFloat = 600
    private func fitButtons() {
        let buttons = arrangedSubviews.compactMap { $0 as? NSButton }
        guard label.maximumNumberOfLines == 1, buttons.count > 2 else { return }
        for button in buttons.dropFirst().dropLast() { button.isHidden = bounds.width > 0 && bounds.width < Self.narrowWidth }
    }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        fitButtons()
    }

    private final class Action: NSObject {
        let body: () -> Void
        init(_ body: @escaping () -> Void) { self.body = body }
        @objc func run() { body() }
    }
}

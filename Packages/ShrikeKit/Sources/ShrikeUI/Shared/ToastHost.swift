//
//  ToastHost.swift
//  ShrikeUI
//
//  The one toast used by the viewer, the browser, compare and slideshow
//
//  * Ordinary toast: 32 pt high, width hugs text (160–480 pt), 12 pt side
//    padding, 8 pt before an action, capsule shape (glass in fullscreen).
//  * Transfer progress: solid radius-16 card, preferred width 280 pt, at
//    least 60 pt high, 16 pt side insets and a contained native progress bar.
//  * Durations: 1.2 s glyph-only, 2.5 s text, 4 s with an action button.
//    The timer pauses while the pointer is over the toast.
//  * A new toast replaces the current one at once (no stacking).
//  * Fade in 120 ms, fade out 200 ms. Fades are opacity-only, so Reduce
//    Motion needs no separate path.
//  * VoiceOver: every toast is announced (`.high` for errors, `.medium`
//    otherwise). The button is reachable with VoiceOver but is not in the
//    key loop — the image keeps focus.
//  * Hidden means gone: a hidden toast leaves the accessibility tree.
//

import AppKit
import ShrikeIO
import ShrikeCore

/// What a toast says and how long it stays.
public struct ToastContent: Equatable, Sendable {

    public enum Kind: Sendable, Equatable {
        /// A glyph or a very short flash (e.g. a rating mark). 1.2 s.
        case glyph
        /// Plain text. 2.5 s.
        case text
        /// A failure ("Couldn't …"). 2.5 s, announced with high priority.
        case error
    }

    public var message: String
    public var kind: Kind
    /// Title of the single action button ("Undo", "Show", "Revert").
    public var actionTitle: String?
    /// Completed-work fraction while a file operation runs. The progress card
    /// remains visible until its matching operation dismisses it.
    public var progress: Double?
    /// Group-level work can remain at zero during a filesystem call. Show
    /// native busy progress without inventing a nonzero completed fraction.
    public var progressIsIndeterminate = false
    /// Replaces the default duration (the Trash toast stays 6 s).
    public var customDuration: TimeInterval?
    /// VoiceOver label and tooltip of the action button, when they differ
    /// from its title and the message.
    public var actionAccessibilityLabel: String?
    public var actionTooltip: String?
    /// It says where a photo is now, in words or with a button that leads there.
    var saysWhere: Bool { actionTitle != nil || message.contains("Shrike's backups") }

    /// "Moved … to the Trash." with Undo: 6 s, "Undo  ·  ⌘Z" tooltip.
    public static func trashed(_ message: String) -> ToastContent {
        var content = ToastContent(message, actionTitle: "Undo")
        content.customDuration = 6.0
        content.actionAccessibilityLabel = "Undo move to Trash"
        content.actionTooltip = "Undo  ·  ⌘Z"
        return content
    }

    public init(_ message: String, kind: Kind = .text, actionTitle: String? = nil) {
        self.message = message
        self.kind = kind
        self.actionTitle = actionTitle
    }

    ///
    public var duration: TimeInterval {
        if let customDuration { return customDuration }
        if actionTitle != nil { return 4.0 }
        return kind == .glyph ? 1.2 : 2.5
    }

    /// Lines the message may use before the last one gets "…": an error may
    /// need its consequence sentence (backups, recovery), so up to 4; others 2;
    /// a progress card 1. The pill keeps its top edge and grows below it.
    static let plainMaxLines = 2
    static let errorMaxLines = 4
    public var maxLines: Int {
        if progress != nil { return 1 }
        return kind == .error ? Self.errorMaxLines : Self.plainMaxLines
    }

    /// The duration once the message is measured: an `.error` toast longer
    /// than two lines gets 6 s (it has more to read); `customDuration` wins.
    /// Also any toast of three sentences or more gets 6 s (one rule; the
    /// viewer's "no longer matches this edit" error is three sentences on
    /// two lines). `customDuration` still wins.
    public func duration(measuredLines: Int) -> TimeInterval {
        guard customDuration == nil, progress == nil, kind != .glyph else { return duration }
        if kind == .error, measuredLines > Self.plainMaxLines { return 6.0 }
        if Self.sentenceCount(message) >= 3 { return max(duration, 6.0) }
        return duration
    }

    /// Sentences: a ".", "!" or "?" followed by a space or the end ("a.jpg"
    /// and "Save Copy…" do not end one).
    static func sentenceCount(_ text: String) -> Int {
        let chars = Array(text)
        var count = 0
        for (i, c) in chars.enumerated() where c == "." || c == "!" || c == "?" {
            let atEnd = i + 1 == chars.count
            let next: Character = atEnd ? " " : chars[i + 1]
            guard next == " " || next == "\n" else { continue }
            if c == ".", i > 0, chars[i - 1] == "." { continue }
            count += 1
        }
        return count
    }

    public var announcementPriority: NSAccessibilityPriorityLevel {
        kind == .error ? .high : .medium
    }
}

/// Where the host sits in its container.
public enum ToastPlacement: Sendable {
    /// Viewer: top-centre, `max(120, safeAreaInsets.top + 48)` below the top.
    case viewer
    /// Browser: top-centre of the content area, as the viewer:
    /// clears the title bar and the full-screen menu-bar reveal.
    case browser

    /// Distance from the container's top edge.
    public func topOffset(safeAreaTop: CGFloat) -> CGFloat {
        switch self {
        case .viewer, .browser: return max(120, safeAreaTop + 48)
        }
    }
}

/// The toast's action. Its hit area is the full pill height and at least
/// `minWidth` wide, from the label's gap to the pill's trailing edge; the
/// title is drawn right-aligned with a 12 pt trailing inset.
@MainActor
final class ToastActionButton: NSButton {
    static let minWidth: CGFloat = 44
    static let trailingInset: CGFloat = 12
    /// Called when a real mouse press starts on the button.
    var onPress: (() -> Void)?

    override var acceptsFirstResponder: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private var titleAttributes: [NSAttributedString.Key: Any] {
        [.font: font ?? ChromeTypography.font(13, weight: .semibold),
         .foregroundColor: contentTintColor ?? ShrikeAccent.mark]
    }

    override var intrinsicContentSize: NSSize {
        let text = (title as NSString).size(withAttributes: titleAttributes)
        return NSSize(width: max(Self.minWidth, ceil(text.width) + Self.trailingInset),
                      height: NSView.noIntrinsicMetric)
    }

    override func mouseDown(with event: NSEvent) {
        onPress?()
        super.mouseDown(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        let text = title as NSString
        var attributes = titleAttributes
        if isHighlighted, let tint = contentTintColor {
            attributes[.foregroundColor] = tint.withAlphaComponent(0.6)
        }
        let size = text.size(withAttributes: attributes)
        let origin = NSPoint(x: bounds.maxX - Self.trailingInset - size.width,
                             y: bounds.midY - size.height / 2)
        text.draw(at: origin, withAttributes: attributes)
    }
}

@MainActor
public final class ToastHostView: HUDSurfaceView {

    public static let height: CGFloat = 32
    public static let progressHeight: CGFloat = 60
    static let progressWidth: CGFloat = 280
    public static let minWidth: CGFloat = 160
    public static let maxWidth: CGFloat = 480
    /// Longest message: two lines, then "…". The full text stays in the tooltip.
    static let maxLines = ToastContent.plainMaxLines
    /// Room for the text: the pill minus its 12 pt side padding.
    static let textWidth: CGFloat = maxWidth - 24
    static let fadeIn: TimeInterval = 0.12
    static let fadeOut: TimeInterval = 0.20
    /// Black 0.82 fill, 0.5 pt white 0.16 hairline, a tight shadow.
    static let pillStyle = SurfaceStyle(
        fill: NSColor.black.withAlphaComponent(0.82),
        hairline: NSColor.white.withAlphaComponent(0.16),
        hairlineWidth: 0.5,
        shadowOpacity: 0.25,
        shadowRadius: 3,
        shadowOffset: CGSize(width: 0, height: -1)
    )

    static let progressStyle = SurfaceStyle(
        fill: HUDGlass.opaqueSurfaceColor,
        hairline: NSColor.white.withAlphaComponent(0.16),
        hairlineWidth: 0.5,
        shadowOpacity: 0.25,
        shadowRadius: 3,
        shadowOffset: CGSize(width: 0, height: -1)
    )

    public let placement: ToastPlacement
    public private(set) var content: ToastContent?
    public var isShowing: Bool { content != nil }

    /// Test seam: VoiceOver announcements go through here.
    var announce: (String, NSAccessibilityPriorityLevel) -> Void = { text, priority in
        guard let target: Any = NSApp?.mainWindow ?? NSApp else { return }
        NSAccessibility.post(
            element: target,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: priority.rawValue,
            ]
        )
    }

    private let label = NSTextField(labelWithString: "")
    /// An error toast carries a warning icon before its text.
    private let errorIcon = NSImageView()
    private let button = ToastActionButton(title: "", target: nil, action: nil)
    private var action: (@MainActor () -> Void)?
    private var topConstraint: NSLayoutConstraint?
    private var buttonGap: NSLayoutConstraint?
    private var buttonCollapsed: NSLayoutConstraint?
    private var heightConstraint: NSLayoutConstraint?
    private var ordinaryHeightConstraints: [NSLayoutConstraint] = []
    private var labelCenterY: NSLayoutConstraint?
    private var labelLeading: NSLayoutConstraint?
    private var ordinaryWidthConstraints: [NSLayoutConstraint] = []
    private var progressConstraints: [NSLayoutConstraint] = []
    private var progressEdgeConstraints: [NSLayoutConstraint] = []
    private let progressBar = ExactProgressBar()

    // Timer that can pause on hover.
    private var remaining: TimeInterval = 0
    private var timerStarted: Date?
    private var dismissWork: DispatchWorkItem?
    private(set) var isPaused = false
    private var tracking: NSTrackingArea?
    /// Bumped by every `show`; a press that began on an older toast does not run the new one's action.
    private var showGeneration = 0
    private var pressGeneration: Int?
    /// The zoom HUD (or any view) the toast keeps below while it is visible.
    private weak var avoided: NSView?
    private var avoidGap: CGFloat = 12
    private var avoidConstraint: NSLayoutConstraint?
    /// Test seam: where the pointer is, in window coordinates.
    var pointerInWindowForTesting: NSPoint?

    public init(placement: ToastPlacement) {
        self.placement = placement
        super.init(frame: .zero)
        wantsLayer = true
        glassShape = .capsule   // full-screen viewer only
        // A flat pill, no wide soft halo.
        surfaceStyle = Self.pillStyle
        translatesAutoresizingMaskIntoConstraints = false

        label.font = ChromeTypography.font(13)
        label.textColor = .labelColor
        // Up to 2 lines, word wrap, the tail is cut (never the middle).
        label.lineBreakMode = .byWordWrapping
        label.maximumNumberOfLines = Self.maxLines
        label.cell?.truncatesLastVisibleLine = true
        label.cell?.isScrollable = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)

        errorIcon.image = NSImage(systemSymbolName: ToastErrorIcon.symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: ToastErrorIcon.pointSize, weight: .regular))
        errorIcon.contentTintColor = .systemOrange
        errorIcon.setAccessibilityElement(false)   // the message is read; the icon adds nothing
        errorIcon.isHidden = true
        errorIcon.translatesAutoresizingMaskIntoConstraints = false
        addSubview(errorIcon)
        NSLayoutConstraint.activate([
            errorIcon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            // Centred on the first text line (13 pt type, 16 pt line).
            errorIcon.centerYAnchor.constraint(equalTo: label.topAnchor, constant: 8),
        ])

        button.isBordered = false
        button.bezelStyle = .inline
        button.font = ChromeTypography.font(13, weight: .semibold)
        // Accent text on the dark pill, lightened for 4.5:1.
        button.contentTintColor = ShrikeAccent.mark
        button.refusesFirstResponder = true
        button.onPress = { [weak self] in
            guard let self else { return }
            self.pressGeneration = self.showGeneration
        }
        button.target = self
        button.action = #selector(performToastAction(_:))
        button.setContentCompressionResistancePriority(.required, for: .horizontal)
        button.setContentHuggingPriority(.required, for: .horizontal)
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)

        progressBar.onDarkSurface = true   // the progress card is dark in both appearances
        progressBar.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        addSubview(progressBar)

        let gap = button.leadingAnchor.constraint(equalTo: label.trailingAnchor, constant: 8)
        let collapsed = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12)
        buttonGap = gap
        buttonCollapsed = collapsed
        // 32 pt for one line; two lines grow the pill (label + 7 pt above and below).
        let height = heightAnchor.constraint(greaterThanOrEqualToConstant: Self.height)
        let heightPreferred = heightAnchor.constraint(equalToConstant: Self.height)
        heightPreferred.priority = .defaultLow
        let labelTop = label.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: 7)
        let labelBottom = label.bottomAnchor.constraint(lessThanOrEqualTo: bottomAnchor, constant: -7)
        ordinaryHeightConstraints = [height, heightPreferred, labelTop, labelBottom]
        let centerY = label.centerYAnchor.constraint(equalTo: centerYAnchor)
        heightConstraint = height
        labelCenterY = centerY
        let leading = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12)
        labelLeading = leading
        ordinaryWidthConstraints = [
            widthAnchor.constraint(greaterThanOrEqualToConstant: Self.minWidth),
            widthAnchor.constraint(lessThanOrEqualToConstant: Self.maxWidth),
        ]
        let preferredWidth = widthAnchor.constraint(equalToConstant: Self.progressWidth)
        preferredWidth.priority = .defaultHigh
        let minimumWidth = widthAnchor.constraint(greaterThanOrEqualToConstant: 240)
        minimumWidth.priority = NSLayoutConstraint.Priority(999)
        progressConstraints = [
            preferredWidth,
            minimumWidth,
            widthAnchor.constraint(lessThanOrEqualToConstant: 360),
            heightAnchor.constraint(greaterThanOrEqualToConstant: Self.progressHeight),
            label.topAnchor.constraint(equalTo: topAnchor, constant: 12),
            label.heightAnchor.constraint(greaterThanOrEqualToConstant: 18),
            progressBar.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 16),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -16),
            progressBar.heightAnchor.constraint(equalToConstant: 6),
            progressBar.topAnchor.constraint(equalTo: label.bottomAnchor, constant: 8),
            progressBar.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -16),
        ]
        NSLayoutConstraint.activate(ordinaryWidthConstraints)
        NSLayoutConstraint.activate([
            height, heightPreferred, labelTop, labelBottom,
            leading,
            centerY,
            button.trailingAnchor.constraint(equalTo: trailingAnchor),
            button.topAnchor.constraint(equalTo: topAnchor),
            button.bottomAnchor.constraint(equalTo: bottomAnchor),
            collapsed,
        ])

        alphaValue = 0
        isHidden = true
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    /// Adds the host to `container`, centred at the top per `placement`.
    public func install(in container: NSView) {
        container.addSubview(self)
        let top = topAnchor.constraint(equalTo: container.topAnchor,
                                       constant: placement.topOffset(safeAreaTop: 0))
        // Below required, so a `keepBelow` rule can push the toast down.
        top.priority = .defaultHigh
        topConstraint = top
        progressEdgeConstraints = [
            leadingAnchor.constraint(greaterThanOrEqualTo: container.leadingAnchor, constant: 16),
            trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -16),
        ]
        if content?.progress != nil { NSLayoutConstraint.activate(progressEdgeConstraints) }
        NSLayoutConstraint.activate([
            centerXAnchor.constraint(equalTo: container.centerXAnchor),
            top,
        ])
    }

    /// The toast never sits on `other` (e.g. the viewer's zoom HUD at the
    /// top centre): its top stays at least `gap` below `other`'s bottom.
    /// Both views must share a superview, and `install(in:)` must have run.
    public func keepBelow(_ other: NSView, gap: CGFloat = 12) {
        avoided = other
        avoidGap = gap
        avoidConstraint = topAnchor.constraint(greaterThanOrEqualTo: other.bottomAnchor, constant: gap)
        avoidConstraint?.isActive = false
        applyAvoidance()
    }

    /// The rule holds only while the other view is on screen:
    /// a hidden or faded zoom HUD must not move the toast between two shows.
    /// The other view's show / hide calls this. While a toast is on screen the
    /// change waits for the toast's end (or the next `show`): a toast that
    /// slides under a resting pointer is the miss to avoid,
    /// and that outweighs a HUD pulse (about 1 s) touching the toast.
    func refreshAvoidance() {
        if isShowing { return }
        applyAvoidance()
    }

    private func applyAvoidance() {
        guard let other = avoided, let constraint = avoidConstraint else { return }
        let visible = !other.isHidden && other.alphaValue > 0
        if constraint.isActive != visible { constraint.isActive = visible }
    }

#if DEBUG
    var avoidanceActiveForTesting: Bool { avoidConstraint?.isActive ?? false }
#endif

    // MARK: - Show / dismiss

    /// Identifies one presentation without keeping its host (or window) alive.
    typealias ProgressTicket = TransferProgressTicket

    func showProgress(_ content: ToastContent) -> ProgressTicket {
        precondition(content.progress != nil)
        show(content)
        return ProgressTicket(owner: self, generation: showGeneration)
    }

    func updateProgress(_ content: ToastContent, matching ticket: ProgressTicket) -> ProgressTicket? {
        guard ownsProgress(ticket) else { return nil }
        precondition(content.progress != nil)
        present(content, action: nil, continuingProgress: true)
        return ProgressTicket(owner: self, generation: showGeneration)
    }

    func ownsProgress(_ ticket: ProgressTicket) -> Bool {
        ticket.owner === self && ticket.generation == showGeneration && content?.progress != nil
    }

    /// Completion of older work must not hide a newer notice or progress owner.
    func dismissProgress(matching ticket: ProgressTicket) {
        guard ownsProgress(ticket) else { return }
        dismiss()
    }

    /// Errors that a newer toast covered before their time was over. They come
    /// back after it, the oldest first.
    private var unread: [(message: String, saysWhere: Bool, inTrash: [URL], show: @MainActor () -> Void)] = []
    /// The photos of which the toast on the screen says that they are in the Trash. Set it after `show`.
    var inTrash: [URL] = []

    /// Call after the photos of `result` were told as put back: that they are in the Trash is not said again.
    func arePutBack(_ result: RestoreResult) {
        for index in unread.indices.reversed() where !unread[index].inTrash.isEmpty {
            unread[index].inTrash.removeAll { url in result.photos.contains { $0.source.primary == url } }
            if unread[index].inTrash.isEmpty { unread.remove(at: index) }
        }
    }

    private func keepIfUnread(before next: ToastContent) {
        defer { inTrash = [] }
        if let again = unread.firstIndex(where: { $0.message == next.message }) { unread.remove(at: again) }
        guard let content, content.kind == .error, content.message != next.message else { return }
        let left = timerStarted.map { remaining - Date().timeIntervalSince($0) } ?? remaining
        guard left > 0.3 else { return }
        // Something else can be undone by then.
        let isUndo = content.actionTitle == "Undo", action = action, photos = inTrash
        unread.append((content.message, !isUndo && content.saysWhere, photos, { [weak self] in
            if isUndo { self?.showWithoutButton(content) } else { self?.show(content, action: action) }
            self?.inTrash = photos
        }))
    }

    /// Shows `content`, replacing whatever toast is on screen. An error that
    /// was not read yet comes back after it.
    public func show(_ content: ToastContent, action: (@MainActor () -> Void)? = nil) {
        present(content, action: action, continuingProgress: false)
    }

    private func present(_ content: ToastContent, action: (@MainActor () -> Void)?,
                         continuingProgress: Bool) {
        if !continuingProgress { keepIfUnread(before: content) }
        cancelTimer()
        showGeneration &+= 1
        if !isShowing { applyAvoidance() }
        // A progress update of the same toast is not spoken again.
        let continuing = continuingProgress && self.content?.progress != nil && content.progress != nil
        self.content = content
        self.action = content.actionTitle == nil ? nil : action

        label.stringValue = content.message
        label.toolTip = content.message
        if let title = content.actionTitle {
            button.title = title
            button.isHidden = false
            button.setAccessibilityLabel(content.actionAccessibilityLabel ?? title)
            button.toolTip = content.actionTooltip ?? content.message
            buttonCollapsed?.isActive = false
            buttonGap?.isActive = true
        } else {
            button.isHidden = true
            buttonGap?.isActive = false
            buttonCollapsed?.isActive = true
        }
        // Wrap width = the text room minus the action button, if any.
        label.preferredMaxLayoutWidth = ToastTextFit.wrapWidth(
            actionWidth: content.actionTitle == nil ? nil : button.intrinsicContentSize.width,
            showsIcon: ToastErrorIcon.shows(for: content))

        configureProgressPresentation(content)

        if let superview {
            topConstraint?.constant = placement.topOffset(safeAreaTop: superview.safeAreaInsets.top)
        }

        isHidden = false
        setAccessibilityElement(true)
        setAccessibilityLabel(content.message)
        if continuing {
            // A stream update is not a fresh reveal. Keep the owned card fully
            // readable even when updates arrive during its first fade.
            layer?.removeAnimation(forKey: "opacity")
            alphaValue = 1
        } else {
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = Self.fadeIn
                animator().alphaValue = 1
            }
        }
        if !continuing {
            announce(content.message, content.announcementPriority)
        }

        // A long error toast stays 6 s (one rule, ToastContent.duration(measuredLines:)).
        remaining = content.customDuration == nil && content.kind != .glyph && content.progress == nil
            ? content.duration(measuredLines: content.kind == .error
                ? ToastTextFit.lineCount(content.message, width: label.preferredMaxLayoutWidth) : 1)
            : content.duration
        isPaused = false
        if content.progress == nil { startTimer() }
        // `mouseEntered` is not sent for a pointer that already rests inside
        // the new toast, so the 6 s clock would run under the Undo button.
        superview?.layoutSubtreeIfNeeded()
        if pointerIsInside { pauseTimer() }
    }

    private func configureProgressPresentation(_ content: ToastContent) {
        let isProgress = content.progress != nil
        NSLayoutConstraint.deactivate(progressConstraints + progressEdgeConstraints + ordinaryWidthConstraints)
        if isProgress { NSLayoutConstraint.deactivate(ordinaryHeightConstraints) }
        else { NSLayoutConstraint.activate(ordinaryHeightConstraints) }
        label.maximumNumberOfLines = content.maxLines
        if isProgress {
            label.lineBreakMode = .byTruncatingMiddle
        } else {
            // Word wrap, 2 lines, then the LAST line gets the "…" (never the middle).
            // (A truncating line-break mode would switch wrapping off.)
            label.lineBreakMode = .byWordWrapping
            label.cell?.truncatesLastVisibleLine = true
            label.cell?.isScrollable = false
        }
        labelCenterY?.isActive = !isProgress
        let showsIcon = ToastErrorIcon.shows(for: content)
        errorIcon.isHidden = !showsIcon
        labelLeading?.constant = isProgress ? 16 : 12 + (showsIcon ? ToastErrorIcon.textInset : 0)
        buttonCollapsed?.constant = isProgress ? -16 : -12
        label.font = ChromeTypography.font(13, weight: isProgress ? .semibold : .regular)
        label.textColor = isProgress ? .white : .labelColor
        label.setContentCompressionResistancePriority(isProgress ? .required : .defaultHigh, for: .vertical)
        glassShape = isProgress ? .panel : .capsule
        usesOpaqueFill = isProgress
        surfaceStyle = isProgress ? Self.progressStyle : Self.pillStyle
        if isProgress {
            NSLayoutConstraint.activate(progressConstraints + progressEdgeConstraints)
            // The value is drawn at once, in step with the "n of N" text.
            progressBar.set(fraction: content.progressIsIndeterminate ? nil : (content.progress ?? 0),
                            label: content.message)
            progressBar.isHidden = false
        } else {
            NSLayoutConstraint.activate(ordinaryWidthConstraints)
            progressBar.stopBusy()
            progressBar.isHidden = true
        }
    }

    override var increasedContrastBorderColor: NSColor? {
        content?.progress != nil ? NSColor.white.withAlphaComponent(0.35) : nil
    }

    private var pointerIsInside: Bool {
        guard let window else { return false }
        let inWindow = pointerInWindowForTesting ?? window.mouseLocationOutsideOfEventStream
        return bounds.contains(convert(inWindow, from: nil))
    }

    /// Hides the toast only while it is still the one shown as `generation`.
    func dismiss(ifShowing generation: Int) {
        guard generation == showGeneration, let content else { return }
        // An error stays until it is read, without the button.
        if content.kind == .error { return showWithoutButton(content) }
        dismiss()
    }

    /// Errors that wait are about the old folder. Only those that say where a
    /// photo is still count, by their words or by their button.
    func showsAnotherFolder() {
        unread = unread.filter(\.saysWhere)
    }

    private func showWithoutButton(_ content: ToastContent) {
        var words = content
        words.actionTitle = nil
        show(words)
    }
    /// Counts every toast shown; pairs with `dismiss(ifShowing:)`.
    var shownGeneration: Int { showGeneration }

    /// Convenience for plain text.
    public func show(_ message: String) {
        show(ToastContent(message))
    }

    public func dismiss(animated: Bool = true) {
        cancelTimer()
        progressBar.stopBusy()
        content = nil
        action = nil
        setAccessibilityElement(false)
        applyAvoidance()
        if !unread.isEmpty { return unread.removeFirst().show() }
        guard animated else {
            alphaValue = 0
            isHidden = true
            return
        }
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = Self.fadeOut
            animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.content == nil else { return }
                self.isHidden = true
            }
        })
    }

    /// Runs the toast's action (the Undo button, or ⌘Z's twin) and hides it.
    @objc func performToastAction(_ sender: Any?) {
        // A press that began on an earlier toast must not run this one's action.
        if let started = pressGeneration, started != showGeneration {
            pressGeneration = nil
            return
        }
        pressGeneration = nil
        let run = action
        // Not user visible: tells "hit but not run" from "not hit" in Instruments.
        ShrikeSignposts.browser.event("toast.undo", run == nil ? "no action" : "run")
        dismiss()
        run?()
    }

#if DEBUG
    /// Test seam: the press that began on toast `generation`.
    func beginPressForTesting() { pressGeneration = showGeneration }

    /// Test seam: the action button.
    var actionButtonForTesting: NSButton { button }
    var labelForTesting: NSTextField { label }
    var progressBarForTesting: ExactProgressBar { progressBar }

    /// Test seam: the button's title when visible.
    var actionTitleForTesting: String? { button.isHidden ? nil : button.title }
#endif

    // MARK: - Timer

    private func startTimer() {
        timerStarted = Date()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.dismiss() }
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + remaining, execute: work)
    }

    private func cancelTimer() {
        dismissWork?.cancel()
        dismissWork = nil
        timerStarted = nil
    }

#if DEBUG
    /// Test seam: the time of the toast is over.
    func endClockForTesting() {
        cancelTimer()
        remaining = 0
        timerStarted = .distantPast
    }
#endif

    /// Pointer over the toast: stop the clock.
    func pauseTimer() {
        guard isShowing, !isPaused, let started = timerStarted else { return }
        remaining = max(0.5, remaining - Date().timeIntervalSince(started))
        cancelTimer()
        isPaused = true
    }

    /// Pointer left: continue with the time that was left.
    func resumeTimer() {
        guard isShowing, isPaused else { return }
        isPaused = false
        startTimer()
    }

    public override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect, .assumeInside],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    /// Switching to another app while the pointer rests on the toast sends no
    /// `mouseExited`; the clock would stay stopped. Losing focus resumes it.
    public override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self, name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        guard let window else { return }
        NotificationCenter.default.addObserver(self, selector: #selector(focusLeft(_:)),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(focusLeft(_:)),
                                               name: NSWindow.didResignKeyNotification, object: window)
    }

    @objc private func focusLeft(_ note: Notification) { resumeTimer() }

    public override func mouseEntered(with event: NSEvent) { pauseTimer() }
    public override func mouseExited(with event: NSEvent) { resumeTimer() }

    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // Clicks on the toast body must not fall through to the canvas.
    public override func hitTest(_ point: NSPoint) -> NSView? {
        isShowing ? super.hitTest(point) : nil
    }
}

/// Identifies one progress presentation without keeping its owner (a toast
/// host, or the Browser's notice band) alive.
struct TransferProgressTicket {
    weak var owner: AnyObject?
    let generation: Int
}

/// The warning icon of an error toast. Pure rule.
enum ToastErrorIcon {
    static let symbolName = "exclamationmark.triangle.fill"
    static let pointSize: CGFloat = 12
    /// Icon width plus the 6 pt gap before the text.
    static let textInset: CGFloat = 18
    /// Error toasts only; a progress card never shows it.
    static func shows(for content: ToastContent) -> Bool {
        content.kind == .error && content.progress == nil
    }
}

/// How much toast text fits: measured with a label cell set
/// up as the toast's (13 pt, word wrap) at the toast's wrap width, not
/// estimated in characters.
@MainActor
enum ToastTextFit {
    /// The wrap width the host uses: the text room minus the action button
    /// (and its 8 pt gap) and the error icon.
    static func wrapWidth(actionWidth: CGFloat?, showsIcon: Bool) -> CGFloat {
        ToastHostView.textWidth - (actionWidth.map { $0 + 8 } ?? 0) - (showsIcon ? ToastErrorIcon.textInset : 0)
    }

    private static let cell: NSTextFieldCell = {
        let field = NSTextField(wrappingLabelWithString: "")
        field.font = ChromeTypography.font(13)
        field.lineBreakMode = .byWordWrapping
        field.maximumNumberOfLines = 0
        return field.cell as? NSTextFieldCell ?? NSTextFieldCell()
    }()

    /// Lines `text` takes at `width`.
    static func lineCount(_ text: String, width: CGFloat) -> Int {
        guard !text.isEmpty, width > 0 else { return 0 }
        cell.stringValue = "M"
        let one = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height
        cell.stringValue = text
        let all = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 10_000)).height
        guard one > 0 else { return 1 }
        return max(1, Int((all / one).rounded()))
    }

    /// `text` fits in `lines` lines of a toast of `kind` with no action button.
    static func fits(_ text: String, lines: Int, kind: ToastContent.Kind) -> Bool {
        let width = wrapWidth(actionWidth: nil, showsIcon: kind == .error)
        return lineCount(text, width: width) <= lines
    }
}

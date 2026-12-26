//
//  InspectorPanel.swift
//  ShrikeUI
//
//  Right-side inspector panel. Content is SwiftUI in an NSHostingView:
//  it's a forms-like layout, a good fit for SwiftUI.
//
//  v1 scope: renders filename / dimensions / file size / color space / camera
//  block (read from the CGImage + URL). The Histogram band is the shared
//  `HistogramPlotView`.
//
//  A header row ("Inspector") carries the pin glyph at its
//  trailing end. The content scrolls below the header.
//

import AppKit
import SwiftUI
import CoreGraphics
import ImageIO
import ShrikeCore
import UniformTypeIdentifiers

@MainActor
final class InspectorPanel: HUDSurfaceView {

    /// Built the first time the panel shows: the
    /// full-screen inspector is hidden at launch, and its SwiftUI host
    /// cost layout time on every new viewer.
    private var hostingView: NSHostingView<InspectorContent>?
    /// Shared with the windowed inspector (one model, each
    /// host builds its own views).
    let viewModel: InspectorViewModel
    /// No header (EXIF) read until an inspector has been shown once
    /// (nothing extra on the first-pixel path).
    var headerReadsEnabled = false {
        didSet { if headerReadsEnabled && !oldValue { applyURL(pendingURL) } }
    }
    private var pendingURL: URL?

    override var isHidden: Bool {
        didSet {
            if !isHidden {
                installHostingViewIfNeeded()
                headerReadsEnabled = true
            }
        }
    }

    // Pin glyph moved to shared PinCornerOverlay at top-right.
    // The old LEFT-edge 20 pt pin strip is removed; its column is reclaimed
    // for content.
    private let pinOverlay: PinCornerOverlay

    /// Fired when the user clicks the pin glyph in fullscreen mode.
    var onTogglePin: (() -> Void)?

    private(set) var pinned: Bool = false

    /// The panel is as tall as its content
    /// (header + measured content), unless the host's top and bottom
    /// constraints leave less room (then the content scrolls). Weaker
    /// than the host's "bottom <= limit" constraint; before the first
    /// measurement it is huge, so the panel simply fills the room.
    static let unmeasuredHeight: CGFloat = 10_000
    private var preferredHeight: NSLayoutConstraint?
    /// Height wanted by the content, header included (nil: not measured).
    private(set) var measuredHeight: CGFloat?

    init() {
        let vm = InspectorViewModel()
        self.viewModel = vm
        self.pinOverlay = PinCornerOverlay(
            identifierSuffix: "inspector",
            panelName: "Info",
            appearance: .fullscreenHUD
        )

        super.init(frame: .zero)
        wantsLayer = true

        setupPinOverlay()
        vm.actions = InspectorActions(
            rate: { [weak self] in self?.onRate?($0) },
            toggleFlag: { [weak self] in self?.onToggleFlag?() },
            removeTag: { [weak self] in self?.onRemoveTag?($0) },
            addTag: { [weak self] in
                guard let self else { return }
                self.onAddTag?(self.viewModel.tagsAnchor ?? self)
            },
            revert: { [weak self] in self?.onRevert?() }
        )
        let preferred = heightAnchor.constraint(equalToConstant: Self.unmeasuredHeight)
        preferred.priority = NSLayoutConstraint.Priority(250)
        preferred.isActive = true
        preferredHeight = preferred
        vm.onContentHeight = { [weak self] height in
            // Called inside a SwiftUI update: change the constraint on
            // the next main-queue turn, never inside the layout pass.
            Task { @MainActor [weak self] in self?.applyContentHeight(height) }
        }
    }

    /// Test seam and the real path: set the wanted height from a measured
    /// content height.
    func applyContentHeight(_ height: CGFloat) {
        guard height > 0 else { return }
        let total = (Self.headerHeight + height).rounded(.up)
        measuredHeight = total
        if preferredHeight?.constant != total { preferredHeight?.constant = total }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Header row: the title and, at its trailing end,
    /// the pin glyph.
    static let headerHeight: CGFloat = 36
    private let headerRow = NSView()
    private let headerTitle = NSTextField(labelWithString: "Info")

    private func setupPinOverlay() {
        headerRow.translatesAutoresizingMaskIntoConstraints = false
        headerRow.appearance = NSAppearance(named: .darkAqua)
        addSubview(headerRow)
        headerTitle.font = ChromeTypography.font(13, weight: .semibold)
        headerTitle.textColor = .secondaryLabelColor
        headerTitle.translatesAutoresizingMaskIntoConstraints = false
        headerTitle.setAccessibilityRole(.staticText)
        headerRow.addSubview(headerTitle)
        pinOverlay.translatesAutoresizingMaskIntoConstraints = false
        pinOverlay.delegate = self
        headerRow.addSubview(pinOverlay)
        NSLayoutConstraint.activate([
            headerRow.topAnchor.constraint(equalTo: topAnchor),
            headerRow.leadingAnchor.constraint(equalTo: leadingAnchor),
            headerRow.trailingAnchor.constraint(equalTo: trailingAnchor),
            headerRow.heightAnchor.constraint(equalToConstant: Self.headerHeight),
            headerTitle.leadingAnchor.constraint(equalTo: headerRow.leadingAnchor, constant: 16),
            headerTitle.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            headerTitle.trailingAnchor.constraint(lessThanOrEqualTo: pinOverlay.leadingAnchor, constant: -8),
            pinOverlay.trailingAnchor.constraint(equalTo: headerRow.trailingAnchor, constant: -8),
            pinOverlay.centerYAnchor.constraint(equalTo: headerRow.centerYAnchor),
            pinOverlay.widthAnchor.constraint(equalToConstant: PinCornerOverlay.hitSize),
            pinOverlay.heightAnchor.constraint(equalToConstant: PinCornerOverlay.hitSize),
        ])
    }

    @discardableResult
    private func installHostingViewIfNeeded() -> NSHostingView<InspectorContent> {
        if let hostingView { return hostingView }
        let hostingView = NSHostingView(rootView: InspectorContent(model: viewModel))
        self.hostingView = hostingView
        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.sizingOptions = []
        addSubview(hostingView, positioned: .below, relativeTo: headerRow)

        // The content sits below the header row.
        NSLayoutConstraint.activate([
            hostingView.topAnchor.constraint(equalTo: headerRow.bottomAnchor),
            hostingView.bottomAnchor.constraint(equalTo: bottomAnchor),
            hostingView.leadingAnchor.constraint(equalTo: leadingAnchor),
            hostingView.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        return hostingView
    }

#if DEBUG
    /// Test seam — the header row's frame in panel coordinates.
    internal var headerFrameForTesting: NSRect { layoutSubtreeIfNeeded(); return headerRow.frame }
#endif

    func setPinned(_ flag: Bool) {
        pinned = flag
        pinOverlay.setPinned(flag)
    }

    // Called by ViewerContentView when a new image becomes current.
    // MARK: - Actions (Culling and Edits rows)

    /// A star was clicked (0 = the "Clear" link).
    var onRate: ((Int) -> Void)?
    /// The Flag checkbox was clicked.
    var onToggleFlag: (() -> Void)?
    /// A tag chip's ⓧ.
    var onRemoveTag: ((String) -> Void)?
    /// The "+" chip: open the Tags popover on the Tags row.
    var onAddTag: ((NSView) -> Void)?
    /// "Revert to Original…".
    var onRevert: (() -> Void)?

    // Called by ViewerContentView when a new image becomes current.
    func updatePlaceholder(index: Int, total: Int, image: CGImage) {
        updateIndexSummary(index: index, total: total)
    }

#if DEBUG
    /// Test seam: the "n of N" line.
    var indexSummaryForTesting: String { viewModel.indexSummary }
#endif

    func updateIndexSummary(index: Int, total: Int) {
        let text = "\((index + 1).formatted(.number)) of \(total.formatted(.number))"
        if viewModel.indexSummary != text { viewModel.indexSummary = text }
    }

    /// The displayed file changed: File rows at once, then the header
    /// (`PhotoInfo`, off the main thread; the newest file wins).
    func updateForURL(_ url: URL?) {
        pendingURL = url
        guard headerReadsEnabled else { return }
        applyURL(url)
    }

    /// The shown file changed on disk (rotate, save, watcher): the File
    /// rows (size, dimensions) are read again.
    func reloadFileFacts() {
        guard let url = viewModel.url ?? pendingURL else { return }
        pendingURL = url
        // The listing's values are older than this change.
        listingFacts[url] = nil
        changedSinceListing.insert(url)
        guard headerReadsEnabled else { viewModel.url = nil; return }
        // The old rows stay until the new ones are read: no blank frame.
        infoTask?.cancel()
        readInfo(url)
    }

    private func applyURL(_ url: URL?) {
        guard url != viewModel.url else { return }
        viewModel.url = url
        infoTask?.cancel()
        infoLanded = false
        heldOriginal = nil
        guard let url else {
            endStaleLimit()
            blanked = false
            editsOld = false
            viewModel.facts = InspectorFacts()
            viewModel.originalKeptSince = nil
            viewModel.originalStale = false
            return
        }
        editsOld = viewModel.originalKeptSince != nil
        // No disk call on the next/prev path. With no rows yet, those the
        // Browser's listing knows are filled now. Rows of another photo stay
        // until the header is read, so the panel does not shrink and grow;
        // after `staleLimit` what is not known goes blank.
        if viewModel.facts.file.isEmpty {
            viewModel.facts = Self.knownFacts(url: url, listingFacts[url])
        } else if blanked {
            blankOldValues()
        } else if staleTask == nil {
            // Not started again by each photo: a held key must not put it off.
            staleTask = Task { [weak self, staleLimit] in
                try? await Task.sleep(for: staleLimit)
                guard !Task.isCancelled, let self else { return }
                self.staleTask = nil
                self.blanked = !self.infoLanded
                self.blankOldValues()
            }
        }
        readInfo(url)
    }

    /// Runs while rows or the Edits line of another photo are on screen.
    private var staleTask: Task<Void, Never>?
    /// `staleLimit` has passed and the shown photo is still not read.
    private var blanked = false
    /// The Edits line on screen is another photo's.
    private var editsOld = false
    /// The shown photo's Edits answer, waiting for its rows: one change.
    private var heldOriginal: (available: Bool, text: String?)?

    private func endStaleLimit() {
        staleTask?.cancel()
        staleTask = nil
    }

    /// The rows keep their place; only what the listing knows of the shown
    /// photo is filled in.
    private func blankOldValues() {
        if !infoLanded, let url = viewModel.url {
            let known = Self.knownFacts(url: url, listingFacts[url]).file
            var facts = viewModel.facts
            for i in facts.file.indices {
                let label = facts.file[i].label
                if let row = known.first(where: { $0.label == label && $0.value != InspectorRows.emptyValue }) {
                    facts.file[i] = row
                } else {
                    facts.file[i].hidden = true
                }
            }
            for i in facts.capture.indices { facts.capture[i].hidden = true }
            facts.coordinate = nil   // the Location line goes unseen with it
            viewModel.facts = facts
        }
        if let held = heldOriginal {
            showOriginal(held)
        } else if editsOld {
            viewModel.originalStale = true
            viewModel.originalAvailable = false
        }
    }

    /// What the paired Browser's listing knows of each photo (size, date,
    /// type, pixel size when known), keyed by file. Empty for a viewer
    /// opened from Finder.
    private var listingFacts: [URL: InspectorFileInput] = [:]
    /// The header read of the shown file has landed.
    private var infoLanded = false

    /// Bumped by every new listing; a late full walk of an older one is dropped.
    private var listingGeneration = 0
    /// Files changed on disk since the listing was taken: its values for them are old.
    private var changedSinceListing: Set<URL> = []

    /// The rest of the listing (`setListingFacts` had the first photo's facts),
    /// when it belongs to the same listing.
    func addListingFacts(_ facts: [URL: InspectorFileInput], generation: Int) {
        guard generation == listingGeneration else { return }
        let current = listingFacts
        let known = facts.filter { !changedSinceListing.contains($0.key) }
        // The shown photo's rows are rewritten only if they were not known yet (no repaint of equal rows).
        let shownKnown = viewModel.url.map { current[$0] != nil } ?? true
        if shownKnown { listingFacts = known.merging(current) { _, now in now }; return }
        setListingFactsKeepingGeneration(known.merging(current) { _, now in now })
    }

    @discardableResult
    func setListingFacts(_ facts: [URL: InspectorFileInput]) -> Int {
        listingGeneration &+= 1
        changedSinceListing = []
        setListingFactsKeepingGeneration(facts)
        return listingGeneration
    }

    private func setListingFactsKeepingGeneration(_ facts: [URL: InspectorFileInput]) {
        listingFacts = facts
        // A new viewer shows its first photo before the listing arrives.
        if let url = viewModel.url, !infoLanded {
            if blanked {
                blankOldValues()
            } else if staleTask == nil, let known = facts[url] {
                viewModel.facts = Self.knownFacts(url: url, known)
            }
        }
    }

    private static func knownFacts(url: URL, _ known: InspectorFileInput?) -> InspectorFacts {
        guard var input = known else {
            return InspectorRows.facts(url: url, fileSize: nil, info: nil, modified: nil, type: nil)
        }
        var facts = InspectorFacts()
        let folder = url.deletingLastPathComponent().lastPathComponent
        input.folder = folder.isEmpty ? nil : folder
        input.type = input.type ?? UTType(filenameExtension: url.pathExtension)
        facts.file = InspectorRows.fileRows(input)
        return facts
    }

    nonisolated private static func fileStat(_ url: URL) -> (size: Int64?, modified: Date?, type: UTType?) {
        // A URL value caches resource values; a file rewritten by another app
        // would keep its old size here.
        let fresh = URL(fileURLWithPath: url.path)
        let values = try? fresh.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .contentTypeKey])
        return (values?.fileSize.map { Int64($0) }, values?.contentModificationDate, values?.contentType)
    }

    private func readInfo(_ url: URL) {
#if DEBUG
        let gate = readGateForTesting
#endif
        infoTask = Task { [weak self] in
#if DEBUG
            await gate?(url)
#endif
            let stat = await Task.detached(priority: .userInitiated) { Self.fileStat(url) }.value
            let info = try? await PhotoInfo.read(url)
            guard !Task.isCancelled, let self, self.viewModel.url == url else { return }
            self.infoLanded = true
            self.blanked = false
            if let held = self.heldOriginal { self.showOriginal(held) }
            if !self.editsOld { self.endStaleLimit() }
            self.viewModel.facts = InspectorRows.facts(url: url, fileSize: stat.size, info: info,
                                                       modified: stat.modified, type: stat.type)
        }
    }

    /// "Also: DSC_0042.ORF (24.1 MB)" under the name, for groups.
    func updateAlsoLine(_ line: String?) {
        if viewModel.alsoLine != line { viewModel.alsoLine = line }
    }

#if DEBUG
    /// Rating, flag, tags and the edited state of the displayed item.
    /// Histogram band (248 × 96).
    /// Test seam: the Histogram section is drawn.
    var histogramSectionShownForTesting: Bool { viewModel.histogramVisible }
#endif

    func updateHistogramVisible(_ visible: Bool) {
        if viewModel.histogramVisible != visible { viewModel.histogramVisible = visible }
    }

    func updateHistogram(_ state: HistogramDisplayState) {
        if viewModel.histogram != state { viewModel.histogram = state }
    }

    func updateMarks(_ marks: PillMarks) {
        if viewModel.marks != marks { viewModel.marks = marks }
    }

    /// When the displayed file has a Shrike edit: the date of the kept
    /// original ("Original kept since 25 Sep 2026"); nil hides the row.
    /// `backupExpected`: an edit was saved before, so a missing original is
    /// worth saying. A never-edited photo shows no Edits row at all.
    func updateOriginalDate(_ date: Date?, backupExpected: Bool = true) {
        let text = date.map { "Original backup available · " + InspectorRows.originalKept(since: $0) }
            ?? (backupExpected ? "Original backup unavailable" : nil)
        editsOld = false
        if !infoLanded, !blanked, staleTask != nil {
            heldOriginal = (date != nil, text)
            return
        }
        showOriginal((date != nil, text))
        if infoLanded { endStaleLimit() }
    }

    private func showOriginal(_ original: (available: Bool, text: String?)) {
        heldOriginal = nil
        viewModel.originalStale = false
        viewModel.originalAvailable = original.available
        viewModel.originalKeptSince = original.text
    }

    private var infoTask: Task<Void, Never>?
    /// How long another photo's rows may stand under the new name.
    var staleLimit: Duration = .milliseconds(200)
#if DEBUG
    /// Test seam: stands for a slow header read.
    var readGateForTesting: (@Sendable (URL) async -> Void)?
#endif

    // MARK: - Test seams

#if DEBUG
    /// Replacement — exposes the corner overlay so overlap
    /// tests can assert its top-right placement and that it doesn't
    /// overlap the content bounds (rounded rect, 20×20 at 8 pt inset).
    var pinOverlayForTesting: PinCornerOverlay { pinOverlay }

    /// Exposes the content hosting view for overlap assertions (builds
    /// it if the panel has not shown yet).
    var contentViewForTesting: NSView { installHostingViewIfNeeded() }

    /// The SwiftUI host exists (it is built on the first show).
    var hostingViewBuiltForTesting: Bool { hostingView != nil }

    /// The rows on screen (tests).
    var modelForTesting: InspectorViewModel { viewModel }
#endif

#if DEBUG
    /// Waits for the header read of the current file (tests).
    func waitForInfo() async { await infoTask?.value }
#endif
}

// MARK: - PinCornerOverlayDelegate

extension InspectorPanel: PinCornerOverlayDelegate {
    func pinCornerOverlayDidToggle(_ overlay: PinCornerOverlay) {
        onTogglePin?()
    }
}

// MARK: - SwiftUI content

@MainActor
final class InspectorViewModel: ObservableObject {
    @Published var url: URL?
    @Published var indexSummary: String = ""
    @Published var alsoLine: String?
    @Published var facts = InspectorFacts()
    @Published var marks = PillMarks()
    @Published var originalAvailable = false
    @Published var originalKeptSince: String?
    /// The Edits line is another photo's: unseen until this one's answer.
    /// Every change of it comes with a published write.
    var originalStale = false
    @Published var histogram = HistogramDisplayState()
    /// The one histogram setting (⌃H / View menu / toolbar): off hides this
    /// section as well as the floating overlay.
    @Published var histogramVisible = Prefs.viewerHistogramVisible

    /// Height of the scrolled content (padding included), reported by the
    /// SwiftUI content after every layout. Not `@Published`: it feeds an
    /// AppKit constraint, never a SwiftUI update.
    var contentHeight: CGFloat = 0
    var onContentHeight: ((CGFloat) -> Void)?

    /// The Tags row's AppKit view (the popover anchors on it).
    weak var tagsAnchor: NSView?
    var actions = InspectorActions()
}

/// Closures the SwiftUI rows call; set by `InspectorPanel`.
@MainActor
struct InspectorActions {
    var rate: (Int) -> Void = { _ in }
    var toggleFlag: () -> Void = {}
    var removeTag: (String) -> Void = { _ in }
    var addTag: () -> Void = {}
    var revert: () -> Void = {}
}

struct InspectorContentHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct InspectorContent: View {
    @ObservedObject var model: InspectorViewModel
    @State private var compact = false

    var body: some View {
        InspectorCompactReader { isCompact in
            content.onAppear { compact = isCompact }
                .onChange(of: isCompact) { _, new in compact = new }
        }
    }

    private var content: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let url = model.url {
                    InspectorTitleBlock(name: url.lastPathComponent, also: model.alsoLine)
                }
                if !model.indexSummary.isEmpty {
                    Text(model.indexSummary)
                        .font(.system(size: InspectorStyle.smallFontSize))
                        .foregroundStyle(.secondary)
                }

                section("File", rows: model.facts.file)
                if !model.facts.capture.isEmpty {
                    section("Capture", rows: model.facts.capture)
                }
                if let location = model.facts.location {
                    section("Location", rows: [InspectorRow("", location)], hidden: model.facts.coordinate == nil)
                    if let url = model.url {
                        // Off, not gone, while the values are blank: the height holds.
                        Button(ShowInMaps.linkTitle) {
                            if let coordinate = model.facts.coordinate { ShowInMaps.open(coordinate, file: url) }
                        }
                        .buttonStyle(.link)
                        .controlSize(.small)
                        .disabled(model.facts.coordinate == nil)
                    }
                }
                if model.url != nil {
                    cullingSection
                }
                if let since = model.originalKeptSince {
                    VStack(alignment: .leading, spacing: 6) {
                        header("Edits")
                        Text(since)
                            .font(.system(size: InspectorStyle.smallFontSize))
                            .foregroundStyle(.secondary)
                            .opacity(model.originalStale ? 0 : 1)
                            .accessibilityHidden(model.originalStale)
                        Button("Revert to Original…") { model.actions.revert() }
                            .disabled(!model.originalAvailable)
                            .controlSize(.small)
                    }
                }

                if model.histogramVisible {
                VStack(alignment: .leading, spacing: 6) {
                    header("Histogram")
                    // As wide as the column (248 pt at the
                    // 280 pt default); a fixed 248 made the content 280 pt
                    // wide, so a narrower column clipped it on the left.
                    HistogramBand(state: model.histogram)
                        .frame(maxWidth: .infinity)
                        .frame(height: 96)
                }
                }

                Spacer(minLength: 0)
            }
            .padding(14)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: InspectorContentHeightKey.self, value: proxy.size.height)
            })
        }
        .onPreferenceChange(InspectorContentHeightKey.self) { height in
            model.contentHeight = height
            model.onContentHeight?(height)
        }
        .tint(ShrikeAccent.markColor)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Info panel")
        .frame(minWidth: ViewerSplitController.inspectorMinimumWidth, idealWidth: 280)
        .background(Color.clear)
    }

    private var cullingSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            header("Rating & Flag")
            InspectorStarsRow(rating: model.marks.rating,
                              showsClear: InspectorStarsRow.showsClear(rating: model.marks.rating, mixed: false),
                              onRate: model.actions.rate)
            InspectorFlagToggle(isOn: model.marks.flagged) { _ in model.actions.toggleFlag() }
            header("Tags").padding(.top, 5)
            InspectorTagChips(
                chips: model.marks.tags.map { .init(name: $0.name, label: $0.name, emphasized: true) },
                showsAdd: true, onRemove: model.actions.removeTag, onAdd: model.actions.addTag
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(InspectorAnchorReporter { model.tagsAnchor = $0 })
        }
    }

    private func header(_ title: String) -> some View {
        InspectorSectionHeader(title)
    }

    @ViewBuilder private func section(_ title: String, rows: [InspectorRow], hidden: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: InspectorLayout.rowGap) {
            header(title)
            ForEach(rows) { r in
                if r.label == "Folder", let folder = model.url?.deletingLastPathComponent() {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(r.label)
                            .font(.system(size: InspectorStyle.smallFontSize))
                            .foregroundStyle(Color(nsColor: InspectorLayout.rowLabelColor))
                            .fixedSize(horizontal: true, vertical: false)
                        // Click reveals the file in Finder.
                        // Not drawn as a link, `labelColor`.
                        Button(r.value) {
                            NSWorkspace.shared.activateFileViewerSelecting([model.url ?? folder])
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: InspectorStyle.smallFontSize))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                    }
                } else {
                    InspectorRowView(label: r.label, value: r.value, tooltip: r.tooltip, compact: compact,
                                     hidden: hidden || r.hidden)
                }
            }
        }
    }
}

/// Sizes and colours of the inspector: one step up from 11 pt,
/// the same rating yellow as the Browser cell.
/// The "Clear" link next to the stars: secondary grey, 12 pt,
/// underlined while the pointer is over it.
struct InspectorClearLink: View {
    let action: () -> Void
    @State private var hovered = false

    /// The link's text; underlined when `hovered`.
    static func title(hovered: Bool) -> AttributedString {
        var text = AttributedString("Clear")
        if hovered { text.underlineStyle = .single }
        return text
    }

    var body: some View {
        Button(action: action) {
            Text(Self.title(hovered: hovered))
                .foregroundStyle(Color.secondary)
                .font(.system(size: InspectorStyle.smallFontSize))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .accessibilityLabel("Clear rating")
    }
}

enum InspectorStyle {
    static let smallFontSize: CGFloat = 12
    static let starSize: CGFloat = 16
    static let starHitSize: CGFloat = 24
    static var filledStarColor: NSColor { Badges.ratingColor }
}

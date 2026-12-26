//
//  BrowserWindowController.swift
//  ShrikeUI
//
//  Top-level `NSWindowController` for the browser window. Composes:
//    * Left pane: `FolderTreeViewController`        (source list)
//    * Center:    `BrowserContentViewController`    (grid / filmstrip / list)
//    * Right:     `InspectorPaneController`          (SwiftUI via NSHostingView)
//    * Toolbar:   sidebar, back/forward, view mode, sort, filter, search,
//                 inspector
//    * Status:    `BrowserStatusBar`                  (visual effect vibrant)
//
//  All actions route through `ShrikeServices`: thumbnails, metadata, shortcut
//  registry; ⌘B / Return hand off through `WindowCoordinator`.
//

import AppKit
import Foundation
import UniformTypeIdentifiers
import ShrikeCore
import ShrikeIO

@MainActor
public final class BrowserWindowController: NSWindowController {

    // MARK: - Stored state

    public let services: ShrikeServices
    let splitController: NSSplitViewController
    let treeController: FolderTreeViewController
    let contentController: BrowserContentViewController
    private let inspectorController: InspectorPaneController
    private var inspectorInfoTask: Task<Void, Never>?
    /// The ⌥R check of a RAW file in flight (BrowserWindowController+RAW).
    var rawSwitchTask: Task<Void, Never>?
    private var inspectorTimeoutTask: Task<Void, Never>?
    /// Header reads of recent selections.
    let photoInfoCache = PhotoInfoCache()
    /// The file whose header read is in flight and still inside its short
    /// wait: the inspector and the status bar keep their old values until
    /// it ends, so a click sets each of them once.
    private var awaitingHeaderURL: URL?
    private var selectionGeneration = 0
    /// The header read in flight: a second call for the same file (a
    /// click reports its deselect and its select) awaits it, never a
    /// second read of the file.
    private var headerRead: (url: URL, task: Task<PhotoInfo?, Never>)?
    /// The state waiting for that read.
    private var pendingInspectorState: InspectorState?
    /// Header reads started (tests).
    private(set) var headerReadCount = 0
    /// How long a click waits for a new photo's header read before the
    /// inspector and the status bar show what they have (tests raise it).
    var headerWait: Duration = .milliseconds(80)

    /// Toolbar items the controller keeps in step. Weak:
    /// the toolbar owns them, and Customize Toolbar can remove them.
    /// The visible hover platter of the toolbar (macOS 26+).
    var toolbarHover: ToolbarHover?
    weak var historyGroup: NSToolbarItemGroup?
    weak var viewModeGroup: NSToolbarItemGroup?
    weak var sortToolbarItem: NSMenuToolbarItem?
    weak var filterToolbarItem: NSToolbarItem?
    /// Search: a plain toolbar item holding the field, always open
    /// (NSSearchToolbarItem would not open beside the
    /// inspector's tracking separator).
    weak var searchToolbarItem: NSToolbarItem?
    /// The open field's width; follows the room above the content pane.
    lazy var searchFieldWidthConstraint: NSLayoutConstraint =
        searchField.widthAnchor.constraint(equalToConstant: BrowserToolbarRoom.searchFieldWidth)
    /// Shows "Loading…" when a folder takes longer than 150 ms.
    private var subtitleLoadingTask: Task<Void, Never>?
    static let subtitleLoadingDelay: Duration = .milliseconds(150)
    let filterButton = NSButton(
        title: "",
        target: nil,
        action: nil
    )
    let thumbSizeSlider = NSSlider(
        value: Double(Prefs.thumbnailSizePt),
        minValue: 64,
        maxValue: 320,
        target: nil,
        action: nil
    )
    let searchField = NSSearchField()
    /// Status, path and thumbnail size on the window's
    /// bottom border.
    private(set) lazy var bottomBar = BrowserBottomBar(slider: thumbSizeSlider)
    /// While a sort reads values, its progress replaces the status.
    var sortProgressText: String? {
        didSet { if sortProgressText != oldValue { refreshStatusBar() } }
    }

    private var chromeTextObservation: ChromeTextObservation?
    private var persistenceBanner: PersistenceBanner?
    private weak var noticeStack: NSStackView?
    private var filterPopover: NSPopover?
    /// `eventNumber` of the mouse-down that closed the Filter popover while
    /// it landed on the Filter button. A transient popover closes on that
    /// mouse-down, before the button's action (mouse-up of the same click)
    /// runs; the action must then not open it again.
    private var filterClosedByClickNumber: Int?
    var currentFolder: URL?
    var currentFilter: BrowserFilter = .none
    private var searchDebounce: Task<Void, Never>?
    /// Folder navigation history (back stack).
    var backStack: [URL] = [] { didSet { updateHistoryButtons() } }
    var forwardStack: [URL] = [] { didSet { updateHistoryButtons() } }
    /// Active chord prefix, as with the viewer.
    private(set) var chordPrefix: Character?
    private var chordExpiry: Task<Void, Never>?

    /// The viewer this Browser opens into. Weak: the
    /// `WindowCoordinator` owns windows.
    public weak var pairedViewer: ViewerWindow? {
        didSet { watcherScope.setPartner(pairedViewer?.watcherScope) }
    }
    /// Selected once the folder listing lands (return from the viewer, follow).
    var pendingSelection: URL?
    /// The whole selection to put back after a re-list of the same folder
    /// (outside changes, our own tag writes). Wins over `pendingSelection`.
    var pendingReselection: [URL] = []
    /// Re-lists of the same folder that are still on their way. While one
    /// is, the selection is read again when its listing lands, because
    /// the user can change it in between (a rating, then ⇧→): the copy
    /// taken at the start would put the old selection back.
    var listingTask: Task<Void, Never>?
    var folderRequestGeneration: UInt64 = 0
    var browserDidClose = false
    private let folderEnumerator: @Sendable (URL, Bool) async throws -> ([BrowserItem], [FolderScanIssue])
    private let listingNotice = InlineNotice()
    /// Copy / Move results. A notice, not a toast: it takes its own band above
    /// the photos (the notice reservation), so it never covers file names.
    let transferNotice = InlineNotice(fixedHeight: InlineNotice.fixedBandHeight)
    /// Left and right margin of the notices: the same 16 pt as the photo grid.
    static let noticeInset: CGFloat = 16
    private var transferNoticeDismiss: DispatchWorkItem?
    static let transferNoticeSeconds: TimeInterval = 6
    private var transferProgressGeneration = 0
    var hydrationGateForTesting: (@MainActor () async -> Void)?
    /// Images dropped on the content area, selected when
    /// their folder is shown (the first scrolled into view).
    var pendingDropSelection: [URL] = []
    /// The last content drop (tests await it).
    var contentDropTask: Task<Void, Never>?
    /// ⌘F with a hidden toolbar focuses the field a turn later (tests).
    var focusSearchTask: Task<Void, Never>?
    /// Go ▸ Next / Previous Folder in flight (tests await it).
    var adjacentFolderTask: Task<Void, Never>?
    /// Go ▸ Go to Folder… while its sheet is up.
    var goToFolderSheet: GoToFolderSheet?
    var subfolderCheckTask: Task<Void, Never>?
    /// Test seam: called after the empty-folder subfolder check landed.
    var onSubfolderCheckForTesting: (() -> Void)?
    /// The narrowest content pane: room for Back/Forward, View, Sort,
    /// Filter and an open search field.
    static var contentMinimumWidth: CGFloat { BrowserToolbarRoom.contentMinimumWidth }
    /// 22 pt icons + disclosure + "Macintosh HD" need about
    /// 160 pt, plus the floating row cards' margins on macOS 26.
    static let sidebarMinimumWidth: CGFloat = 200
    static let sidebarPreferredWidth: CGFloat = 240
    static let inspectorMinimumWidth: CGFloat = 240
    /// The window's minimum width: both side panes at their minimum
    /// beside the narrowest content pane (plus the dividers and the
    /// floating sidebar's inset).
    static var minimumWindowWidth: CGFloat {
        let panes = sidebarMinimumWidth + contentMinimumWidth + inspectorMinimumWidth + 8
        return panes
    }
    static func minimumLayout(forVisibleWidth width: CGFloat)
        -> (collapseSidebar: Bool, collapseInspector: Bool, minimumWidth: CGFloat) {
        let withInspector = contentMinimumWidth + inspectorMinimumWidth + 8
        let collapseSidebar = width < minimumWindowWidth
        let collapseInspector = width < withInspector
        let minimum = collapseInspector ? contentMinimumWidth
            : (collapseSidebar ? withInspector : minimumWindowWidth)
        return (collapseSidebar, collapseInspector, min(minimum, width))
    }
    /// Shared toast host.
    let toastHost = ToastHostView(placement: .browser)
    /// Its own writes are ignored by this window's (and its partner's) watcher only;
    /// a second window on the folder hears about trash / move / rename.
    lazy var fileOps = FileOps(metadata: services.metadataStore, backups: services.backupStore,
                               watchers: watcherScope)
    private var swappedReadGuard = LateReadGuard()
    /// When the listed folder was read.
    private(set) var listedAt = ReadMoment.now
    /// Trashes run one after another.
    var trashChain: Task<Void, Never>? { didSet { trashOrder = trashChain } }
    /// What a photo on its way to the Trash waits for: all of it, but not the
    /// Undo of a Copy or Move of other photos, which can take half a minute on
    /// a slow share. Work on the same photo waits in the line (`OrientationWrites`).
    var trashOrder: Task<Void, Never>?
    /// Rotate / flip presses waiting 500 ms for their write.
    var pendingOrientation: BrowserPendingOrientation? {
        didSet { syncRotateWriteHold() }
    }
    /// From the first press until the last write lands, the delayed
    /// rotate write is open work (`ActiveWork` `.rotateWrite`).
    let rotateWriteHold = ActiveWorkHold(kind: .rotateWrite)
    /// Which undo the Undo buttons of notices may still undo.
    let undoTopMark = UndoTopMark()
    var orientationWritesInFlight = 0 {
        didSet { syncRotateWriteHold() }
    }
    func syncRotateWriteHold() {
        rotateWriteHold.set(pendingOrientation != nil || orientationWritesInFlight > 0)
    }
    var orientationTimer: Task<Void, Never>?
    var orientationWriteChain: Task<Void, Never>?
    /// Copy / Move to folder: slots, panel, conflicts, HUD.
    lazy var transfers: FileTransferCoordinator = makeTransferCoordinator()
    /// Tests answer file alerts here (button index) instead of a sheet.
    var alertResponderForTesting: ((String) -> Int?)?
    /// The latest Open in External Editor launch (tests wait on it).
    var externalEditorLaunch: Task<Void, Never>?
    /// The single selected item's GPS once read (Show in Maps).
    var selectionLocation: KnownLocation?
    /// The running Revert to Original (tests wait on it).
    var revertTask: Task<Void, Never>?
    /// Tests answer the Rename sheet here (new stem; nil = Cancel).
    var renameResponderForTesting: ((RenameSheetModel) -> String?)?
    /// Tests get the Tags session here instead of a popover.
    var tagPopoverPresenterForTesting: ((TagEditSession) -> Void)?
    /// The listed folder's watcher.
    var folderWatcher: FolderWatcher? {
        didSet { watcherScope.setWatcher(folderWatcher) }
    }
    /// Who ignores this window's own file writes: its watcher and its
    /// paired viewer's (both are updated explicitly). Other windows'
    /// watchers still report the change. See `WindowWatcherScope`.
    let watcherScope = WindowWatcherScope()
    var folderWatchTask: Task<Void, Never>?
    /// Watcher started when a listing began; adopted when it is painted.
    var preparedWatcher: FolderWatcher?
    /// File ▸ Export Contact Sheet… while its PDF is made.
    var contactSheetExport: Task<Void, Never>?
    /// Test seam: the saved contact sheet (nil when it failed).
    var contactSheetSavedForTesting: ((URL?) -> Void)?

    public static let windowAutosaveName: NSWindow.FrameAutosaveName = FrameAutosave.name("shrike.browser")

    // MARK: - Init

    public init(services: ShrikeServices, initialFolder: URL? = nil, selecting: URL? = nil,
                folderEnumerator: (@Sendable (URL, Bool) async throws -> [BrowserItem])? = nil,
                folderDiagnosticEnumerator: (@Sendable (URL, Bool) async throws -> ([BrowserItem], [FolderScanIssue]))? = nil) {
        if let folderDiagnosticEnumerator { self.folderEnumerator = folderDiagnosticEnumerator }
        else if let folderEnumerator { self.folderEnumerator = { (try await folderEnumerator($0, $1), []) } }
        else { self.folderEnumerator = { try await Self.enumerateWithDiagnostics(folder: $0, showHidden: $1) } }
        self.services = services
        self.pendingSelection = selecting

        // Controllers — constructed programmatically.
        self.treeController = FolderTreeViewController()
        self.contentController = BrowserContentViewController(
            services: services, initialMode: Self.savedViewMode)
        self.inspectorController = InspectorPaneController()

        // Split view controller holds all three panes.
        self.splitController = NSSplitViewController()
        super.init(window: Self.makeWindow())

        window?.contentViewController = splitController
        window?.delegate = self
        window?.undoManager?.levelsOfUndo = 50

        configureSplit()
        configureToolbar()
        observeToolbarRoom()
        wireUpDelegates()
        configureStatusBar()
        chromeTextObservation = ChromeTextObservation(
            root: window?.contentView ?? contentController.view,
            afterUpdate: { [weak self] in self?.layoutNoticeStack() }
        )
        NotificationCenter.default.addObserver(self, selector: #selector(photosSwapped(_:)), name: SwappedPhotos.notification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(refreshChromePreferences), name: .shrikeChromePreferencesChanged, object: nil)
        contentController.onFilterSummaryChange = { [weak self] value in
            guard let self else { return }
            self.searchDebounce?.cancel(); self.searchField.stringValue = value.searchTerm
            self.currentFilter = value; self.updateFilterButtonBadge(); self.updateSubtitle()
        }
        applySavedFrame()

        // Default to user's Pictures folder if no initial folder supplied.
        let startFolder = initialFolder
            ?? FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
        navigate(to: startFolder, updateHistory: false)

        setupFirstResponder()
        // Settings listing rules (RAW+JPEG pairs or hidden files) changed.
        NotificationCenter.default.addObserver(
            self, selector: #selector(groupingDidChange(_:)),
            name: .shrikeGroupingDidChange, object: nil
        )
        // Settings ▸ Thumbnails ▸ Grid size changed.
        NotificationCenter.default.addObserver(
            self, selector: #selector(thumbnailSizeSettingDidChange(_:)),
            name: .shrikeThumbnailSizeChanged, object: nil
        )
    }

    @objc func thumbnailSizeSettingDidChange(_ note: Notification) {
        let size = Prefs.thumbnailSizePt
        thumbSizeSlider.doubleValue = Double(size)
        contentController.thumbnailPixelSize = size
    }

    @objc func groupingDidChange(_ note: Notification) {
        guard !browserDidClose else { return }
        treeController.refreshHiddenFilesPolicy(Prefs.showHiddenFiles, currentFolder: currentFolder)
        reloadCurrentFolder()
    }

    /// These files changed on disk: drops the sizes and header reads kept
    /// for them (list Dimensions column, Dimensions sort, inspector, status
    /// bar), then lists the folder again. Every size shown follows the file.
    ///
    /// Any member of a RAW+JPEG group counts for the whole group: the
    /// caches are keyed by the primary, so a write that lands on the RAW
    /// companion must drop the primary's entries too.
    func fileContentsChanged(_ urls: [URL]) {
        let urls = withGroupMembers(of: urls)
        photoInfoCache.invalidate(urls)
        contentController.forgetFileSizes(for: urls)
        reloadCurrentFolder()
        refreshInspectorPreview(urls)
    }

    /// The side panel's picture of a changed file is read again, after the
    /// cached pictures of it are dropped (a viewer rotating in place calls
    /// this before its own eviction has finished).
    func refreshInspectorPreview(_ urls: [URL]) {
        guard inspectorController.previewNeedsReload(urls) else { return }
        let cache = services.thumbnailCache
        Task { @MainActor [weak self] in
            for url in urls { await cache.evict(url: url) }
            self?.inspectorController.reloadPreview(for: urls)
        }
    }

    /// `urls` plus every file of each listed group one of them belongs to
    /// (primary and companions). Unlisted URLs stay as they are.
    func withGroupMembers(of urls: [URL]) -> [URL] {
        guard !urls.isEmpty else { return urls }
        let wanted = Set(urls.map { GroupList.canonical($0) })
        var result = urls
        for item in contentController.allItems {
            let members = item.group.allURLs
            if members.contains(where: { wanted.contains(GroupList.canonical($0)) }) {
                result.append(contentsOf: members)
            }
        }
        return result
    }

    /// Lists the current folder again, keeping the selection.
    func reloadCurrentFolder() {
        guard let folder = currentFolder else { return }
        // Keep the whole selection, not only its first item: a tag or
        // rating write on several photos makes the watcher re-list the
        // folder, and the selection must survive it.
        let selected = contentController.selectedItems.map(\.url)
        if !selected.isEmpty { pendingReselection = selected }
        navigate(to: folder, updateHistory: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Window

    private static func makeWindow() -> NSWindow {
        let frame = NSRect(origin: .zero, size: defaultContentSize)
        let styleMask: NSWindow.StyleMask = [
            .titled, .closable, .miniaturizable, .resizable,
            .fullSizeContentView,
        ]
        let window = BrowserWindow(
            contentRect: frame,
            styleMask: styleMask,
            backing: .buffered,
            defer: false
        )
        window.title = "Shrike"
        // The folder name and the image count show in the
        // title bar, after Back / Forward.
        window.titleVisibility = .visible
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: minimumWindowWidth, height: 560)
        // No window tabs.
        window.tabbingMode = .disallowed
        // The system draws the bottom bar.
        window.setContentBorderThickness(BrowserBottomBar.height, for: .minY)
        window.setAutorecalculatesContentBorderThickness(false, for: .minY)
        return window
    }

    /// Every new Browser starts at the saved Browser frame.
    /// Runs after the content view controller is set (which sizes the
    /// window to the split view's small size) and after the window
    /// controller took the window (which clears the window's autosave
    /// name). Only one window can own the name; a second Browser still
    /// reads the saved frame and the coordinator cascades it. 1280 x 800,
    /// centred, when nothing was saved yet.
    private func applySavedFrame() {
        guard let window else { return }
        windowFrameAutosaveName = Self.windowAutosaveName
        if !window.setFrameUsingName(Self.windowAutosaveName) {
            window.setContentSize(Self.defaultContentSize)
            window.center()
        }
        // A saved frame may have come from a larger monitor. Keep the
        // complete Browser reachable when it opens on a smaller display.
        if let visible = (window.screen ?? NSScreen.main)?.visibleFrame {
            // Preserve as much Browser chrome as the display can support.
            // At 1024 pt the three-pane minimum is 1022 pt; smaller
            // displays progressively collapse optional side panes so the
            // content remains reachable without forcing the window offscreen.
            let items = splitController.splitViewItems
            let layout = Self.minimumLayout(forVisibleWidth: visible.width)
            if items.count == 3 {
                if layout.collapseSidebar { items[0].isCollapsed = true }
                if layout.collapseInspector { items[2].isCollapsed = true }
                // Below the toolbar's usual minimum, let the content pane
                // shrink with the display. Toolbar items can move into the
                // overflow menu, while the photo grid stays reachable.
                items[1].minimumThickness = min(Self.contentMinimumWidth, visible.width)
            }
            window.minSize = NSSize(width: layout.minimumWidth,
                                    height: min(560, visible.height))
            var frame = window.frame
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
            window.setFrame(frame, display: false)
        }
        // A frame saved before the minimum grew. The dynamic minimum above
        // ensures this cannot expand past the visible frame on a small display.
        if window.frame.width < window.minSize.width || window.frame.height < window.minSize.height {
            var frame = window.frame
            let height = max(frame.height, window.minSize.height)
            frame.origin.y -= height - frame.height
            frame.size.width = max(frame.width, window.minSize.width)
            frame.size.height = height
            window.setFrame(frame, display: false)
        }
        updateToolbarRoom()
    }

    static let defaultContentSize = NSSize(width: 1280, height: 800)

    /// Step 24 pt right and down from an open Browser, so the
    /// new one never lands exactly on top of it. Same size as now (the
    /// saved size); kept on the screen.
    public func cascade(from other: NSWindow) {
        guard let window else { return }
        let frame = Self.cascadedFrame(size: window.frame.size, from: other.frame,
                                       visible: other.screen?.visibleFrame)
        window.setFrame(frame, display: false)
    }

    nonisolated static let cascadeOffset: CGFloat = 24

    nonisolated static func cascadedFrame(size: NSSize, from other: NSRect, visible: NSRect?) -> NSRect {
        let step = cascadeOffset
        var frame = NSRect(x: other.minX + step, y: other.maxY - step - size.height,
                           width: size.width, height: size.height)
        guard let visible else { return frame }
        // A saved frame may exceed the current monitor. Reduce it before
        // positioning so the next Browser remains fully reachable.
        frame.size.width = min(frame.width, visible.width)
        frame.size.height = min(frame.height, visible.height)
        frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
        frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        return frame
    }

    /// Called by `BrowserWindow.keyDown` — forwards through the key map.
    /// Returns true if the event was consumed.
    fileprivate func routeKeyDown(_ event: NSEvent) -> Bool {
        handleKey(event)
    }

    // MARK: - Split configuration

    private func configureSplit() {
        let leftItem = NSSplitViewItem(sidebarWithViewController: treeController)
        leftItem.minimumThickness = Self.sidebarMinimumWidth
        leftItem.maximumThickness = 360
        leftItem.canCollapse = true
        leftItem.preferredThicknessFraction = Self.sidebarPreferredWidth / 1280.0

        let centerItem = NSSplitViewItem(viewController: contentController)
        // The toolbar items between the
        // sidebar and the inspector (Back/Forward, the title, View, Sort,
        // Filter, Search) need this room, with the search field open. At
        // the minimum window the side panes give way (sidebar 160–,
        // inspector 240–) instead of the items falling into the » menu.
        centerItem.minimumThickness = Self.contentMinimumWidth

        // An inspector item, 280 pt (240–360).
        let rightItem = NSSplitViewItem(inspectorWithViewController: inspectorController)
        rightItem.minimumThickness = Self.inspectorMinimumWidth
        rightItem.maximumThickness = 360
        rightItem.canCollapse = true
        // A narrow window shrinks the inspector toward
        // 240 pt; it does not hide it on its own.
        rightItem.canCollapseFromWindowResize = false
        rightItem.preferredThicknessFraction = 280.0 / 1280.0

        splitController.addSplitViewItem(leftItem)
        splitController.addSplitViewItem(centerItem)
        splitController.addSplitViewItem(rightItem)
        // A new name, so a stored 160 pt sidebar does not win.
        // Not under XCTest: the runner's defaults keep the pane sizes and
        // collapsed flags of earlier test windows, and a new window then
        // started with a collapsed sidebar at random.
        if !ShrikeDataPaths.isRunningTests {
            splitController.splitView.autosaveName = "shrike.browser.split.v2"
        }
    }

    // MARK: - Toolbar

    private func configureToolbar() {
        // A layout saved by an older version would keep the old items
        // (breadcrumbs, slider): reset it once.
        BrowserToolbarLayout.migrate(ShrikeDefaults.store)
        let toolbar = NSToolbar(identifier: BrowserToolbarLayout.toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        toolbar.autosavesConfiguration = true

        // Filter button (the Filter item's view, so it can take the tint).
        filterButton.bezelStyle = .texturedRounded
        filterButton.target = self
        filterButton.action = #selector(showFilterPopover(_:))
        filterButton.setAccessibilityLabel("Filter")
        updateFilterButtonBadge()

        // Thumbnail-size slider (lives in the bottom bar).
        thumbSizeSlider.target = self
        thumbSizeSlider.action = #selector(thumbSizeChanged(_:))
        thumbSizeSlider.isContinuous = true
        thumbSizeSlider.setAccessibilityLabel("Thumbnail size")

        // Search field (the Search toolbar item's view).
        // Short on purpose: at the minimum window the field is 110 pt and the
        // hint has about 47 pt (see BrowserToolbarTests). The scope is in the
        // tooltip and the accessibility label.
        searchField.placeholderString = "Search"
        searchField.target = self
        searchField.action = #selector(searchChanged(_:))
        // Esc: clear, and hand the keys back to the grid / list.
        searchField.delegate = self
        searchField.sendsSearchStringImmediately = true
        searchField.sendsWholeSearchString = false
        searchField.setAccessibilityLabel("Find file names in this folder")

        window?.toolbarStyle = .unified
        window?.toolbar = toolbar
        if let window { toolbarHover = ToolbarHover.install(in: window) }
    }

    // MARK: - Delegate wiring

    private func wireUpDelegates() {
        treeController.delegate = self
        contentController.delegate = self
        contentController.destinationSlotsProvider = { [weak self] in self?.transfers.slots }
        contentController.revertAvailableProvider = { [weak self] in self?.revertableSelection != nil }
        contentController.keyHandler = { [weak self] event in self?.handleKey(event) ?? false }
        contentController.onTab = { [weak self] backward in self?.moveFocus(from: self?.window?.firstResponder, backward: backward) ?? false }
        inspectorController.onTab = { [weak self] backward in self?.moveFocus(from: self?.window?.firstResponder, backward: backward) ?? false }
        treeController.onFocusPhotos = { [weak self] in self?.focusPhotosFromSidebar() }
        treeController.onTab = { [weak self] backward in self?.moveFocus(from: self?.window?.firstResponder, backward: backward) ?? false }
        contentController.onSortProgress = { [weak self] text in self?.sortProgressText = text }
        contentController.onClearFilter = { [weak self] in self?.clearFilterAndSearch() }
        contentController.onChooseAnotherFolder = { [weak self] in self?.chooseAnotherFolder() }
        contentController.onDropFiles = { [weak self] urls in self?.handleContentDrop(urls) }

        inspectorController.onRate = { [weak self] stars in
            guard let self else { return }
            let items = self.contentController.selectedItems
            self.applyRating(stars, to: items)
        }
        inspectorController.onFlag = { [weak self] flag in
            guard let self else { return }
            let items = self.contentController.selectedItems
            self.applyFlag(flag, to: items)
        }
        // The inspector's tag chips are editable.
        inspectorController.onRemoveTag = { [weak self] name in
            self?.removeTagFromSelection(name)
        }
        inspectorController.onAddTag = { [weak self] anchor in
            self?.showTagEditor(anchor: anchor)
        }
        // The panel's picture: the sharp one from the cache when it is
        // there (read ahead for the neighbours), else the grid's small
        // thumbnail as a stand-in while the sharp one is read.
        inspectorController.panelLookups = { [weak self] in
            guard let self else { return nil }
            let cache = self.services.thumbnailCache
            let px = InspectorPreviewImageView.maxPixelSize
            var quick: InspectorPreviewImageView.QuickThumbnail?
            if self.contentController.mode != .list {
                let size = self.contentController.cellRequestPixelSize
                quick = { url in cache.cachedThumbnail(for: FileImageSource(url: url), maxPixelSize: size) }
            }
            return InspectorPreviewImageView.Lookups(
                quick: quick,
                cachedSharp: { url in cache.cachedThumbnail(for: FileImageSource(url: url), maxPixelSize: px) },
                loadSharp: { url in
                    try? await cache.thumbnail(for: FileImageSource(url: url), maxPixelSize: px,
                                               priority: .visible)
                })
        }
    }

    /// The next and the previous photo's panel picture, read ahead (low
    /// priority), so a step shows it sharp at once.
    private func prefetchPanelImages(around items: [BrowserItem]) {
        guard items.count == 1, let url = items.first?.url else { return }
        let all = contentController.visibleItems
        guard let index = all.firstIndex(where: { $0.url == url }) else { return }
        let near = [index + 1, index - 1].filter { all.indices.contains($0) }
        let sources: [any ImageSource] = near.map { all[$0].imageSource }
        let cache = services.thumbnailCache
        let px = InspectorPreviewImageView.maxPixelSize
        Task.detached(priority: .utility) { await cache.prefetch(sources, maxPixelSize: px) }
    }

#if DEBUG
    /// The inspector pane (tests drive its chip callbacks).
    var inspectorForTesting: InspectorPaneController { inspectorController }
    var noticeStackForTesting: NSStackView? { noticeStack }
#endif

    @objc private func refreshChromePreferences() { contentController.refreshChromePreferences() }

    private func configureStatusBar() {
        // The split sits above the bottom bar; a host controller holds
        // both so the split keeps its keyboard loop.
        guard let window else { return }
        let wrap = NSView()
        wrap.translatesAutoresizingMaskIntoConstraints = false
        let split = splitController.view
        split.translatesAutoresizingMaskIntoConstraints = false
        bottomBar.translatesAutoresizingMaskIntoConstraints = false

        let banner = PersistenceBanner(store: services.metadataStore)
        persistenceBanner = banner
        banner.onRecovered = { [weak self] in self?.reloadCurrentFolder() }
        banner.onVisibilityChanged = { [weak self] _ in self?.layoutNoticeStack() }
        listingNotice.onVisibilityChanged = { [weak self] _ in self?.layoutNoticeStack() }
        transferNotice.onVisibilityChanged = { [weak self] _ in self?.layoutNoticeStack() }
        let top = NSStackView(views: [banner, transferNotice, listingNotice]); top.orientation = .vertical
        // A stack containing only hidden notices must not absorb the
        // Browser's vertical slack. Visible notices retain their fitted height.
        top.setHuggingPriority(.required, for: .vertical)
        for notice in [banner, listingNotice, transferNotice] as [NSStackView] {
            notice.edgeInsets = NSEdgeInsets(top: 4, left: Self.noticeInset, bottom: 4, right: Self.noticeInset)
            // A required hug makes the stack pin its views to both edges (it stretches a one-line
            // label, which then draws its text above the centre). The transfer band has a
            // fixed height instead, so it hugs just below required.
            notice.setHuggingPriority(notice === transferNotice ? NSLayoutConstraint.Priority(999) : .required, for: .vertical)
            notice.translatesAutoresizingMaskIntoConstraints = false
            notice.leadingAnchor.constraint(equalTo: top.leadingAnchor).isActive = true
            notice.trailingAnchor.constraint(equalTo: top.trailingAnchor).isActive = true
        }
        noticeStack = top
        contentController.installNoticeBand(top)
        wrap.addSubview(split)
        wrap.addSubview(bottomBar)
        NSLayoutConstraint.activate([
            // This window uses fullSizeContentView, so the wrapper extends
            // behind the unified toolbar. Keep the panes in the visible area.
            split.topAnchor.constraint(equalTo: wrap.safeAreaLayoutGuide.topAnchor),
            split.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            split.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            split.bottomAnchor.constraint(equalTo: bottomBar.topAnchor),

            bottomBar.leadingAnchor.constraint(equalTo: wrap.leadingAnchor),
            bottomBar.trailingAnchor.constraint(equalTo: wrap.trailingAnchor),
            bottomBar.bottomAnchor.constraint(equalTo: wrap.bottomAnchor),
            ChromeTypography.scaled(bottomBar.heightAnchor.constraint(equalToConstant: BrowserBottomBar.height), normal: BrowserBottomBar.height, large: 30),
        ])
        bottomBar.onNavigate = { [weak self] url in self?.navigate(to: url) }
        bottomBar.setSliderHidden(contentController.mode != .grid)

        let host = NSViewController()
        host.view = wrap
        host.addChild(splitController)
        window.contentViewController = host
    }

    /// The notices sit in a band at the top of the photo area; the filter
    /// strip and the photos are constrained below it, so only a relayout is
    /// needed when one appears or goes.
    private func layoutNoticeStack() {
        window?.contentView?.layoutSubtreeIfNeeded()
    }

    /// The panes Tab visits, in order: photos, search, sidebar, info panel (then the
    /// photos again). A pane that is hidden or collapsed is left out.
    func focusRing() -> [NSView] {
        var ring: [NSView] = [contentController.focusView]
        if searchField.window != nil, !searchField.isHidden { ring.append(searchField) }
        let items = splitController.splitViewItems
        if items.count >= 3 {
            if !items[0].isCollapsed, treeController.view.window != nil { ring.append(treeController.focusView) }
            if !items[items.count - 1].isCollapsed,
               let target = BrowserFocusRing.firstKeyView(in: inspectorController.view) { ring.append(target) }
        }
        return ring
    }

    /// Moves keyboard focus to the next (or previous) pane. False when there is nowhere to go.
    @discardableResult
    func moveFocus(from current: NSResponder?, backward: Bool) -> Bool {
        guard let window, window.attachedSheet == nil,
              let target = BrowserFocusRing.next(from: current, in: focusRing(), backward: backward),
              target !== current else { return false }
        return window.makeFirstResponder(target)
    }

    private func setupFirstResponder() {
        window?.initialFirstResponder = contentController.focusView
    }

    /// A Browser that has just opened (or loaded a folder) has no focused
    /// view, so the arrow keys did nothing until the user clicked a photo.
    /// The grid / strip / list takes the keys, but only from nobody (no
    /// responder, the window, the content container): never from the
    /// sidebar, the search field or a sheet.
    func claimKeysForContentIfIdle() {
        guard let window, window.attachedSheet == nil else { return }
        window.initialFirstResponder = contentController.focusView
        let current = window.firstResponder
        let idle = current == nil || current === window || current === contentController.view
        guard idle, current !== contentController.focusView else { return }
        window.makeFirstResponder(contentController.focusView)
    }

    // MARK: - Toolbar actions

    /// True when `pressEvent` is the mouse-up of the click whose mouse-down
    /// (`closingEvent`) just closed the Filter popover. Both carry the
    /// same `eventNumber`.
    static func filterPressClosedPopover(closingNumber: Int?, pressEvent: NSEvent?) -> Bool {
        guard let closingNumber, let pressEvent, pressEvent.type == .leftMouseUp else { return false }
        return pressEvent.eventNumber == closingNumber
    }

    @objc func showFilterPopover(_ sender: Any?) {
        let closingNumber = filterClosedByClickNumber
        filterClosedByClickNumber = nil
        // The button toggles: a press while the popover is shown closes it.
        if let open = filterPopover, open.isShown {
            filterPopover = nil
            open.performClose(nil)
            return
        }
        if Self.filterPressClosedPopover(closingNumber: closingNumber, pressEvent: NSApp?.currentEvent) {
            return
        }
        let popoverController = BrowserFilterPopover(filter: currentFilter)
        popoverController.onChange = { [weak self] newFilter in
            self?.applyFilter(newFilter)
        }
        popoverController.loadViewIfNeeded()
        feedFilterPopoverTags(to: popoverController)
        let popover = NSPopover()
        popover.contentViewController = popoverController
        popover.behavior = .transient
        popover.delegate = self
        filterPopover = popover
        // Anchor on the Filter item; when it sits in the overflow menu (or
        // was removed) anchor on the top of the grid instead.
        if let item = filterToolbarItem, let toolbar = window?.toolbar, toolbar.isVisible,
           toolbar.visibleItems?.contains(item) ?? false {
            popover.show(relativeTo: item)
        } else if let view = sender as? NSView, view.window != nil {
            popover.show(relativeTo: view.bounds, of: view, preferredEdge: .maxY)
        } else if contentController.view.window != nil {
            let host = contentController.view
            let anchor = NSRect(x: host.bounds.maxX - 40, y: host.bounds.maxY - 8, width: 1, height: 1)
            popover.show(relativeTo: anchor, of: host, preferredEdge: .minY)
        }
    }

    /// Gives the open Filter popover the folder's tags. Tags are read
    /// with the saved marks; until that ends the control says "Reading Tags…".
    func feedFilterPopoverTags(to target: BrowserFilterPopover? = nil) {
        // The open popover is not stored yet while `showFilterPopover` builds it, so
        // that call passes its controller (the tag row stayed on "No Tags" without it).
        guard let popover = target ?? filterPopover?.contentViewController as? BrowserFilterPopover else { return }
        popover.setTagSource(contentController.allItems.flatMap(\.finderTags),
                             reading: contentController.isHydratingMarks)
    }

    @objc func thumbSizeChanged(_ sender: NSSlider) {
        let newSize = Int(sender.doubleValue.rounded())
        Prefs.thumbnailSizePt = newSize
        contentController.thumbnailPixelSize = newSize
    }

    /// Search: applies 150 ms after the last keystroke; an empty
    /// field (Esc or the clear button) applies at once.
    @objc private func searchChanged(_ sender: NSSearchField) {
        searchDebounce?.cancel()
        let term = sender.stringValue
        if term.isEmpty {
            applySearch(term)
            return
        }
        searchDebounce = Task { [weak self] in
            try? await Task.sleep(for: Self.searchDebounceDelay)
            guard !Task.isCancelled else { return }
            self?.applySearch(term)
        }
    }

    static let searchDebounceDelay: Duration = .milliseconds(150)

    private func applySearch(_ term: String) {
        searchDebounce = nil
        guard currentFilter.searchTerm != term else { return }
        currentFilter.searchTerm = term
        contentController.filter = currentFilter
        updateFilterButtonBadge()
        updateSubtitle()
    }

    /// Esc in the search field: clears it, as the field
    /// does by itself, and gives focus back to the grid or list, so the
    /// field loses its focus ring and the arrow keys move the selection.
    func endSearchWithEscape() {
        searchDebounce?.cancel()
        if !searchField.stringValue.isEmpty { searchField.stringValue = "" }
        applySearch("")
        guard let window else { return }
        window.makeFirstResponder(contentController.focusView)
    }

    /// "Clear Filter" in the empty result: drops the filter and the search.
    func clearFilterAndSearch() {
        searchDebounce?.cancel()
        searchField.stringValue = ""
        (filterPopover?.contentViewController as? BrowserFilterPopover)?.filter = .none
        applyFilter(.none)
    }

#if DEBUG
    /// Test seam: the filter this window applies now.
    var currentFilterForTesting: BrowserFilter { currentFilter }
    /// Test seam: what the inspector shows now.
    var inspectorStateForTesting: InspectorState { inspectorController.stateForTesting }
    var inspectorControllerForTesting: InspectorPaneController? { inspectorController }
#endif

    /// A new folder starts without a search (sidebar pick, drop, Go).
    /// The grid's filter drops the term too, so the new listing is not
    /// filtered by a search the field no longer shows.
    func clearSearchForNewFolder() {
        searchDebounce?.cancel()
        searchDebounce = nil
        searchField.stringValue = ""
        guard !currentFilter.searchTerm.isEmpty else { return }
        currentFilter.searchTerm = ""
        contentController.filter = currentFilter
        updateFilterButtonBadge()
    }
    /// Remembers the click that closed the popover, if it hit the Filter button.
    func noteFilterPopoverWillClose(by event: NSEvent?) {
        guard let event, event.type == .leftMouseDown,
              let buttonWindow = filterButton.window, event.window === buttonWindow else {
            filterClosedByClickNumber = nil
            return
        }
        let frame = filterButton.convert(filterButton.bounds, to: nil)
        filterClosedByClickNumber = frame.contains(event.locationInWindow) ? event.eventNumber : nil
    }

#if DEBUG
    var filterPopoverIsShownForTesting: Bool? { filterPopover?.isShown }

    /// Test seam: the open popover's controller.
    var filterPopoverForTesting: BrowserFilterPopover? {
        filterPopover?.contentViewController as? BrowserFilterPopover
    }
#endif

    private func applyFilter(_ filter: BrowserFilter) {
        // Preserve the search term from the search field — the popover
        // doesn't own it.
        var next = filter
        next.searchTerm = searchField.stringValue
        currentFilter = next
        contentController.filter = next
        updateFilterButtonBadge()
        updateSubtitle()
    }

    private func updateFilterButtonBadge() {
        let active = !currentFilter.isEmpty
        filterButton.image = NSImage(
            systemSymbolName: active
                ? "line.3.horizontal.decrease.circle.fill"
                : "line.3.horizontal.decrease.circle",
            accessibilityDescription: active ? "Filter (active)" : "Filter"
        )
        filterButton.contentTintColor = active ? ShrikeAccent.mark : nil
        filterToolbarItem?.menuFormRepresentation?.image = filterButton.image
    }

    /// Back / Forward follow the history stacks.
    func updateHistoryButtons() {
        guard let group = historyGroup else { return }
        let states = [!backStack.isEmpty, !forwardStack.isEmpty]
        for (index, item) in group.subitems.enumerated() where index < states.count {
            item.isEnabled = states[index]
        }
        if let control = group.view as? NSSegmentedControl {
            for index in 0..<min(states.count, control.segmentCount) {
                control.setEnabled(states[index], forSegment: index)
            }
        }
    }

    /// Clears the subtitle for a new folder; "Loading…" after 150 ms if
    /// the listing hasn't landed.
    func beginSubtitleLoading() {
        window?.subtitle = ""
        subtitleLoadingTask?.cancel()
        subtitleLoadingTask = Task { [weak self] in
            try? await Task.sleep(for: Self.subtitleLoadingDelay)
            guard !Task.isCancelled, let self else { return }
            self.window?.subtitle = "Loading…"
        }
    }

    /// ⌘F: shows a hidden toolbar and puts the caret in Search.
    func focusSearch() {
        guard let window else { return }
        if let toolbar = window.toolbar, !toolbar.isVisible {
            // The field is placed a turn after the toolbar
            // shows; focus it then.
            toolbar.isVisible = true
            window.layoutIfNeeded()
            focusSearchTask = Task { @MainActor [weak self] in
                await Task.yield()
                self?.beginSearchInteraction()
            }
            return
        }
        beginSearchInteraction()
    }

    /// Puts the caret in the field. The keys move only to a field the
    /// user can see: a field in the » menu, or removed
    /// with Customize Toolbar, leaves them in the grid / list.
    private func beginSearchInteraction() {
        guard let window else { return }
        window.layoutIfNeeded()
        guard isSearchFieldOnScreen else {
            NSSound.beep()
            return
        }
        if searchField.currentEditor() == nil {
            window.makeFirstResponder(searchField)
        } else {
            searchField.selectText(nil)
        }
    }

    /// The field is in the window's toolbar, shown and open.
    var isSearchFieldOnScreen: Bool {
        guard let window, searchField.window === window, window.toolbar?.isVisible == true else { return false }
        return !searchField.isHiddenOrHasHiddenAncestor && searchField.frame.width >= 40
    }

    /// The sort key after the current one (the Cycle Sort key).
    func cycleSortKey() {
        let keys = BrowserSortKey.allCases
        var sort = contentController.sort
        let index = keys.firstIndex(of: sort.key) ?? -1
        sort.key = keys[(index + 1) % keys.count]
        applySort(sort)
    }

    // MARK: - Navigation

    /// Switch the browser to a new folder. Enumerates contents, pushes the
    /// old folder onto the back stack, updates breadcrumbs, inspector, and
    /// status bar.
    public func navigate(to url: URL, updateHistory: Bool = true) {
        guard !browserDidClose else { return }
        let std = url.standardizedFileURL
        listingNotice.show(nil)
        let isReload = std == currentFolder && window?.representedURL == std
        beginSubtitleLoading()
        if updateHistory, let current = currentFolder, current != std {
            backStack.append(current)
            forwardStack.removeAll()
        }
        // Reload selection belongs only to its originating folder. Explicit
        // follow/drop selection still targets the destination and stays intact.
        if currentFolder != std { pendingReselection = [] }
        if currentFolder != std { toastHost.showsAnotherFolder() }
        currentFolder = std
        // The sidebar stops pointing at the previous folder at once.
        if !isReload { treeController.willNavigate(to: std) }
        pairedViewer?.refreshBrowserReturnContext()
        if !isReload {
            contentController.showFolderLoading(std)
            window?.title = std.lastPathComponent
            window?.representedURL = std
            bottomBar.setFolder(std)
            refreshSelectionInfo()
        }
        folderRequestGeneration &+= 1
        let generation = folderRequestGeneration
        listingTask?.cancel()
        subfolderCheckTask?.cancel()
        subfolderCheckTask = nil
        stopWatching()
        prepareWatching(std)
        let store = services.metadataStore
        let backups = services.backupStore
        let hidden = Prefs.showHiddenFiles
        let enumerate = folderEnumerator
        let reading = ReadMoment.now
        let signpost = ShrikeSignposts.browser.begin("folderFirstPaint")
        listingTask = Task { @MainActor [weak self] in
            let items: [BrowserItem]
            let issues: [FolderScanIssue]
            do {
                let listing = try await enumerate(std, hidden)
                items = await Self.nameOrdered(listing.0)
                issues = listing.1
                try Task.checkCancellation()
            } catch {
                ShrikeSignposts.browser.end("folderFirstPaint", signpost)
                guard !(error is CancellationError), !Task.isCancelled,
                      self?.acceptsFolderRequest(generation, folder: std) == true else { return }
                self?.showFolderReadError(error, folder: std)
                return
            }
            ShrikeSignposts.browser.end("folderFirstPaint", signpost)
            guard self?.acceptsFolderRequest(generation, folder: std) == true else { return }
            self?.listedAt = reading
            self?.applyFolderContents(items, folder: std, preserveLiveSelection: isReload)
            self?.showListingIssues(issues, count: items.count, folder: std)
            let hydrateSignpost = ShrikeSignposts.browser.begin("folderHydrate")
            let hydrated = await Self.hydrate(items, with: store, backups: backups)
            let hydrateGate = self?.hydrationGateForTesting
            await hydrateGate?()
            ShrikeSignposts.browser.end("folderHydrate", hydrateSignpost)
            guard !Task.isCancelled, self?.acceptsFolderRequest(generation, folder: std) == true else { return }
            self?.contentController.applyHydrated(hydrated)
            self?.contentController.isHydratingMarks = false
            self?.feedFilterPopoverTags()
            if self?.subtitleLoadingTask == nil { self?.updateSubtitle() }
            self?.refreshSelectionInfo()
            self?.onHydratedForTesting?()
            guard !Task.isCancelled, self?.acceptsFolderRequest(generation, folder: std) == true else { return }
        }
    }

    func acceptsFolderRequest(_ generation: UInt64, folder: URL) -> Bool {
        !browserDidClose && folderRequestGeneration == generation && currentFolder == folder
    }

    /// Opens System Settings on Privacy & Security, Files and Folders.
    static func openPrivacySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders") {
            NSWorkspace.shared.open(url)
        }
    }

    private func showFolderReadError(_ error: any Error, folder: URL) {
        // No listing to keep in step: the watcher made for it is not needed.
        stopWatching()
        subtitleLoadingTask?.cancel()
        subtitleLoadingTask = nil
        window?.title = folder.lastPathComponent
        window?.representedURL = folder
        bottomBar.setFolder(folder)
        treeController.select(folder)
        if case FolderScannerError.notADirectory = error {
            showFolderGone(folder)
        } else {
            let reason: String
            var openPrivacy: (() -> Void)?
            if case FolderScannerError.permissionDenied = error {
                openPrivacy = { Self.openPrivacySettings() }
                reason = "Shrike doesn't have permission to read this folder. Allow access in System Settings, under Privacy & Security, Files and Folders, then retry."
            } else if case FolderScannerError.unreadable(_, let detail) = error {
                reason = detail
            } else {
                reason = error.localizedDescription
            }
            contentController.showFolderReadError(folder, reason: reason, retry: { [weak self] in
                self?.navigate(to: folder, updateHistory: false)
            }, openPrivacy: openPrivacy)
            refreshSelectionInfo()
            updateSubtitle()
        }
    }

    /// Test seam: called after a listing's saved values landed.
    var onHydratedForTesting: (() -> Void)?
    /// Test seam: called when a listing is first shown.
    var onFolderPaintedForTesting: (() -> Void)?

    private func applyFolderContents(_ items: [BrowserItem], folder: URL, preserveLiveSelection: Bool) {
        // A re-list of the shown folder: keep the selection as it is NOW.
        let liveSelection = preserveLiveSelection ? contentController.selectedItems.map(\.url) : nil
        contentController.emptyFolder = (folder.lastPathComponent, 0, false)
        contentController.isHydratingMarks = true
        var firstPaintItems = items
        if preserveLiveSelection {
            // Enumeration has no saved marks yet. Keep known values for exact
            // survivors so a mark filter cannot transiently erase their selection.
            // Fresh file/group facts still win; request-bound hydration remains authoritative.
            let known = Dictionary(uniqueKeysWithValues: contentController.allItems.map { ($0.url, $0) })
            for i in firstPaintItems.indices {
                guard let previous = known[firstPaintItems[i].url] else { continue }
                firstPaintItems[i].rating = previous.rating
                firstPaintItems[i].isFlagged = previous.isFlagged
                firstPaintItems[i].tags = previous.tags
                firstPaintItems[i].finderTags = previous.finderTags
                firstPaintItems[i].edited = previous.edited
            }
        }
        contentController.setItems(firstPaintItems)
        if items.isEmpty { checkSubfolders(of: folder) }
        if folder == currentFolder {
            subtitleLoadingTask?.cancel()
            subtitleLoadingTask = nil
        }
        window?.title = folder.lastPathComponent.isEmpty ? "Shrike" : folder.lastPathComponent
        window?.representedURL = folder
        updateSubtitle()
        let reselect = liveSelection ?? pendingReselection
        pendingReselection = []
        let dropped = pendingDropSelection
        pendingDropSelection = []
        if let first = dropped.first, folder == currentFolder {
            pendingSelection = nil
            contentController.select(url: first)
            if dropped.count > 1 { contentController.select(urls: dropped) }
        } else if let pending = pendingSelection {
            pendingSelection = nil
            contentController.select(url: pending)
        } else if !reselect.isEmpty,
                  folder == currentFolder {
            contentController.select(urls: reselect)
        } else if liveSelection == nil {
            // A folder opened: the first photo is selected in every view
            // (the Filmstrip shows it large; the arrow keys start there).
            contentController.selectFirstOnOpen()
        }
        claimKeysForContentIfIdle()
        treeController.select(folder, preservingViewportOnReload: preserveLiveSelection)
        bottomBar.setFolder(folder)
        startWatching(folder)
        refreshSelectionInfo()
        onFolderPaintedForTesting?()
    }

    /// Enumerates images in `folder` (one level deep). Filters by extension
    /// cheaply before constructing a `BrowserItem` for each; parallelism
    /// isn't worth the overhead at typical folder sizes.
    nonisolated private static func enumerateWithDiagnostics(folder: URL, showHidden: Bool) async throws -> ([BrowserItem], [FolderScanIssue]) {
        let result = try await FolderScanner.imageGroupsWithDiagnostics(in: folder, showHidden: showHidden)
        let conversion = Task.detached(priority: .userInitiated) { () throws -> [BrowserItem] in
            var items: [BrowserItem] = []
            for group in result.groups {
                try Task.checkCancellation()
                guard var item = try? BrowserItem.make(from: group.primary) else { continue }
                item.group = group; items.append(item)
            }
            return items
        }
        let items = try await withTaskCancellationHandler { try await conversion.value } onCancel: { conversion.cancel() }
        return (items, result.skipped)
    }

    private func chooseAnotherFolder() {
        guard let window else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.navigate(to: url)
        }
    }

    private func showListingIssues(_ issues: [FolderScanIssue], count: Int, folder: URL) {
        guard !issues.isEmpty else { listingNotice.show(nil); return }
        listingNotice.show("\(count) photos shown · \(issues.count) files could not be read", kind: .error, buttons: [
            ("Details…", { [weak self] in
                guard let window = self?.window else { return }
                let alert = NSAlert(); alert.messageText = "Some files could not be read"
                alert.informativeText = issues.map { "\($0.url.lastPathComponent): \($0.reason)" }.joined(separator: "\n")
                alert.beginSheetModal(for: window)
            }),
            ("Retry", { [weak self] in self?.navigate(to: folder, updateHistory: false) })])
    }

    /// Fill in rating / flag / tags from MetadataStore. Works off actor
    /// isolation via `await` on each URL — we could batch-fetch later if
    /// the single-statement overhead becomes measurable.
    /// Finder name order, worked out off the main thread so the grid's
    /// sort only compares numbers.
    nonisolated static func nameOrdered(_ items: [BrowserItem]) async -> [BrowserItem] {
        BrowserPipeline.nameOrdered(items)
    }

    nonisolated static func hydrate(
        _ items: [BrowserItem],
        with store: MetadataStore,
        backups: BackupStore?
    ) async -> [BrowserItem] {
        var out = items
        // One batched read for the folder, not one per cell.
        let records = await store.records(for: out.map(\.url))
        for i in out.indices {
            let url = out[i].url
            if let record = records[url] {
                out[i].rating = record.rating
                out[i].isFlagged = record.flagged
            }
            // Finder tags are the source of truth, read off main.
            let tags = FinderTags.readWithColors(url)
            out[i].finderTags = tags
            out[i].tags = tags.map(\.name)
        }
        if let backups {
            let states = await backups.states(for: out.map(\.url))
            for i in out.indices { out[i].edited = states[out[i].url] == .edited }
        }
        return out
    }

    // MARK: - Rating / flag

    /// Every selected item (all image members of each group), one undo
    /// step "Undo Rating", no toast.
    private func applyRating(_ rating: Int, to items: [BrowserItem]) {
        guard !items.isEmpty else { return }
        let urls = Culling.imageURLs(of: items.map(\.group))
        CullingUndo.perform(
            .rating, urls: urls, store: services.metadataStore, undoManager: window?.undoManager,
            compute: { Culling.ratingValues(rating, urls: urls, previous: $0) },
            onChange: { [weak self] values in self?.cullingDidChange(values) },
            onFailure: { [weak self] error in self?.toast(ToastContent(CullingUndo.failureMessage(.rating, error: error), kind: .error)) }, suppressing: watcherScope)
    }

    private func applyFlag(_ flag: Bool, to items: [BrowserItem]) {
        guard !items.isEmpty else { return }
        let urls = Culling.imageURLs(of: items.map(\.group))
        CullingUndo.perform(
            .flag, urls: urls, store: services.metadataStore, undoManager: window?.undoManager,
            compute: { previous in
                var out: [URL: FileRecord] = [:]
                for url in urls {
                    var record = previous[url] ?? FileRecord()
                    record.flagged = flag
                    out[url] = record
                }
                return out
            },
            onChange: { [weak self] values in self?.cullingDidChange(values) },
            onFailure: { [weak self] error in self?.toast(ToastContent(CullingUndo.failureMessage(.flag, error: error), kind: .error)) }, suppressing: watcherScope)
    }

    /// Q / \ : if any selected item is unflagged, flag all; else unflag all.
    private func toggleFlagOnSelection() {
        let items = contentController.selectedItems
        guard !items.isEmpty else { return }
        let urls = Culling.imageURLs(of: items.map(\.group))
        let leaders = items.map(\.url)
        CullingUndo.perform(.flag, urls: urls, store: services.metadataStore, undoManager: window?.undoManager,
            compute: { Culling.toggledFlagValues(urls: urls, leaders: leaders, previous: $0) },
            onChange: { [weak self] in self?.cullingDidChange($0) },
            onFailure: { [weak self] in self?.toast(ToastContent(CullingUndo.failureMessage(.flag, error: $0), kind: .error)) }, suppressing: watcherScope)
    }

    /// Saved values landed (also after undo / redo). Keeps a paired
    /// viewer's pill in step.
    func cullingDidChange(_ values: [URL: FileRecord]) {
        applyCullingValues(values)
        pairedViewer?.applyCullingValues(values)
    }

    /// Reads the stars and flags of a few photos again (`SwappedPhotos`).
    @objc func photosSwapped(_ notification: Notification) {
        let swapped = SwappedPhotos.urls(notification), listed = contentController.allItems
        let store = services.metadataStore
        let token = swappedReadGuard.begin()
        Task { @MainActor [weak self] in
            // Comparing 50,000 paths takes a tenth of a second.
            let urls = await SwappedPhotos.matches(swapped, in: listed)
            guard !urls.isEmpty else { return }
            let records = await store.records(for: urls)
            guard let self else { return }
            // Stars set while this read was under way are newer.
            let newer = self.swappedReadGuard.written(since: token)
            self.applyCullingValues(Dictionary(uniqueKeysWithValues: urls.filter { !newer.contains($0) }.map { ($0, records[$0] ?? FileRecord()) }))
        }
    }

    /// Updates cells and the inspector (no forwarding).
    public func applyCullingValues(_ values: [URL: FileRecord]) {
        swappedReadGuard.noteWrite(values.keys)
        let previousCount = contentController.visibleItems.count
        contentController.applyCulling(values)
        updateInspectorFromSelection()
        if previousCount != contentController.visibleItems.count { updateSubtitle(); refreshStatusBar() }
    }

    // MARK: - Open-in-viewer

    private func openInViewer(items: [BrowserItem], startIndex: Int) {
        let clamped = max(0, min(startIndex, max(0, items.count - 1)))
        WindowCoordinator.shared.openPairedViewer(
            from: self, groups: items.map(\.group), startIndex: clamped
        )
    }

    /// Edit Photo: opens the one selected photo in a viewer and starts edit mode
    /// with no tool, the way the viewer's own E does. The viewer waits until the photo is shown.
    func editSelectedPhoto() {
        let items = contentController.visibleItems
        guard contentController.gridMenuState.canEditPhoto,
              let first = contentController.selectedItems.first,
              let index = items.firstIndex(of: first) else { return }
        let viewer = WindowCoordinator.shared.openPairedViewer(
            from: self, groups: items.map(\.group), startIndex: index)
        viewer?.enterEditModeWhenShown(first.group.primary)
    }

    private func openSelectionInViewer() {
        let items = contentController.visibleItems
        guard let first = contentController.selectedItems.first,
              let index = items.firstIndex(of: first) else { return }
        openInViewer(items: items, startIndex: index)
    }

    // MARK: - File ops

    private func revealInFinder(_ items: [BrowserItem]) {
        let urls = items.map(\.url)
        guard !urls.isEmpty else { return }
        NSWorkspace.shared.activateFileViewerSelecting(urls)
    }

    /// The whole selection as one action: one toast, one
    /// undo step; the selection moves to the item after the last removed
    /// one (or before, at the end).
    func trash(_ items: [BrowserItem]) {
        guard !items.isEmpty else { return }
        let groups = items.map(\.group)
        let next = Self.selectionAfterRemoving(items.map(\.url), from: contentController.visibleItems.map(\.url))
        let ops = fileOps
        flushPendingOrientation()
        let what = groups.count == 1 ? "“\(FileNameFit.short(groups[0].displayName))”" : "\(groups.count) photos"
        let trash = OrientationWrites.trash(groups.map(\.primary), "Moving \(what) to the Trash", on: busyHost,
                                            after: trashOrder, in: trashChain) { [weak self] entry, done in
            do {
                let receipt = try await ops.trash(groups)
                await entry.trashed(receipt)
                entry.end()   // a question may follow
                done.open()
                await self?.didTrash(receipt, next: next)
            } catch {
                entry.end()
                done.open()
                let failures = await Task.detached { Self.failures(of: groups, error) }.value
                if let stayed = await self?.handleTrashFailures(failures, next: next) { self?.toast(stayed, kind: .error) }
            }
        }
        trashChain = trash.chain
        trashOrder = trash.work
    }

    /// None of them went, and there is one error for all. When it is about one
    /// file ("“a.jpg” is locked"), it counts for the others that are locked, too.
    nonisolated static func failures(of groups: [ImageGroup], _ error: any Error) -> [(group: ImageGroup, error: FileOpsError)] {
        let known = (error as? FileOpsError) ?? .io(groups[0].primary, reason: error.localizedDescription)
        var all: [(group: ImageGroup, error: FileOpsError)] = groups.map { ($0, known) }
        guard case .io(let url, let reason) = known, reason.hasPrefix("“\(url.lastPathComponent)” ") else { return all }
        for i in all.indices where !groups[i].allURLs.contains(url) {
            let file = groups[i].primary
            var info = stat()
            let isLocked = lstat(file.path, &info) == 0 && info.st_flags & UInt32(UF_IMMUTABLE) != 0
            all[i].error = .io(file, reason: isLocked ? reason.replacingOccurrences(of: "“\(url.lastPathComponent)”", with: "“\(file.lastPathComponent)”") : "")
        }
        return all
    }

    /// Waits for queued trashes (tests).
    func waitForPendingTrash() async { await trashChain?.value }

    /// The URL to select after `removed` leave `visible`: the first kept
    /// item after the last removed one, else the last kept one before.
    nonisolated static func selectionAfterRemoving(_ removed: [URL], from visible: [URL]) -> URL? {
        let gone = Set(removed)
        let indices = visible.indices.filter { gone.contains(visible[$0]) }
        guard let last = indices.max(), let first = indices.min() else { return nil }
        if let after = visible[(last + 1)...].first(where: { !gone.contains($0) }) { return after }
        return visible[..<first].last(where: { !gone.contains($0) })
    }

    /// No Trash on the volume → the permanent-delete alert (Delete removes for good).
    /// Returns what stayed and why, to be said with the rest.
    private func handleTrashFailures(_ failures: [(group: ImageGroup, error: FileOpsError)], next: URL?) async -> String? {
        var told: [String] = []
        let noTrash = failures.filter { if case .noTrash = $0.error { return true } else { return false } }
        if let first = noTrash.first {
            _ = first
            let copy = FileActionCopy.noTrashDelete(noTrash.map(\.group))
            let title = copy.message
            // The question is about these photos: one that arrives at a name
            // while it is open is not deleted.
            let seen = await SeenPhoto.stamps(of: noTrash.map(\.group))
            let choice: Int?
            if let responder = alertResponderForTesting {
                choice = responder(title)
            } else {
                choice = await ShrikeAlert.run(
                    message: title,
                    information: copy.information,
                    buttons: copy.buttons,
                    on: window
                )
            }
            if choice == 0 {
                var deleted: Set<URL> = [], stayed: [FileActionCopy.Failure] = []
                for (failure, seen) in zip(noTrash, seen) {
                    do {
                        try await SlowWork.watch("Deleting “\(FileNameFit.short(failure.group.displayName))”", on: busyHost) {
                            try await fileOps.deleteImmediately(failure.group, asSeen: seen)
                        }
                        deleted.insert(failure.group.primary)
                    } catch {
                        stayed.append((failure.group, error))
                    }
                }
                if !stayed.isEmpty { told.append(FileActionCopy.deleteFailed(stayed)) }
                removeFromList(deleted, next: next)
            }
        }
        let others = failures.filter { if case .noTrash = $0.error { return false } else { return true } }
        if !others.isEmpty { told.append(FileActionCopy.trashFailed(others.map { ($0.group, $0.error) })) }
        return told.isEmpty ? nil : told.joined(separator: " ")
    }

    /// Another window (the viewer) moved these photos to the Trash: drop
    /// them from every view at once. Keeps the selection when it is not
    /// affected, else selects the item after the last removed one.
    func dropTrashedItems(_ primaries: Set<URL>) {
        let visible = contentController.visibleItems.map(\.url)
        let kept = contentController.selectedItems.map(\.url).filter { !primaries.contains($0) }
        let next = kept.isEmpty ? Self.selectionAfterRemoving(Array(primaries), from: visible) : nil
        removeFromList(primaries, next: next)
        if !kept.isEmpty { _ = contentController.select(urls: kept) }
    }

    func removeFromList(_ primaries: Set<URL>, next: URL?) {
        guard !primaries.isEmpty else { return }
        contentController.setItems(contentController.allItems.filter { !primaries.contains($0.group.primary) })
        if let next { _ = contentController.select(url: next) }
        refreshSelectionInfo()
        updateSubtitle()
    }

    private func didTrash(_ receipt: TrashReceipt, next: URL?) async {
        let stayed = receipt.failures.isEmpty ? nil : await handleTrashFailures(receipt.failures.map { (group: $0.group, error: $0.error) }, next: next)
        guard !receipt.items.isEmpty else {
            if let stayed { toast(stayed, kind: .error) }
            return
        }
        removeFromList(Set(receipt.trashedGroups.map(\.primary)), next: next)
        guard let undo = window?.undoManager else { return }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.undoTrash(receipt) }
        }
        undo.setActionName("Move to Trash")
        var content = ToastContent.trashed([FileActionCopy.movedToTrash(receipt.trashedGroups), stayed].compactMap { $0 }.joined(separator: " "))
        if stayed != nil { content.kind = .error }
        undoToast(BackupNotice.toast(content, notSaved: receipt.backupsNotSaved, of: receipt.trashedGroups.count))
    }

    private func undoTrash(_ receipt: TrashReceipt) {
        let ops = fileOps
        let name = receipt.trashedGroups.first?.displayName ?? ""
        let originals = receipt.trashedGroups.map(\.primary)
        trashChain = OrientationWrites.fileWork(.move, originals, after: trashChain) { [weak self] entry in
            do {
                let result = try await SlowWork.watch("Putting back “\(FileNameFit.short(name))”", on: self?.busyHost) { try await ops.restore(receipt) }
                await entry.went(result.photos.map { ($0.source.primary, $0.now.primary) })
                entry.end()
                guard let self else { return }
                guard let first = result.photos.first else {
                    self.toast("Couldn't put back “\(FileNameFit.short(name))”.", kind: .error)
                    return
                }
                if let folder = self.currentFolder {
                    self.pendingSelection = first.now.primary
                    self.navigate(to: folder, updateHistory: false)
                }
                self.toast(BackupNotice.toast(FileActionCopy.putBack(result),
                                              notSaved: result.backupsNotSaved, of: result.groups.count))
                self.toastHost.arePutBack(result)
            } catch {
                self?.toast(FileActionCopy.putBackFailed(name, error: error), kind: .error)
            }
        }
    }

    // MARK: - Status bar + inspector

    /// The inspector, then the status bar: a selection change sets each
    /// of them once.
    func refreshSelectionInfo() {
        updateInspectorFromSelection()
        refreshStatusBar()
    }

    /// One selected: "DSC_0042.jpg · 6000 × 4000 · 12.4 MB". A JPEG or PNG
    /// listing has no pixel size; the header read has it
    /// ("dimensions only if known"). While that read is in flight (inside
    /// its short wait) the old text stays: the read sets the text once,
    /// never a short text and then a longer one.
    func refreshStatusBar() {
        if let sortProgressText {
            bottomBar.setStatus(sortProgressText)
            return
        }
        let selected = contentController.shownItems
        guard selected.count == 1, let item = selected.first,
              item.pixelWidth == nil || item.pixelHeight == nil else {
            bottomBar.setStatus(BrowserBottomBar.statusText(selected))
            return
        }
        if case .hit(let info) = photoInfoCache.lookup(item) {
            bottomBar.setStatus(BrowserBottomBar.statusText([item], headerSize: info?.headerSize))
            return
        }
        if awaitingHeaderURL == item.url { return }
        bottomBar.setStatus(BrowserBottomBar.statusText(selected))
    }

    /// Publishes the inspector once per selection change.
    /// One photo: its Capture rows come from the header cache
    /// when it was read before; a new photo waits for its header read (off
    /// the main thread, up to `headerWait`). A slower read publishes the
    /// Capture section with the rows it showed, values blank, and fills
    /// them in place when the read ends: the section never goes away and
    /// comes back between two photos.
    func updateInspectorFromSelection() {
        let items = contentController.shownItems
        let state: InspectorState
        if items.isEmpty {
            // The folder, never the first photo.
            if let folder = currentFolder {
                state = .folder(name: folder.lastPathComponent,
                                visible: contentController.visibleItems.count,
                                total: contentController.allItems.count,
                                path: UserFacingPath.string(folder))
            } else {
                state = .empty
            }
        } else {
            state = InspectorState.reduce(items)
        }
        // The same selection again while its read is in flight: that read
        // publishes it.
        if inspectorInfoTask != nil, let pending = pendingInspectorState, pending == state { return }
        inspectorInfoTask?.cancel()
        inspectorTimeoutTask?.cancel()
        inspectorInfoTask = nil
        inspectorTimeoutTask = nil
        pendingInspectorState = nil
        awaitingHeaderURL = nil
        selectionGeneration &+= 1
        guard state.count == 1, let url = state.previewURL, let item = items.first else {
            selectionLocation = nil
            inspectorController.update(state)
            return
        }
        if case .hit(let info) = photoInfoCache.lookup(item) {
            // Show in Maps is enabled only when the item has GPS.
            selectionLocation = KnownLocation(url: url, coordinate: info?.gps)
            inspectorController.update(Self.filled(state, with: info))
            return
        }
        selectionLocation = nil
        let generation = selectionGeneration
        awaitingHeaderURL = url
        pendingInspectorState = state
        let read: Task<PhotoInfo?, Never>
        if let current = headerRead, current.url == url {
            read = current.task
        } else {
            read = Task.detached(priority: .userInitiated) { try? PhotoInfo.readSync(url) }
            headerRead = (url, read)
            headerReadCount += 1
        }
        inspectorTimeoutTask = Task { [weak self] in
            guard let wait = self?.headerWait else { return }
            try? await Task.sleep(for: wait)
            guard !Task.isCancelled, let self, self.selectionGeneration == generation,
                  self.awaitingHeaderURL == url else { return }
            self.awaitingHeaderURL = nil
            self.inspectorController.update(self.inspectorController.keepingCaptureShape(state))
            self.refreshStatusBar()
        }
        inspectorInfoTask = Task { [weak self] in
            let info = await read.value
            guard let self else { return }
            // Kept even when the selection moved on: a later click on this
            // photo fills at once.
            self.photoInfoCache.store(info, for: item)
            if self.headerRead?.url == url { self.headerRead = nil }
            guard !Task.isCancelled, self.selectionGeneration == generation else { return }
            self.inspectorTimeoutTask?.cancel()
            self.inspectorTimeoutTask = nil
            self.pendingInspectorState = nil
            self.awaitingHeaderURL = nil
            self.selectionLocation = KnownLocation(url: url, coordinate: info?.gps)
            self.inspectorController.update(Self.filled(state, with: info))
            self.refreshStatusBar()
        }
    }

    /// `state` with the Capture and Location rows of `info`, and the size
    /// the header gave when the listing has none.
    nonisolated static func filled(_ state: InspectorState, with info: PhotoInfo?) -> InspectorState {
        guard let info else { return state }
        var filled = state
        filled.capture = InspectorRows.capture(info)
        filled.location = InspectorRows.location(info)
        filled.coordinate = info.gps
        filled.colorProfile = info.colorProfileName
        if filled.commonWidth == nil || filled.commonHeight == nil, let size = info.headerSize {
            filled.commonWidth = size.width
            filled.commonHeight = size.height
        }
        return filled
    }

#if DEBUG
    /// Test seam: the bottom bar's status text.
    var statusTextForTesting: String { bottomBar.statusField.stringValue }
#endif

#if DEBUG
    /// Waits for the inspector's header read (tests).
    func waitForInspectorInfo() async { await inspectorInfoTask?.value }
#endif

    // MARK: - Toasts

    private func flashToast(_ message: String) { toast(message) }

    /// Shows `message` in the Browser's toast.
    public func toast(
        _ message: String, kind: ToastContent.Kind = .text,
        actionTitle: String? = nil, progress: Double? = nil, action: (@MainActor () -> Void)? = nil
    ) {
        if toastHost.superview == nil { toastHost.install(in: contentController.view) }
        var content = ToastContent(message, kind: kind, actionTitle: actionTitle)
        content.progress = progress
        toastHost.show(content, action: action)
    }

    /// Shows a Copy / Move result in its own band above the photos for a few
    /// seconds. `undo` adds an Undo button. A newer result replaces the older.
    func showTransferNotice(_ text: String, undo: (@MainActor () -> Void)? = nil) {
        transferNoticeDismiss?.cancel()
        var buttons: [(String, () -> Void)] = []
        if let undo {
            buttons.append(("Undo", { [weak self] in
                self?.hideTransferNotice()
                undo()
            }))
        }
        transferNotice.show(text, buttons: buttons)
        if let element: Any = window ?? NSApp {
            NSAccessibility.post(element: element, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.medium.rawValue])
        }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.hideTransferNotice() }
        }
        transferNoticeDismiss = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.transferNoticeSeconds, execute: work)
    }

    /// A copy / move where photos failed or are not where one would look: the
    /// band stays until the user closes it (or the next copy / move takes its
    /// place). People erase a card after copying it, so this must not
    /// disappear by itself.
    func showTransferFailure(_ text: String, kind: InlineNotice.Kind = .error, buttons: [(String, () -> Void)]) {
        transferNoticeDismiss?.cancel()
        transferNoticeDismiss = nil
        transferNotice.show(text, kind: kind, buttons: buttons + [("Close", { [weak self] in self?.hideTransferNotice() })])
        if let element: Any = window ?? NSApp {
            let priority: NSAccessibilityPriorityLevel = kind == .error ? .high : .medium
            NSAccessibility.post(element: element, notification: .announcementRequested,
                                 userInfo: [.announcement: text, .priority: priority.rawValue])
        }
    }

    func showTransferProgress(_ content: ToastContent) -> TransferProgressTicket {
        transferNoticeDismiss?.cancel()
        transferNoticeDismiss = nil
        transferProgressGeneration &+= 1
        transferNotice.showProgress(content.message, fraction: content.progressIsIndeterminate ? nil : content.progress)
        return TransferProgressTicket(owner: self, generation: transferProgressGeneration)
    }

    func updateTransferProgress(_ content: ToastContent, matching ticket: TransferProgressTicket) -> TransferProgressTicket? {
        guard ownsTransferProgress(ticket) else { return nil }
        transferProgressGeneration &+= 1
        transferNotice.showProgress(content.message, fraction: content.progressIsIndeterminate ? nil : content.progress)
        return TransferProgressTicket(owner: self, generation: transferProgressGeneration)
    }

    func dismissTransferProgress(matching ticket: TransferProgressTicket) {
        guard ownsTransferProgress(ticket) else { return }
        transferNotice.show(nil)
    }

    func ownsTransferProgress(_ ticket: TransferProgressTicket) -> Bool {
        ticket.owner === self && ticket.generation == transferProgressGeneration && transferNotice.isShowingProgress
    }

    func hideTransferNotice() {
        transferNoticeDismiss?.cancel()
        transferNoticeDismiss = nil
        transferNotice.show(nil)
    }

    /// Shows a ready-made toast content.
    public func toast(_ content: ToastContent, action: (@MainActor () -> Void)? = nil) {
        if toastHost.superview == nil { toastHost.install(in: contentController.view) }
        toastHost.show(content, action: action)
    }

    /// The toast view, in its place: it is put there with the first toast.
    var busyHost: ToastHostView {
        if toastHost.superview == nil { toastHost.install(in: contentController.view) }
        return toastHost
    }

    /// The Undo toast of the action just registered (it undoes only that action).
    func undoToast(_ content: ToastContent) {
        if toastHost.superview == nil { toastHost.install(in: contentController.view) }
        toastHost.showUndo(content, mark: undoTopMark, manager: window?.undoManager)
    }

    /// Selects `url` and scrolls it into view (return from the viewer).
    public func select(url: URL) {
        if !contentController.select(url: url) { pendingSelection = url }
    }

    /// The paired viewer moved to `folder`: follow it.
    public func follow(folder: URL, selecting: URL?) {
        pendingSelection = selecting
        navigate(to: folder)
    }

    func updateSubtitle() {
        window?.subtitle = WindowTitles.browserSubtitle(
            visible: contentController.visibleItems.count,
            total: contentController.allItems.count
        )
    }

    // MARK: - Key handling

    public func handleKey(_ event: NSEvent) -> Bool {
        let snap = KeyEventSnapshot.from(event, isKeyUp: false)

        // Special: search field focus goes through the normal responder chain.
        if NSApp?.keyWindow?.firstResponder is NSText,
           window?.firstResponder !== contentController.view {
            return false
        }
        return handleKeySnapshot(snap)
    }

    /// The key path without an `NSEvent` (tests drive it directly).
    @discardableResult
    func handleKeySnapshot(_ snap: KeyEventSnapshot) -> Bool {
        // Esc while a copy / move shows its progress: stop the rest.
        if chordPrefix == nil, snap.key == "\u{1b}", transfers.cancelRunning() { return true }
        // Home / End select the first / last photo (the keys did nothing before).
        if chordPrefix == nil, !snap.isKeyUp, snap.keyCode == 115 || snap.keyCode == 119,
           snap.flags.intersection([.command, .control, .option, .shift]).isEmpty {
            let count = contentController.visibleItems.count
            contentController.moveSelection(snap.keyCode == 115 ? -count : count)
            return true
        }
        var resolved = BrowserKeyMap.action(for: snap, preset: ShortcutTable.livePreset, chordPrefix: chordPrefix)
        // A key that doesn't continue the chord cancels it and is handled
        // normally.
        if resolved == nil, chordPrefix != nil {
            clearChord()
            resolved = BrowserKeyMap.action(for: snap, preset: ShortcutTable.livePreset, chordPrefix: nil)
        }
        guard let action = resolved else {
            // Mac preset: a plain ⌫ / ⌦ trashes nothing; one hint per run.
            return TrashKeyHint.handle(snap, preset: ShortcutTable.livePreset, responder: window?.firstResponder,
                                       toast: { [weak self] in self?.toast($0) })
        }
        if chordPrefix != nil { clearChord() }
        dispatch(action)
        return true
    }

    func dispatch(_ action: BrowserAction) {
        switch action {
        case .selectNext:        contentController.moveSelection(1)
        case .selectPrev:        contentController.moveSelection(-1)
        case .selectDown:        contentController.moveSelection(gridStepDown())
        case .selectUp:          contentController.moveSelection(-gridStepDown())
        case .openInViewer:      openSelectionInViewer()
        case .upOneFolder:       goUpOneFolder()
        case .goBack:            goBack()
        case .goForward:         goForward()
        case .copyImage:         copySelectionFiles()
        case .selectAll:         contentController.selectAll()
        case .deselectAll:       contentController.deselectAll()
        case .focusSearch:       focusSearch()
        case .viewModeGrid:      chooseMode(.grid)
        case .viewModeFilmstrip: chooseMode(.filmstrip)
        case .viewModeList:      chooseMode(.list)
        case .cycleSort:         cycleSortKey()
        case .rate(let n):       applyRating(n, to: contentController.selectedItems)
        case .toggleFlag:        toggleFlagOnSelection()
        case .copyPath:          copySelectionPath()
        case .revealInFinder:    revealInFinder(contentController.selectedItems)
        case .deleteToTrash:     trash(contentController.selectedItems)
        case .beginCopyChord:    startChord("c")
        case .beginMoveChord:    startChord("m")
        case .copyToFolder:      startChord("c")
        case .moveToFolder:      startChord("m")
        case .fileToFolder(let verb, let choice): fileToFolder(verb, choice)
        case .cancelChord:       clearChord()
        case .rename:            renameSelection()
        case .editTags:          showTagEditor()
        case .toggleViewer:      openSelectionInViewer()
        case .openExternalEditor(let slot): openSelectionInExternalEditor(slot: slot)
        case .showInMaps:        showSelectionInMaps()
        case .toggleRAWFile:     toggleRAWFile()
        case .compare:           openCompare()
        case .print:             printSelection()
        }
    }

    /// Open in External Editor N: every selected item, one file each (a
    /// RAW+JPEG pair follows the editor's Send RAW).
    func openSelectionInExternalEditor(slot: Int) {
        let groups = contentController.selectedItems.map(\.group)
        guard !groups.isEmpty else { return }
        externalEditorLaunch = ExternalEditors.open(groups: groups, slot: slot) { [weak self] content, action in
            self?.toast(content.message, kind: content.kind, actionTitle: content.actionTitle, action: action)
        }
    }

    /// The one selected item's GPS, when it has been read and has one.
    var selectedCoordinate: PhotoInfo.Coordinate? {
        let items = contentController.selectedItems
        guard items.count == 1, let known = selectionLocation,
              known.url == items[0].url else { return nil }
        return known.coordinate
    }

    /// Show in Maps for the one selected item, or the "no location" toast
    /// (the key works before the header read has finished).
    func showSelectionInMaps() {
        let items = contentController.selectedItems
        guard items.count == 1 else { return }
        let url = items[0].url
        if let known = selectionLocation, known.url == url {
            openMaps(known.coordinate, file: url)
            return
        }
        Task { [weak self] in
            let coordinate = await ShowInMaps.readLocation(of: url)
            guard let self, self.contentController.selectedItems.map(\.url) == [url] else { return }
            self.selectionLocation = KnownLocation(url: url, coordinate: coordinate)
            self.openMaps(coordinate, file: url)
        }
    }

    private func openMaps(_ coordinate: PhotoInfo.Coordinate?, file: URL) {
        if let coordinate, ShowInMaps.open(coordinate, file: file) { return }
        toast(ShowInMaps.noLocation)
    }

    /// Under XCTest a window starts in Grid unless a test turns this on: the
    /// view commands many tests run would otherwise change the next test's
    /// window (the same reason the split's autosave is off under XCTest).
    nonisolated(unsafe) static var restoresViewModeUnderTests = false

    /// The mode a new window starts in: the last one the user chose.
    static var savedViewMode: BrowserViewMode {
        if ShrikeDataPaths.isRunningTests && !restoresViewModeUnderTests { return .grid }
        return BrowserViewMode(rawValue: Prefs.browserViewMode) ?? .grid
    }

    /// The user picked a view (menu, key, toolbar): shown, and kept for the
    /// next window and the next launch (`Prefs.browserViewMode`).
    func chooseMode(_ mode: BrowserViewMode) {
        setMode(mode)
        Prefs.browserViewMode = mode.rawValue
    }

    func setMode(_ mode: BrowserViewMode) {
        contentController.setMode(mode)
        viewModeGroup?.selectedIndex = mode.rawValue
        bottomBar.setSliderHidden(mode != .grid)
    }

    private func gridStepDown() -> Int {
        // A reasonable approximation: in grid mode, one "row" ≈ visible
        // columns. Without full layout introspection, fall back to 4.
        switch contentController.mode {
        case .grid:      return 4
        case .filmstrip: return 1
        case .list:      return 1
        }
    }

    private func goUpOneFolder() {
        guard let current = currentFolder else { return }
        let parent = current.deletingLastPathComponent()
        guard parent.path != current.path, !isAtWorkspaceRoot else { return }
        navigate(to: parent)
    }

    /// ⌘C: the selected files on the pasteboard (pastes as images in
    /// most apps; Finder pastes the files).
    private func copySelectionFiles() {
        let groups = contentController.selectedItems.map(\.group)
        guard !groups.isEmpty else { return }
        PhotoPasteboard.write(groups, to: .general)
        flashToast(groups.count == 1 ? "Copied" : "Copied \(groups.count) items")
    }

    private func copySelectionPath() {
        let items = contentController.selectedItems
        guard let first = items.first else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(first.url.path, forType: .string)
        flashToast("Copied path")
    }

    // MARK: - Chord handling

    func startChord(_ prefix: Character) {
        chordPrefix = prefix
        chordExpiry?.cancel()
        chordExpiry = nil
        // `C` / `M`: no timeout; the HUD shows after 250 ms.
        if let verb = FileChord.verb(for: prefix) {
            transfers.armHUD(verb)
            return
        }
        chordExpiry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            if Task.isCancelled { return }
            await MainActor.run { self?.clearChord() }
        }
    }

    func clearChord() {
        chordPrefix = nil
        chordExpiry?.cancel()
        chordExpiry = nil
        transfers.dismissHUD()
    }

    // MARK: - History

    public func goBack() {
        guard let prev = backStack.popLast() else { return }
        if let current = currentFolder { forwardStack.append(current) }
        navigate(to: prev, updateHistory: false)
    }

    public func goForward() {
        guard let next = forwardStack.popLast() else { return }
        if let current = currentFolder { backStack.append(current) }
        navigate(to: next, updateHistory: false)
    }
}

// MARK: - NSToolbarDelegate

extension BrowserWindowController: NSToolbarDelegate, NSToolbarItemValidation {

    public func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        BrowserToolbarLayout.defaultItems
    }

    public func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        BrowserToolbarLayout.defaultItems + [
            BrowserToolbarID.openInViewer,
            .flexibleSpace,
            .space,
        ]
    }

    public func toolbar(
        _ toolbar: NSToolbar,
        itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
        willBeInsertedIntoToolbar flag: Bool
    ) -> NSToolbarItem? {
        switch itemIdentifier {
        case .sidebarTrackingSeparator:
            // The window's content controller wraps the split (the bottom
            // bar sits under it), so name the split view here.
            return NSTrackingSeparatorToolbarItem(
                identifier: itemIdentifier, splitView: splitController.splitView, dividerIndex: 0
            )
        case .inspectorTrackingSeparator:
            return NSTrackingSeparatorToolbarItem(
                identifier: itemIdentifier, splitView: splitController.splitView, dividerIndex: 1
            )
        case BrowserToolbarID.backForward:
            return makeHistoryGroup(itemIdentifier)
        case BrowserToolbarID.viewMode:
            return makeViewModeGroup(itemIdentifier)
        case BrowserToolbarID.sort:
            let item = NSMenuToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "arrow.up.arrow.down", accessibilityDescription: "Sort")
            item.showsIndicator = true
            item.menu = makeSortMenu()
            // The » row: a glyph and the same rows.
            let menuForm = NSMenuItem(title: "Sort", action: nil, keyEquivalent: "")
            menuForm.image = item.image
            menuForm.submenu = makeSortMenu()
            item.menuFormRepresentation = menuForm
            item.label = "Sort"
            item.visibilityPriority = .high
            item.paletteLabel = "Sort"
            item.toolTip = "Sort By"
            sortToolbarItem = item
            return item
        case BrowserToolbarID.filter:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.view = filterButton
            LiveTooltips.shared.bind(filterButton, command: .filter, context: .browser)
            item.label = "Filter"
            item.visibilityPriority = .high
            item.paletteLabel = "Filter"
            let menuForm = NSMenuItem(title: "Filter…", action: #selector(showFilterPopover(_:)), keyEquivalent: "")
            menuForm.target = self
            menuForm.image = filterButton.image
            item.menuFormRepresentation = menuForm
            filterToolbarItem = item
            return item
        case BrowserToolbarID.search:
            // A plain item with the field always open.
            // NSSearchToolbarItem stayed a button beside the inspector's
            // tracking separator (⌘F, Find… and a click did nothing), and
            // ⌘F then moved the keys to a field that was not on screen.
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            searchField.translatesAutoresizingMaskIntoConstraints = false
            searchFieldWidthConstraint.isActive = true
            item.view = searchField
            item.label = "Search"
            item.paletteLabel = "Search"
            // Search gives way first when the window is narrow;
            // every other item is `.high`.
            item.visibilityPriority = .low
            LiveTooltips.shared.bind(searchField, command: .find, context: .browser,
                                     title: "Matches file names in this folder. Subfolders are not searched.")
            searchToolbarItem = item
            return item
        case BrowserToolbarID.inspector:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "info.circle", accessibilityDescription: "Info")
            item.isBordered = true
            item.target = self
            item.action = #selector(toolbarToggleInspector(_:))
            // The » row: the glyph and a check mark while the inspector
            // shows (`validateMenuItem`).
            let menuForm = NSMenuItem(title: "Info", action: #selector(toolbarToggleInspector(_:)), keyEquivalent: "")
            menuForm.target = self
            menuForm.image = item.image
            item.menuFormRepresentation = menuForm
            item.label = "Info"
            item.visibilityPriority = .high
            item.paletteLabel = "Info"
            LiveTooltips.shared.bind(item, command: .toggleInspector, context: .browser)
            return item
        case BrowserToolbarID.openInViewer:
            let item = NSToolbarItem(itemIdentifier: itemIdentifier)
            item.image = NSImage(systemSymbolName: "photo", accessibilityDescription: "Open in Viewer")
            item.isBordered = true
            item.target = self
            item.action = #selector(toolbarOpenInViewer(_:))
            item.label = "Open"
            item.paletteLabel = "Open in Viewer"
            LiveTooltips.shared.bind(item, command: .openSelection, context: .browser)
            return item
        default:
            return nil
        }
    }

    private func makeHistoryGroup(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItemGroup {
        let images = ["chevron.left", "chevron.right"].map {
            NSImage(systemSymbolName: $0, accessibilityDescription: nil) ?? NSImage()
        }
        let group = NSToolbarItemGroup(
            itemIdentifier: identifier, images: images, selectionMode: .momentary,
            labels: ["Back", "Forward"], target: self, action: #selector(toolbarHistory(_:))
        )
        group.isNavigational = true
        // Validation would enable both halves through the group; the
        // history stacks drive them instead (`updateHistoryButtons`).
        group.autovalidates = false
        for item in group.subitems { item.autovalidates = false }
        group.label = "Back/Forward"
        group.visibilityPriority = .high
        group.paletteLabel = "Back/Forward"
        for (item, command) in zip(group.subitems, [ShrikeCommand.back, .forward]) {
            LiveTooltips.shared.bind(item, command: command, context: .browser)
        }
        group.menuFormRepresentation = overflowSubmenu("Back/Forward", symbol: "chevron.left.chevron.right", rows: [
            (.back, "Back", "chevron.left"), (.forward, "Forward", "chevron.right"),
        ])
        historyGroup = group
        updateHistoryButtons()
        return group
    }

    private func makeViewModeGroup(_ identifier: NSToolbarItem.Identifier) -> NSToolbarItemGroup {
        // Each segment needs its own VoiceOver name (the Filmstrip one had none).
        let names = ["Grid view", "Filmstrip view", "List view"]
        let images = zip(BrowserToolbarLayout.viewModeSymbols, names).map {
            NSImage(systemSymbolName: $0, accessibilityDescription: $1) ?? NSImage()
        }
        let group = NSToolbarItemGroup(
            itemIdentifier: identifier, images: images, selectionMode: .selectOne,
            labels: ["Grid", "Filmstrip", "List"], target: self, action: #selector(toolbarViewMode(_:))
        )
        group.label = "View"
        group.visibilityPriority = .high
        group.paletteLabel = "View Mode"
        group.selectedIndex = contentController.mode.rawValue
        let commands: [ShrikeCommand] = [.viewAsGrid, .viewAsFilmstrip, .viewAsList]
        for (item, command) in zip(group.subitems, commands) {
            LiveTooltips.shared.bind(item, command: command, context: .browser)
        }
        // The » row: the check mark sits on the current mode
        // (`validateMenuItem` → `menuState`).
        let titles = ["Grid", "Filmstrip", "List"]
        group.menuFormRepresentation = overflowSubmenu(
            "View", symbol: BrowserToolbarLayout.viewModeSymbols[0],
            rows: (0..<3).map { (commands[$0], titles[$0], BrowserToolbarLayout.viewModeSymbols[$0]) })
        viewModeGroup = group
        updateToolbarRoom()
        return group
    }

    /// A » menu row for a toolbar group: a glyph and a submenu of command
    /// rows, each with its own glyph. The rows run through
    /// `performShrikeCommand` and `validateMenuItem`, like the main menu.
    private func overflowSubmenu(_ title: String, symbol: String,
                                 rows: [(ShrikeCommand, String, String)]) -> NSMenuItem {
        let row = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        row.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        let menu = NSMenu(title: title)
        for (command, rowTitle, rowSymbol) in rows {
            let item = NSMenuItem(title: rowTitle, action: ShrikeMainMenu.commandAction, keyEquivalent: "")
            item.representedObject = command.rawValue
            item.target = self
            item.image = NSImage(systemSymbolName: rowSymbol, accessibilityDescription: rowTitle)
            menu.addItem(item)
        }
        row.submenu = menu
        return row
    }

    /// The View ▸ Sort By menu, as the Sort item's menu.
    /// Keys stay in the main menu only (they follow the shortcut preset).
    func makeSortMenu() -> NSMenu {
        let menu = NSMenu(title: "Sort By")
        for command in BrowserToolbarLayout.sortCommands {
            let item = NSMenuItem(title: command.title, action: ShrikeMainMenu.commandAction, keyEquivalent: "")
            item.representedObject = command.rawValue
            item.target = self
            menu.addItem(item)
        }
        menu.addItem(.separator())
        for (tag, title) in [(0, "Ascending"), (1, "Descending")] {
            let item = NSMenuItem(title: title, action: #selector(setSortDirection(_:)), keyEquivalent: "")
            item.tag = tag
            item.target = self
            menu.addItem(item)
        }
        return menu
    }

    /// Index of the clicked part of a toolbar group.
    private func clickedIndex(_ sender: Any?, in group: NSToolbarItemGroup?) -> Int {
        if let item = sender as? NSToolbarItem, let group, let index = group.subitems.firstIndex(of: item) {
            return index
        }
        return (sender as? NSToolbarItemGroup)?.selectedIndex ?? group?.selectedIndex ?? -1
    }

    @objc func toolbarHistory(_ sender: Any?) {
        switch clickedIndex(sender, in: historyGroup) {
        case 0: goBack()
        case 1: goForward()
        default: break
        }
    }

    @objc func toolbarViewMode(_ sender: Any?) {
        guard let mode = BrowserViewMode(rawValue: clickedIndex(sender, in: viewModeGroup)) else { return }
        chooseMode(mode)
    }

    @objc func toolbarToggleInspector(_ sender: Any?) {
        perform(.toggleInspector)
    }

    @objc private func toolbarOpenInViewer(_ sender: Any?) {
        openSelectionInViewer()
    }

    public func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        if let group = historyGroup, let index = group.subitems.firstIndex(of: item) {
            return index == 0 ? !backStack.isEmpty : !forwardStack.isEmpty
        }
        if item.itemIdentifier == BrowserToolbarID.openInViewer {
            return !contentController.selectedItems.isEmpty
        }
        if item.itemIdentifier == BrowserToolbarID.inspector, let tip = item.toolTip {
            // The help text names what the click does now (like the viewer's).
            let want = isInspectorCollapsed ? "Show Info" : "Hide Info"
            let other = isInspectorCollapsed ? "Hide Info" : "Show Info"
            if tip.contains(other) { item.toolTip = tip.replacingOccurrences(of: other, with: want) }
        }
        return true
    }
}

// MARK: - FolderTreeDelegate

extension BrowserWindowController: FolderTreeDelegate {

    public func folderTreeDidSelect(_ selection: FolderSelection) {
        // Clear filter + search on folder change. Sort persists.
        clearSearchForNewFolder()
        navigate(to: selection.url)
    }

    public func folderTreeRequestReveal(_ url: URL) {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    /// An alert title: sentence case.
    static let newFolderAlertTitle = "New folder"

    public func folderTreeRequestNewFolder(parent: URL) {
        // Simple sheet-less prompt via NSAlert.
        let alert = NSAlert()
        alert.messageText = Self.newFolderAlertTitle
        alert.informativeText = "Create a new folder inside \(parent.lastPathComponent):"
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 22))
        input.placeholderString = "Untitled"
        alert.accessoryView = input
        alert.addButton(withTitle: "Create")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let name = input.stringValue.isEmpty ? "Untitled" : input.stringValue
        let url = parent.appendingPathComponent(name, isDirectory: true)
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false
            )
            treeController.folderCreated(url)
        } catch {
            flashToast("Couldn't create folder: \(error.localizedDescription)")
        }
    }

    /// A disk came or went. If the folder on screen was on a disk that is no
    /// longer mounted, the Browser says "folder gone";
    /// the sidebar has already cleared its selection.
    public func folderTreeVolumesDidChange() {
        checkCurrentVolumeStillThere()
        // The mount point can outlive the notification by a moment.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            self?.checkCurrentVolumeStillThere()
        }
    }

    /// The mount check runs off the main thread; the answer is
    /// dropped when the window shows another folder or state by then.
    private func checkCurrentVolumeStillThere() {
        guard !browserDidClose, let folder = currentFolder, !contentController.isShowingFolderGone,
              folder.standardizedFileURL.path.hasPrefix("/Volumes/") else { return }
        Task { @MainActor [weak self] in
            guard let disk = await Task.detached(operation: { Self.goneVolumeName(of: folder) }).value,
                  let self, !self.browserDidClose, self.currentFolder == folder,
                  !self.contentController.isShowingFolderGone else { return }
            self.showFolderGone(folder, disk: disk)
        }
    }

    public func folderTreeRequestOpenInNewWindow(_ url: URL) {
        WindowCoordinator.shared.openBrowser(at: url, selecting: nil, services: services).window?.makeKeyAndOrderFront(nil)
    }

    /// Return, Enter and ⌘↓ in the sidebar: the photos take the keys, with
    /// the first photo selected if none is. Nothing opens in the viewer.
    func focusPhotosFromSidebar() {
        guard let window, window.attachedSheet == nil else { return }
        window.makeFirstResponder(contentController.focusView)
        if contentController.selectedItems.isEmpty { contentController.selectFirstOnOpen() }
    }

    public func folderTreeRequestAddBookmark(_ url: URL) {
        treeController.addFavorite(url)
    }

    public func folderTreeToast(_ message: String) {
        toast(message)
    }

    public func folderTreeRequestTransfer(_ verb: FileVerb, groups: [ImageGroup], to folder: URL) {
        transfer(verb, groups, to: folder)
    }

    /// ⌘D: the current folder goes into Favorites.
    func addCurrentFolderToFavorites() {
        guard let folder = currentFolder else { return }
        treeController.addFavorite(folder)
    }

#if DEBUG
    /// Test seam: the sidebar.
    var treeControllerForTesting: FolderTreeViewController { treeController }
#endif
}

// MARK: - BrowserContentDelegate

extension BrowserWindowController: BrowserContentDelegate {

    /// Runs in the click's main-thread turn, before the selection ring
    /// draws: budget under 16 ms. Everything slow (preview, EXIF, disk
    /// space) is read off the main thread afterwards.
    public func browserContentDidSelect(_ items: [BrowserItem]) {
        let signpost = ShrikeSignposts.browser.begin("browserSelectionChange")
        defer { ShrikeSignposts.browser.end("browserSelectionChange", signpost) }
        refreshSelectionInfo()
        prefetchPanelImages(around: items)
    }

    public func browserContentDidOpen(_ items: [BrowserItem], startingAt index: Int) {
        openInViewer(items: items, startIndex: index)
    }

    public func browserContentRequestsRevealInFinder(_ items: [BrowserItem]) {
        revealInFinder(items)
    }

    public func browserContentRequestsTrash(_ items: [BrowserItem]) {
        trash(items)
    }

    public func browserContentRequestsRate(_ items: [BrowserItem], to rating: Int) {
        applyRating(rating, to: items)
    }

    public func browserContentRequestsFlag(_ items: [BrowserItem], flag: Bool) {
        applyFlag(flag, to: items)
    }

    public func browserContentDidChangeMode(_ mode: BrowserViewMode) {
        viewModeGroup?.selectedIndex = mode.rawValue
        bottomBar.setSliderHidden(mode != .grid)
    }
}

// MARK: - NSWindowDelegate

extension BrowserWindowController: NSWindowDelegate {

    public func windowDidResize(_ notification: Notification) {
        layoutNoticeStack()
    }

    public func windowWillClose(_ notification: Notification) {
        persistenceBanner?.dispose()
        persistenceBanner = nil
        // A plain `close()` (not `performClose`) leaves a shown popover
        // open, and the popover then keeps the window alive for good.
        if let popover = filterPopover {
            filterPopover = nil
            popover.close()
        }
        chromeTextObservation = nil
        browserDidClose = true
        folderRequestGeneration &+= 1
        listingTask?.cancel()
        listingTask = nil
        subfolderCheckTask?.cancel()
        subfolderCheckTask = nil
        subtitleLoadingTask?.cancel()
        subtitleLoadingTask = nil
        treeController.shutDown()
        stopWatching()
        // Give the autosave name back, so the next new Browser
        // can own it (saves its size) even while this object lives on.
        windowFrameAutosaveName = ""
    }
}

// MARK: - BrowserWindow subclass

/// Custom `NSWindow` that routes `keyDown` through the owning controller so
/// `BrowserKeyMap` shortcuts fire regardless of which pane holds first
/// responder. Follows the same pattern as `ViewerWindow`.
@MainActor
final class BrowserWindow: NSWindow {

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func keyDown(with event: NSEvent) {
        // Let text fields (search) and editable controls keep their keystrokes.
        if let responder = firstResponder,
           responder is NSText || responder is NSTextField {
            super.keyDown(with: event)
            return
        }
        if let controller = windowController as? BrowserWindowController,
           controller.routeKeyDown(event) {
            return
        }
        super.keyDown(with: event)
    }
}

extension BrowserWindowController: NSPopoverDelegate {
    public func popoverWillClose(_ notification: Notification) {
        guard (notification.object as? NSPopover) === filterPopover else { return }
        noteFilterPopoverWillClose(by: NSApp?.currentEvent)
    }

    public func popoverDidClose(_ notification: Notification) {
        // The close is animated: a newer popover may already be stored.
        guard (notification.object as? NSPopover) === filterPopover else { return }
        filterPopover = nil
    }
}

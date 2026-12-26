//
//  FolderTreeViewController.swift
//  ShrikeUI
//
//  Left-pane folder tree in the browser window. `NSOutlineView` with the
//  sourceList style. Populated by `FolderTreeDataSource`.
//

import AppKit
import Foundation
import ShrikeCore
import ShrikeIO

@MainActor
public protocol FolderTreeDelegate: AnyObject {
    func folderTreeDidSelect(_ selection: FolderSelection)
    func folderTreeRequestReveal(_ url: URL)
    func folderTreeRequestNewFolder(parent: URL)
    func folderTreeRequestAddBookmark(_ url: URL)
    /// Shows `message` in the window's toast (missing favorite, eject
    /// failure).
    func folderTreeToast(_ message: String)
    /// "Open in New Window" on a row: a new Browser on that folder.
    func folderTreeRequestOpenInNewWindow(_ url: URL)
    /// The list of mounted disks changed and the sidebar was rebuilt.
    func folderTreeVolumesDidChange()
    /// Images dropped on a folder row are moved or copied
    /// there through `FileOps` (undo, toasts, conflicts).
    func folderTreeRequestTransfer(_ verb: FileVerb, groups: [ImageGroup], to folder: URL)
}

public extension FolderTreeDelegate {
    func folderTreeRequestOpenInNewWindow(_ url: URL) {}
    func folderTreeVolumesDidChange() {}
    func folderTreeRequestTransfer(_ verb: FileVerb, groups: [ImageGroup], to folder: URL) {}
}

@MainActor
public final class FolderTreeViewController: NSViewController {

    public let dataSource: FolderTreeDataSource
    public weak var delegate: (any FolderTreeDelegate)?

    private let outlineView: SidebarOutlineView
    private let scrollView: NSScrollView

    /// Sources.
    public let favorites: FavoritesStore
    public let workspace: WorkspaceStore
    public let volumes: VolumeSource
    /// The folder the Browser shows; kept selected across a rebuild.
    private var currentURL: URL?
    /// Invalidates pending selection/expansion callbacks when listing policy changes.
    private var hiddenPolicyGeneration: UInt64 = 0
    private var isRefreshingHiddenPolicy = false
    private var isRestoringExpansionState = false
    /// A viewport owns only a bounded loaded-row neighborhood, never folder
    /// objects or a filesystem lookup. Section/ancestor identity disambiguates
    /// the same URL shown in Favorites and the current-folder tree.
    private struct RowIdentity: Hashable { let lineage: [String] }
    private struct LoadedRowReference {
        weak var node: FolderTreeNode?
        let identity: RowIdentity
    }
    private struct ViewportAnchor {
        let primary: RowIdentity
        let candidates: [LoadedRowReference]
        let offset: CGFloat
        let x: CGFloat
    }
    private struct PendingViewport {
        let anchor: ViewportAnchor
        let folder: URL?
        let policy: UInt64
        let selection: UInt64
        let scroll: UInt64
    }
    private var pendingViewport: PendingViewport?
    private var selectionGeneration: UInt64 = 0
    private var scrollGeneration: UInt64 = 0
    /// Suppress only our synchronous reload/clamp/restore notifications.
    private var viewportUpdateDepth = 0

    /// Each real expansion owns its completion independently of cache loading.
    private var expansionIntents: [ObjectIdentifier: UUID] = [:]
    /// True while the controller itself changes the selection, so the
    /// delegate is not told to navigate to the folder it is already on.
    private var isSelectingProgrammatically = false
    /// The last eject (tests await it).
    private(set) var ejectTask: Task<Void, Never>?

    /// Persisted expand/collapse state (UserDefaults-backed). Only rows the
    /// user opened by hand are saved (chevron, → or ⌥→), oldest first, at
    /// most `openedPathsLimit`. Rows opened by the reveal or by the click
    /// auto-expand are not.
    private let expansionKey = "shrike.browser.tree.expanded"
    static let openedPathsLimit = 200
    private(set) var openedPaths: [String] = []
    /// > 0 while the controller itself expands or collapses rows, so those
    /// are not taken for the user's own opening.
    private var programmaticExpandDepth = 0
    /// The path a keyboard selection (↑ ↓ → ←) asked the Browser to open.
    /// The reveal that follows does not auto-expand that folder.
    private var keyboardPath: String?
    /// The row the user is opening right now (see `outlineViewItemWillExpand`).
    private var userExpandTarget: ObjectIdentifier?
    /// Rows whose children take longer than 300 ms to read (spinner shown).
    private var loadingNodes: Set<ObjectIdentifier> = []
    /// Open rows to bring back after a hidden-files change, whoever opened
    /// them (the current folder's own row is opened by the reveal).
    private var reopenPaths: Set<String> = []
    /// Folders already toasted as unreadable in this window.
    private var toastedUnreadable: Set<String> = []
    /// Return / Enter / ⌘↓ in the sidebar: focus goes to the photos.
    var onFocusPhotos: (() -> Void)?

    public override func loadView() {
        view = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 600))
        view.addSubview(scrollView)
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scrollView.topAnchor.constraint(equalTo: view.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            scrollView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
    }

    public init(favorites: FavoritesStore? = nil, volumes: VolumeSource = .system,
                workspace: WorkspaceStore? = nil) {
        self.dataSource = FolderTreeDataSource()
        self.outlineView = SidebarOutlineView()
        self.scrollView = NSScrollView()
        self.favorites = favorites ?? .standard()
        self.workspace = workspace ?? .standard()
        self.volumes = volumes
        super.init(nibName: nil, bundle: nil)

        configureOutlineView()

        dataSource.showHiddenFiles = Prefs.showHiddenFiles
        // First paint from stored data only: folders show as present and
        // the volumes as the source's placeholder; `scheduleSidebarChecks`
        // does the disk work off the main thread and corrects what differs.
        appliedVolumes = volumes.initial()
        volumesKnown = !volumes.initialIsPlaceholder
        dataSource.rebuildRoots(favorites: self.favorites.uncheckedRows(), volumes: appliedVolumes,
                                workspace: self.workspace.uncheckedRow())
        // The section open/closed state is gone: headers do not collapse.
        ShrikeDefaults.store.removeObject(forKey: expansionKey + ".sections")
        openedPaths = (ShrikeDefaults.store.array(forKey: expansionKey) as? [String]) ?? []
        dataSource.onUnreadable = { [weak self] node in self?.nodeUnreadable(node) }
        outlineView.onFocusPhotos = { [weak self] in self?.onFocusPhotos?() }
        // Mount / unmount notifications may arrive on any thread: the
        // selector is nonisolated and hops to the main actor.
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(self, selector: #selector(volumesDidChange(_:)),
                           name: NSWorkspace.didMountNotification, object: nil)
        center.addObserver(self, selector: #selector(volumesDidChange(_:)),
                           name: NSWorkspace.didUnmountNotification, object: nil)
        // Another window set or cleared the Workspace.
        NotificationCenter.default.addObserver(self, selector: #selector(workspaceDidChange(_:)),
                                               name: .shrikeWorkspaceDidChange, object: nil)
        scheduleSidebarChecks(listVolumes: volumes.initialIsPlaceholder)
    }

    // MARK: - Off-main sidebar checks

    /// The volumes the sidebar shows now.
    private var appliedVolumes: [SidebarVolume] = []
    /// False until the volume list has been read once (system source).
    private var volumesKnown = true
    /// A reveal of a folder under `/Volumes` that came before the first
    /// volume list: it runs when the list arrives (the folder's disk is not
    /// "ejected", only not listed yet).
    private var deferredReveal: (() -> Void)?
#if DEBUG
    /// Tests that own the Locations roots: drops the pending off-main check
    /// and treats `volumes` as the known list.
    func stopSidebarChecksForTesting(volumes: [SidebarVolume]) {
        checkTask?.cancel()
        checkTask = nil
        checkGeneration &+= 1
        appliedVolumes = volumes
        volumesKnown = true
        deferredReveal = nil
        // A real disk mounted or ejected during the run must not rebuild
        // the Locations the test owns.
        let center = NSWorkspace.shared.notificationCenter
        center.removeObserver(self, name: NSWorkspace.didMountNotification, object: nil)
        center.removeObserver(self, name: NSWorkspace.didUnmountNotification, object: nil)
    }
    var hasDeferredRevealForTesting: Bool { deferredReveal != nil }
    var volumesKnownForTesting: Bool { volumesKnown }
#endif
    private var volumeListPending = false
    private var checkTask: Task<Void, Never>?
    private var checkGeneration = 0

#if DEBUG
    /// Waits for the running sidebar check (tests).
    func sidebarChecksFinished() async {
        while let task = checkTask { await task.value; if checkTask == nil || checkTask == task { break } }
    }
#endif

    /// Checks Favorites and the Workspace (and lists the volumes when asked)
    /// off the main thread; rows that differ from what is shown are applied
    /// on the main actor. A newer check or a rebuild drops an older result.
    func scheduleSidebarChecks(listVolumes: Bool) {
        // A volume list that was asked for stays asked for until it lands: a
        // plain rebuild that cancels the running check must not lose it.
        if listVolumes { volumeListPending = true }
        let listVolumes = volumeListPending
        checkTask?.cancel()
        checkGeneration &+= 1
        let generation = checkGeneration
        let favorites = self.favorites, workspace = self.workspace
        let list = volumes.list
        checkTask = Task { [weak self] in
            // Up to three tries: a favorite added during a check must not be lost.
            for _ in 0..<3 {
                let favs = await favorites.checkedRows()
                let work = await workspace.checkedRow()
                let listed = listVolumes ? await Task.detached(priority: .userInitiated) { list() }.value : nil
                guard !Task.isCancelled, let self, self.checkGeneration == generation else { return }
                guard favorites.commit(favs), workspace.commit(work) else { continue }
                let firstList = !self.volumesKnown
                if listed != nil { self.volumeListPending = false }
                self.applyChecked(favorites: favs.rows, workspace: work.row, volumes: listed)
                // The first list is the window's own opening, not a mount or
                // an eject: the Browser has nothing to re-check for it.
                if listed != nil, !firstList { self.delegate?.folderTreeVolumesDidChange() }
                break
            }
            if let self, self.checkGeneration == generation { self.checkTask = nil }
        }
    }

    private func applyChecked(favorites favs: [SidebarFavoriteRow], workspace row: SidebarWorkspaceRow?,
                              volumes listed: [SidebarVolume]?) {
        let newVolumes = listed ?? appliedVolumes
        let wasKnown = volumesKnown
        if listed != nil { volumesKnown = true }
        let shownFavs = dataSource.favoritesSection?.children.map {
            SidebarFavoriteRow(url: $0.url ?? URL(fileURLWithPath: "/"), isMissing: $0.isMissing) } ?? []
        let shownWorkspace = dataSource.workspaceRoot.flatMap { node in
            node.url.map { SidebarWorkspaceRow(url: $0, isMissing: node.isMissing) } }
        guard shownFavs != favs || shownWorkspace != row || newVolumes != appliedVolumes || !wasKnown else { return }
        // The first list finishes what the first reveal started: the current
        // folder opens as it would have with the list in hand.
        rebuild(volumes: newVolumes, favoriteRows: favs, workspaceRow: row, schedulesCheck: false,
                reselectAutoExpand: wasKnown ? false : nil)
    }

    @objc nonisolated private func workspaceDidChange(_ note: Notification) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { rebuild() }
        } else {
            Task { @MainActor [weak self] in self?.rebuild() }
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    /// The indent that puts a child's chevron under its parent's icon
    /// centre: 7 pt (the chevron's centre from the row's inner edge) plus
    /// half the icon box. Measured at Large (24 pt icons, 19 pt); the
    /// formula gives 15 at Small and 17 at Medium.
    static func indentation(forIconSide side: CGFloat) -> CGFloat { 7 + side / 2 }

    /// Follows the system's sidebar icon size and the depth of the open
    /// tree: the shallow indent until the deepest visible
    /// row would squeeze its name under `SidebarIndent.minLabel`, then less
    /// (down to 6 pt). Called when rows are made (cheap: it reuses the depth
    /// found at the last width change / expand / collapse).
    func updateIndentation() {
        let base = Self.indentation(forIconSide: SidebarRowCell.iconSide(for: outlineView.effectiveRowSizeStyle))
        let width = scrollView.contentView.bounds.width
        let wanted = width > 0
            ? SidebarIndent.indent(width: width, depth: visibleDepth, shallow: base)
            : base
        if outlineView.indentationPerLevel != wanted { outlineView.indentationPerLevel = wanted }
    }

    /// The deepest visible folder level below the section rows' children
    /// (a volume or Favorite row = 0). Recounted on width change, expand,
    /// collapse and reload — never per frame.
    private(set) var visibleDepth = 0
    private var indentWidth: CGFloat = -1

    @objc private func sidebarClipFrameChanged(_ note: Notification) {
        if abs(scrollView.contentView.bounds.width - indentWidth) > 0.5 { recountDepthAndIndent() }
    }

    func recountDepthAndIndent() {
        var deepest = 0
        for row in 0..<outlineView.numberOfRows {
            deepest = max(deepest, outlineView.level(forRow: row) - 1)
        }
        visibleDepth = deepest
        indentWidth = scrollView.contentView.bounds.width
        updateIndentation()
    }

    /// The Browser closed: running reads and lookups stop.
    func shutDown() {
        selectTask?.cancel()
        loadTask?.cancel()
        dataSource.cancelLoads()
    }

    @objc nonisolated private func volumesDidChange(_ note: Notification) {
        Task { @MainActor [weak self] in self?.refreshVolumes() }
    }

    /// Lists the volumes off the main thread (a slow network disk must not
    /// stall the UI), then rebuilds the sidebar. Favorites and the Workspace
    /// are checked in the same pass.
    func refreshVolumes() {
        scheduleSidebarChecks(listVolumes: true)
    }

    /// Rebuilds Favorites and Locations, keeping the current folder
    /// selected. No disk access: the rows come from stored data, a folder
    /// keeps the "missing" look it had, and a new check runs off the main
    /// thread. `volumes` nil keeps the volumes shown now.
    func rebuild(volumes newVolumes: [SidebarVolume]? = nil) {
        rebuild(volumes: newVolumes, favoriteRows: nil, workspaceRow: nil, schedulesCheck: true)
    }

    private func rebuild(volumes newVolumes: [SidebarVolume]?, favoriteRows: [SidebarFavoriteRow]?,
                         workspaceRow: SidebarWorkspaceRow?, schedulesCheck: Bool,
                         reselectAutoExpand: Bool? = false) {
        expansionIntents.removeAll()
        let workspaceBefore = dataSource.workspaceRoot?.url?.standardizedFileURL.path
        if let newVolumes { appliedVolumes = newVolumes }
        let favs: [SidebarFavoriteRow]
        let work: SidebarWorkspaceRow?
        if schedulesCheck {
            let missing = Set((dataSource.favoritesSection?.children ?? []).filter(\.isMissing)
                .compactMap { $0.url?.standardizedFileURL.path })
            favs = favorites.uncheckedRows(knownMissing: missing)
            let wasMissing = dataSource.workspaceRoot?.isMissing ?? false
            work = workspace.uncheckedRow(knownMissing: wasMissing)
        } else {
            favs = favoriteRows ?? []
            work = workspaceRow
        }
        dataSource.rebuildRoots(favorites: favs, volumes: appliedVolumes, workspace: work)
        if schedulesCheck { scheduleSidebarChecks(listVolumes: false) }
        guard isViewLoaded else { return }
        reload()
        // A new Workspace opens one level (one read)
        // and the sidebar shows its heading and root row: scrolled to the top,
        // and kept there when the reveal of the current folder finishes.
        let workspaceChanged = dataSource.workspaceRoot.map {
            $0.url?.standardizedFileURL.path != workspaceBefore } ?? false
        if workspaceChanged, let root = dataSource.workspaceRoot {
            if !root.isMissing {
                collapseLocationsBranches(containing: root)
                openCurrentFolder(root)
            }
            scrollSidebarToTop()
        }
        // A rebuild (⌘D, a disk mounted) shows the same place again; it does
        // not open a folder the user may have closed.
        if let deferred = deferredReveal, volumesKnown {
            deferredReveal = nil
            deferred()
        } else if let currentURL {
            select(currentURL, scrollToSelection: true, autoExpand: reselectAutoExpand, scrollToTop: workspaceChanged)
        }
    }

    /// A new Workspace closes every open Locations row
    /// whose folder is the Workspace root or holds it (Home, the disk, the
    /// rows between), so the same path does not show twice. Other open
    /// branches stay. Memory only: no disk read. The paths also leave the
    /// saved open list, or the next rebuild would open them again. The reveal
    /// of the current folder runs after this and reopens the branch when the
    /// current folder is outside the Workspace and inside it.
    private func collapseLocationsBranches(containing root: FolderTreeNode) {
        guard let rootPath = root.url?.standardizedFileURL.path,
              let locations = dataSource.locationsSection else { return }
        let rootParts = URL(fileURLWithPath: rootPath).pathComponents
        var closed: Set<String> = []
        var queue = locations.children
        while !queue.isEmpty {
            let node = queue.removeFirst()
            guard let path = node.url?.standardizedFileURL.path else { continue }
            let parts = URL(fileURLWithPath: path).pathComponents
            guard parts.count <= rootParts.count, Array(rootParts.prefix(parts.count)) == parts else { continue }
            closed.insert(path)
            queue.append(contentsOf: node.children)
        }
        guard !closed.isEmpty else { return }
        programmaticExpandDepth += 1
        for node in dataSource.locationsSection?.children ?? [] {
            collapse(node, ifIn: closed)
        }
        programmaticExpandDepth -= 1
        pendingExpandPaths.subtract(closed)
        reopenPaths.subtract(closed)
        if openedPaths.contains(where: closed.contains) {
            openedPaths.removeAll { closed.contains($0) }
            persistOpenedPaths()
        }
    }

    private func collapse(_ node: FolderTreeNode, ifIn paths: Set<String>) {
        for child in node.children { collapse(child, ifIn: paths) }
        if let path = node.url?.standardizedFileURL.path, paths.contains(path), outlineView.isItemExpanded(node) {
            outlineView.collapseItem(node)
        }
    }

    /// Shows the first row (the "Workspace" heading).
    private func scrollSidebarToTop() {
        guard isViewLoaded, outlineView.numberOfRows > 0 else { return }
        supersedeViewportRestoration()
        outlineView.scrollRowToVisible(0)
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

#if DEBUG
    /// Test seam: the sidebar's vertical scroll offset.
    var scrollOffsetForTesting: CGFloat { scrollView.contentView.bounds.origin.y + scrollView.contentInsets.top }
#endif

    /// Follow the Browser's hidden-file policy without rebuilding global roots
    /// or listing collapsed folders. Only already-instantiated caches are invalidated.
    func refreshHiddenFilesPolicy(_ showHidden: Bool, currentFolder: URL?) {
        guard dataSource.showHiddenFiles != showHidden else { return }
        let sameFolder = currentFolder == nil || currentURL?.standardizedFileURL == currentFolder?.standardizedFileURL
        let anchor = isViewLoaded && sameFolder ? viewportAnchorToPreserve() : nil
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1 }
        pendingViewport = nil
        let selecting = isSelectingProgrammatically
        isSelectingProgrammatically = true
        isRefreshingHiddenPolicy = true
        defer {
            isSelectingProgrammatically = selecting
            isRefreshingHiddenPolicy = false
        }
        hiddenPolicyGeneration &+= 1
        expansionIntents.removeAll()
        selectTask?.cancel()
        loadTask?.cancel()
        dataSource.showHiddenFiles = showHidden
        // Collect before clearing parents; never enumerate to discover invalidation targets.
        let nodes = dataSource.instantiatedFolderNodes()
        if isViewLoaded {
            // Only rows that were open AND loaded come back. A row still
            // reading is cancelled by the change (it is closed and forgotten).
            reopenPaths = Set(nodes.filter { outlineView.isItemExpanded($0) && $0.childrenLoaded }
                .compactMap { $0.url?.standardizedFileURL.path })
            for node in nodes where outlineView.isItemExpanded(node) && !node.childrenLoaded {
                if let path = node.url?.standardizedFileURL.path { noteUserClosed(path) }
            }
        }
        // A cached open row must pass through shouldExpandItem again under
        // the new policy. Keep its saved path while collapsing the stale cache.
        if isViewLoaded {
            programmaticExpandDepth += 1
            for node in nodes where outlineView.isItemExpanded(node) { outlineView.collapseItem(node) }
            programmaticExpandDepth -= 1
        }
        for node in nodes { dataSource.invalidate(node) }
        guard isViewLoaded else { return }
        if let currentFolder {
            // The Browser may already be requesting B while this tree still shows A.
            // A hidden folder on the path comes back as a 50 % path row.
            select(currentFolder, scrollToSelection: false, preserveViewport: sameFolder,
                   viewportAnchor: anchor, reloadFirst: true, autoExpand: false)
        } else {
            beginViewportRestoration(anchor)
            reload()
        }
        restorePendingViewport()
    }

    private func rowIdentity(_ node: FolderTreeNode) -> RowIdentity {
        var lineage: [String] = []
        var cursor: FolderTreeNode? = node
        while let item = cursor {
            lineage.append(item.url.map { "\(item.kind):\($0.standardizedFileURL.path)" }
                ?? "section:\(item.section?.title ?? item.title)")
            cursor = item.parent
        }
        return RowIdentity(lineage: Array(lineage.reversed()))
    }

    private func captureViewportAnchor() -> ViewportAnchor? {
        let visible = outlineView.rows(in: outlineView.visibleRect)
        guard visible.location != NSNotFound, visible.length > 0,
              let primary = outlineView.item(atRow: visible.location) as? FolderTreeNode else { return nil }
        let row = visible.location
        var candidates = [LoadedRowReference(node: primary, identity: rowIdentity(primary))]
        // Bound the neighborhood to the visible rows (up to 32) plus eight
        // neighbors; never copy the expanded tree. Prefer the next sibling.
        let reach = min(40, max(8, visible.length + 8))
        for distance in 1...reach {
            for neighbor in [row + distance, row - distance] where neighbor >= 0 && neighbor < outlineView.numberOfRows
                && (neighbor > row || distance <= 8) {
                guard let item = outlineView.item(atRow: neighbor) as? FolderTreeNode,
                      item.parent === primary.parent else { continue }
                candidates.append(LoadedRowReference(node: item, identity: rowIdentity(item)))
            }
        }
        var ancestor = primary.parent
        while let item = ancestor {
            candidates.append(LoadedRowReference(node: item, identity: rowIdentity(item)))
            ancestor = item.parent
        }
        return ViewportAnchor(primary: candidates[0].identity, candidates: candidates,
            offset: outlineView.rect(ofRow: row).minY - scrollView.contentView.bounds.minY,
            x: scrollView.contentView.bounds.minX)
    }

    private func validViewport() -> PendingViewport? {
        guard let pending = pendingViewport, pending.folder == currentURL?.standardizedFileURL,
              pending.policy == hiddenPolicyGeneration, pending.selection == selectionGeneration,
              pending.scroll == scrollGeneration else { pendingViewport = nil; return nil }
        return pending
    }

    private func viewportAnchorToPreserve() -> ViewportAnchor? {
        validViewport()?.anchor ?? captureViewportAnchor()
    }

    private func beginViewportRestoration(_ anchor: ViewportAnchor?) {
        pendingViewport = anchor.map { PendingViewport(anchor: $0, folder: currentURL?.standardizedFileURL,
            policy: hiddenPolicyGeneration, selection: selectionGeneration, scroll: scrollGeneration) }
    }

    private func supersedeViewportRestoration() {
        scrollGeneration &+= 1
        pendingViewport = nil
    }

    @objc private func sidebarBoundsDidChange(_ notification: Notification) {
        if viewportUpdateDepth == 0 { supersedeViewportRestoration() }
    }

    private func restorePendingViewport() {
        guard let pending = validViewport() else { return }
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1 }
        outlineView.layoutSubtreeIfNeeded()
        let identity: RowIdentity
        let row: Int
        if let original = pending.anchor.candidates.first?.node,
           outlineView.row(forItem: original) >= 0, rowIdentity(original) == pending.anchor.primary {
            // Ordinary child callbacks keep the same visible row object. Avoid
            // walking every expanded row or allocating their lineage strings.
            identity = pending.anchor.primary
            row = outlineView.row(forItem: original)
        } else {
            // Policy/root replacement detached the old row object. Resolve only
            // the bounded wanted identities against the rows already loaded.
            let candidates = Set(pending.anchor.candidates.map(\.identity))
            var rows: [RowIdentity: Int] = [:]
            for index in 0..<outlineView.numberOfRows {
                guard let item = outlineView.item(atRow: index) as? FolderTreeNode else { continue }
                let key = rowIdentity(item)
                if candidates.contains(key) { rows[key] = index }
            }
            guard let match = pending.anchor.candidates.first(where: { rows[$0.identity] != nil }),
                  let matchedRow = rows[match.identity] else {
                if expansionIntents.isEmpty { pendingViewport = nil }
                return
            }
            identity = match.identity
            row = matchedRow
        }
        let clip = scrollView.contentView
        let y = outlineView.rect(ofRow: row).minY - pending.anchor.offset
        let origin = NSPoint(x: min(max(0, pending.anchor.x), max(0, outlineView.bounds.width - clip.bounds.width)),
                             y: min(max(0, y), max(0, outlineView.bounds.height - clip.bounds.height)))
        clip.scroll(to: origin)
        scrollView.reflectScrolledClipView(clip)
        // Finding the row is not enough: a temporarily short replacement tree
        // can still clamp its offset to zero. Keep the same guarded anchor until
        // owned children arrive, or settle a permanent short-tree/fallback clamp.
        let reachedOffset = abs(clip.bounds.minY - y) <= 0.5
            && abs(clip.bounds.minX - pending.anchor.x) <= 0.5
        if (identity == pending.anchor.primary && reachedOffset) || expansionIntents.isEmpty {
            pendingViewport = nil
        }
    }

    // MARK: - Favorites editing

    /// Adds `url` to Favorites (⌘D, drag in, context menu).
    public func addFavorite(_ url: URL, at index: Int? = nil) {
        guard favorites.add(url, at: index) else { return }
        rebuild()
    }

    public func removeFavorite(at index: Int) {
        favorites.remove(at: index)
        rebuild()
    }

    public func moveFavorite(from: Int, to: Int) {
        favorites.move(from: from, to: to)
        rebuild()
    }

    // MARK: - Workspace editing

    /// Makes `url` the Workspace: every sidebar rebuilds, the root opens one
    /// level, a toast says so. "/" is refused.
    @discardableResult
    public func setWorkspace(_ url: URL) -> Bool {
        guard workspace.set(url) else {
            delegate?.folderTreeToast(SidebarCopy.chooseSmallerFolder)
            return false
        }
        delegate?.folderTreeToast(SidebarCopy.workspaceIs(url.standardizedFileURL.lastPathComponent))
        return true
    }

    public func clearWorkspace() {
        guard workspace.isSet else { return }
        workspace.clear()
        delegate?.folderTreeToast(SidebarCopy.workspaceCleared)
    }

    /// Index of `node` in the Favorites section.
    private func favoriteIndex(of node: FolderTreeNode) -> Int? {
        guard node.kind == .favorite else { return nil }
        return dataSource.favoritesSection?.children.firstIndex { $0 === node }
    }

    /// ⌫ on a selected favorite removes it. Returns false for other rows.
    @discardableResult
    func deleteSelectedFavorite() -> Bool {
        let row = outlineView.selectedRow
        guard row >= 0, let node = outlineView.item(atRow: row) as? FolderTreeNode,
              let index = favoriteIndex(of: node) else { return false }
        removeFavorite(at: index)
        return true
    }

    // MARK: - Eject

    /// Ejects `volume` off the main thread; a failure shows a toast.
    func eject(_ volume: SidebarVolume) {
        let eject = volumes.eject
        let url = volume.url
        ejectTask = Task { [weak self] in
            let failed = await Task.detached(priority: .userInitiated) { () -> Bool in
                do { try eject(url); return false } catch { return true }
            }.value
            guard let self else { return }
            if failed {
                self.delegate?.folderTreeToast(SidebarCopy.ejectFailed(volume.name))
            } else {
                self.refreshVolumes()
            }
        }
    }

#if DEBUG
    /// Test seams.
    var outlineViewForTesting: NSOutlineView { outlineView }
#endif
    var focusView: NSView { outlineView }
    var onTab: ((Bool) -> Bool)? {
        get { outlineView.onTab }
        set { outlineView.onTab = newValue }
    }
#if DEBUG
    func cellForTesting(row: Int) -> SidebarRowCell? {
        outlineView.view(atColumn: 0, row: row, makeIfNecessary: true) as? SidebarRowCell
    }
#endif

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    // MARK: - Configuration

    private func configureOutlineView() {
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.documentView = outlineView
        scrollView.contentView.postsBoundsChangedNotifications = true
        // Selector observations do not retain their owner; remove at deinit as
        // well. Real scroll input wins even while a lazy reload is clamped.
        NotificationCenter.default.addObserver(self, selector: #selector(sidebarBoundsDidChange(_:)),
            name: NSView.boundsDidChangeNotification, object: scrollView.contentView)
        outlineView.onScroll = { [weak self] in self?.supersedeViewportRestoration() }

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("FolderTree.Name"))
        column.title = "Name"
        column.width = 200
        // The one column follows the visible width, so a
        // long name truncates with "…" inside the sidebar instead of being
        // clipped by a column wider than the sidebar (the label's tail
        // truncation only applies inside the column).
        column.minWidth = 40
        column.resizingMask = .autoresizingMask
        outlineView.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        outlineView.addTableColumn(column)
        outlineView.outlineTableColumn = column
        outlineView.headerView = nil
        outlineView.rowSizeStyle = .default
        outlineView.floatsGroupRows = false
        outlineView.style = .sourceList
        // A child's chevron sits under its parent's icon centre (±2 pt).
        // The indent follows the icon box, so it
        // holds at Small, Medium and Large (`updateIndentation`; this line
        // must come after `.sourceList`, which sets its own indent).
        updateIndentation()
        // `selectionHighlightStyle = .sourceList` was deprecated in macOS 12
        // in favour of `.style = .sourceList` above, which already applies
        // the source-list selection chrome.
        outlineView.dataSource = self
        outlineView.delegate = self
        outlineView.allowsMultipleSelection = false
        // Expanding a deep folder must not widen the column past the
        // sidebar (the names truncate instead).
        outlineView.autoresizesOutlineColumn = false
        outlineView.registerForDraggedTypes([.fileURL, PhotoPasteboard.groupIDsType])
        outlineView.setDraggingSourceOperationMask(.link, forLocal: false)

        outlineView.onDragEnd = { [weak self] in self?.springLoad(nil) }
        outlineView.onDelete = { [weak self] in self?.deleteSelectedFavorite() ?? false }
        outlineView.menu = makeContextMenu()
        outlineView.setAccessibilityLabel(SidebarCopy.voiceOverName)
        outlineView.setAccessibilityIdentifier("BrowserFolderTree")
    }

    /// The sidebar changed width: the name column takes the visible
    /// width again (grows or shrinks, down to its minimum), so a long
    /// name ends in "…" at the sidebar's edge.
    private var scrollWhenLaidOut = false

    public override func viewDidLayout() {
        super.viewDidLayout()
        if scrollWhenLaidOut, scrollView.contentView.bounds.height >= 10 {
            scrollWhenLaidOut = false
            let row = outlineView.selectedRow
            if row >= 0 { outlineView.scrollRowToVisible(row) }
        }
        if abs(scrollView.contentView.bounds.width - indentWidth) > 0.5 { recountDepthAndIndent() }
        guard let column = outlineView.tableColumns.first else { return }
        let clip = scrollView.contentView.bounds.width
        guard clip > 0, abs(outlineView.frame.width - clip) > 0.5 || column.width < column.minWidth else { return }
        outlineView.sizeLastColumnToFit()
    }

    public override func viewDidLoad() {
        super.viewDidLoad()
        // A split drag or window resize changes the clip's
        // width without a layout pass of this controller's view.
        scrollView.contentView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(sidebarClipFrameChanged(_:)),
                                               name: NSView.frameDidChangeNotification,
                                               object: scrollView.contentView)
        reload()
    }

    /// Re-read from data source and push to the outline.
    public func reload() {
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1; restorePendingViewport() }
        // Structural expansion must not overwrite the paths being restored.
        // Restore the previous value so a reentrant reload stays in the same scope.
        let wasRestoring = isRestoringExpansionState
        isRestoringExpansionState = true
        defer { isRestoringExpansionState = wasRestoring }
        outlineView.reloadData()
        recountDepthAndIndent()
        // Both sections are open on every reload; headers do not collapse
        programmaticExpandDepth += 1
        for root in dataSource.roots { outlineView.expandItem(root) }
        programmaticExpandDepth -= 1
        restoreExpandedState()
    }

    /// Reveals `url`: the tree opens the folder's parents and selects the
    /// folder's row in Locations. Lookup is by
    /// path (`FolderTreeDataSource.node(for:)`), listing only the target's
    /// ancestors, off the main thread. The row is selected when the chain
    /// has loaded; until then the old selection is cleared, so the tree
    /// never points at a stale folder.
    public func select(_ url: URL) {
        select(url, scrollToSelection: true)
    }

    /// A Browser re-list preserves the current viewport only for the same folder.
    /// Navigation to another folder continues to reveal its selected row.
    func select(_ url: URL, preservingViewportOnReload: Bool) {
        let preserve = preservingViewportOnReload && currentURL?.standardizedFileURL == url.standardizedFileURL
        select(url, scrollToSelection: !preserve, preserveViewport: preserve)
    }

    /// Reveals `url` without opening its row (tests, rebuilds).
    func select(_ url: URL, autoExpand: Bool) {
        select(url, scrollToSelection: true, autoExpand: autoExpand)
    }

    /// The Browser starts opening `url` by some route: the old selection is
    /// cleared at once, so the sidebar never points at the previous folder.
    /// A tree row that already is `url` (a click, a key) stays.
    func willNavigate(to url: URL) {
        guard isViewLoaded else { return }
        let path = url.standardizedFileURL.path
        if let node = selectedNode, node.kind != .favorite, node.url?.standardizedFileURL.path == path { return }
        selectTask?.cancel()
        guard outlineView.selectedRow >= 0 else { return }
        isSelectingProgrammatically = true
        outlineView.deselectAll(nil)
        isSelectingProgrammatically = false
    }

    /// A folder was made on disk inside a folder the tree may already have
    /// read: that parent is read again, then the new folder is revealed.
    func folderCreated(_ url: URL) {
        let parentPath = url.deletingLastPathComponent().standardizedFileURL.path
        if isViewLoaded, let parent = dataSource.instantiatedFolderNodes().first(where: {
            $0.kind != .favorite && $0.url?.standardizedFileURL.path == parentPath }) {
            programmaticExpandDepth += 1
            outlineView.collapseItem(parent)
            programmaticExpandDepth -= 1
            dataSource.invalidate(parent)
            outlineView.reloadItem(parent, reloadChildren: true)
        }
        select(url)
    }

    private var selectedNode: FolderTreeNode? {
        let row = outlineView.selectedRow
        return row >= 0 ? outlineView.item(atRow: row) as? FolderTreeNode : nil
    }

    /// A folder the volumes list no longer has (its disk was ejected): the
    /// Browser shows "folder gone"; the sidebar has nothing to select.
    private func isOnUnmountedVolume(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        guard path.hasPrefix("/Volumes/") else { return false }
        let roots = dataSource.locationsSection?.children ?? []
        return !roots.contains { node in
            guard let root = node.url?.standardizedFileURL.path, root != "/" else { return false }
            return path == root || path.hasPrefix(root + "/")
        }
    }

    private func select(_ url: URL, scrollToSelection: Bool, preserveViewport: Bool = false,
                        viewportAnchor: ViewportAnchor? = nil, reloadFirst: Bool = false,
                        autoExpand: Bool? = nil, scrollToTop: Bool = false) {
        let policy = hiddenPolicyGeneration
        let anchor = preserveViewport ? (viewportAnchor ?? viewportAnchorToPreserve()) : nil
        selectionGeneration &+= 1
        pendingViewport = nil
        currentURL = url
        dataSource.setCurrentFolder(url)
        beginViewportRestoration(anchor)
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1; restorePendingViewport() }
        if reloadFirst { reload() }
        guard currentURL == url, hiddenPolicyGeneration == policy else { return }
        selectTask?.cancel()
        let path = url.standardizedFileURL.path
        // A folder the keyboard moved to is not opened by the reveal.
        let wasKeyboard = keyboardPath == path
        keyboardPath = nil
        let expand = autoExpand ?? !wasKeyboard
        // The volume list is not read yet: a folder under /Volumes is not
        // "ejected", it is not listed yet. Reveal it when the list arrives.
        if !volumesKnown, path.hasPrefix("/Volumes/") {
            selectTask = nil
            deferredReveal = { [weak self] in
                guard let self, self.currentURL == url else { return }
                self.select(url, scrollToSelection: scrollToSelection, autoExpand: autoExpand, scrollToTop: scrollToTop)
            }
            return
        }
        deferredReveal = nil
        if isOnUnmountedVolume(url) {
            selectTask = nil
            isSelectingProgrammatically = true
            outlineView.deselectAll(nil)
            isSelectingProgrammatically = false
            return
        }
        // The folder's own row in the tree is already selected (a click or a
        // key, or a re-list of the same folder). A Favorite never counts:
        // the selection moves into the tree.
        if let selected = selectedNode, selected.kind != .favorite, !selected.isSection,
           selected.url?.standardizedFileURL.path == path {
            selectTask = nil
            if expand { openCurrentFolder(selected) }
            return
        }
        isSelectingProgrammatically = true
        outlineView.deselectAll(nil)
        isSelectingProgrammatically = false
        selectTask = Task { [weak self] in
            guard let self else { return }
            let node = await self.dataSource.node(for: url)
            guard !Task.isCancelled, self.currentURL == url,
                  self.hiddenPolicyGeneration == policy else { return }
            self.applySelection(node, scrollToSelection: scrollToSelection, autoExpand: expand, scrollToTop: scrollToTop)
        }
    }

    /// Whether the user could write into `folder`; a read-only disk or
    /// folder is no drop target. One access check, no listing (tests set it).
    var isFolderWritable: (URL) -> Bool = { FileManager.default.isWritableFile(atPath: $0.path) } {
        didSet { writableAnswers = nil }
    }
    /// The answers of one drag (one pasteboard change): one check per folder,
    /// not one per pointer move.
    private var writableAnswers: (drag: String, folders: [URL: Bool])?

    func isWritableDuringDrag(_ folder: URL, _ pb: NSPasteboard) -> Bool {
        let drag = "\(pb.name.rawValue) \(pb.changeCount)"
        if writableAnswers?.drag != drag { writableAnswers = (drag, [:]) }
        if let known = writableAnswers?.folders[folder] { return known }
        let answer = isFolderWritable(folder)
        writableAnswers?.folders[folder] = answer
        return answer
    }

    /// How long a drag rests on a closed folder row before it opens.
    var springLoadDelay: Duration = .milliseconds(800)
    /// True while a drag is in progress (tests set it).
    var isDragInProgress: () -> Bool = { NSEvent.pressedMouseButtons != 0 }
    private(set) var springTask: Task<Void, Never>?
    private var springNode: ObjectIdentifier?

    /// The running path lookup (tests await it).
    private(set) var selectTask: Task<Void, Never>?
    /// The keys held during a drop (tests set it; a real drag reads the
    /// keyboard).
    var modifierFlagsProvider: () -> NSEvent.ModifierFlags = { NSEvent.modifierFlags }

    /// Opens the current folder's row so its subfolders show right below it.
    /// Not saved as user-opened.
    private func openCurrentFolder(_ node: FolderTreeNode) {
        guard !outlineView.isItemExpanded(node), dataSource.isExpandable(node) else { return }
        expandProgrammatically(node)
    }

    private func expandProgrammatically(_ node: FolderTreeNode) {
        programmaticExpandDepth += 1
        outlineView.expandItem(node)
        programmaticExpandDepth -= 1
    }

    /// Expands `node`'s loaded ancestor chain and selects its row.
    /// `scrollToTop`: the Workspace was just set or changed, so the reveal ends
    /// at the top of the sidebar (heading and root row), not on the row.
    private func applySelection(_ node: FolderTreeNode?, scrollToSelection: Bool, autoExpand: Bool,
                                scrollToTop: Bool = false) {
        if scrollToSelection { supersedeViewportRestoration() }
        else if validViewport() == nil { beginViewportRestoration(captureViewportAnchor()) }
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1; restorePendingViewport() }
        isSelectingProgrammatically = true
        defer { isSelectingProgrammatically = false }
        guard let node else {
            outlineView.deselectAll(nil)
            return
        }
        var chain: [FolderTreeNode] = []
        var cursor: FolderTreeNode? = node.parent
        while let c = cursor {
            chain.append(c)
            cursor = c.parent
        }
        let ordered = Array(chain.reversed())
        for (index, ancestor) in ordered.enumerated() {
            let next: FolderTreeNode = index + 1 < ordered.count ? ordered[index + 1] : node
            // Loaded while the row was closed, or a path row was added to an
            // open parent: show the new children.
            if !outlineView.isItemExpanded(ancestor) || outlineView.row(forItem: next) < 0 {
                programmaticExpandDepth += 1
                outlineView.reloadItem(ancestor, reloadChildren: true)
                programmaticExpandDepth -= 1
            }
            expandProgrammatically(ancestor)
        }
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return }
        outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        // The Workspace root row always ends with its heading in view.
        if scrollToTop || node.isWorkspaceRoot {
            scrollSidebarToTop()
        } else if scrollToSelection {
            outlineView.scrollRowToVisible(row)
            // A window that is still opening has no height yet: scroll again
            // when the sidebar is first laid out.
            scrollWhenLaidOut = scrollView.contentView.bounds.height < 10
        }
        refreshCurrentMarks()
        if autoExpand { openCurrentFolder(node) }
    }

    /// The row of the current folder says so to VoiceOver.
    private func refreshCurrentMarks() {
        for row in 0..<outlineView.numberOfRows {
            guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRowCell else { continue }
            cell.isCurrent = isCurrent(cell.node)
        }
    }

    private func isCurrent(_ node: FolderTreeNode) -> Bool {
        guard node.kind != .favorite, let url = node.url, let current = currentURL else { return false }
        return url.standardizedFileURL.path == current.standardizedFileURL.path
    }

    // MARK: - Expanding (reads off the main thread)

    /// The last child read started by an expand (tests await it).
    private(set) var loadTask: Task<Void, Never>?

    /// A new intent may join an existing read after a quick collapse/reopen.
    /// Cache completion alone never grants permission to reopen a row.
    private func loadThenExpand(_ node: FolderTreeNode, intent: UUID) {
        let policy = hiddenPolicyGeneration, generation = node.loadGeneration
        let source = dataSource, key = ObjectIdentifier(node)
        // A slow read (network, sleeping disk) shows a small spinner on the
        // row, but only after 300 ms: a quick read never flashes it.
        Task { @MainActor [weak self, weak node] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, let node, !Task.isCancelled, self.expansionIntents[key] == intent,
                  source.isLoading(node) else { return }
            self.loadingNodes.insert(key)
            self.cell(for: node)?.setLoading(true)
        }
        loadTask = Task { @MainActor [weak self, weak node] in
            defer {
                if self?.expansionIntents[key] == intent {
                    self?.expansionIntents[key] = nil
                    self?.restorePendingViewport()
                }
                if self?.loadingNodes.remove(key) != nil { self?.cell(forKey: key)?.setLoading(false) }
            }
            // A collapse, policy change or root replacement can precede this
            // task's first turn. Validate weak ownership before starting IO.
            guard let node, !Task.isCancelled, self?.expansionIntents[key] == intent,
                  self?.hiddenPolicyGeneration == policy, node.loadGeneration == generation,
                  (self?.outlineView.row(forItem: node) ?? -1) >= 0 else { return }
            _ = await source.loadChildren(node)
            guard let self else { return }
            guard !Task.isCancelled, self.expansionIntents[key] == intent,
                  self.hiddenPolicyGeneration == policy, node.loadGeneration == generation,
                  self.outlineView.row(forItem: node) >= 0 else { return }
            self.childrenArrived(node)
        }
    }

    private func cell(for node: FolderTreeNode) -> SidebarRowCell? {
        let row = outlineView.row(forItem: node)
        guard row >= 0 else { return nil }
        return outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRowCell
    }

    private func cell(forKey key: ObjectIdentifier) -> SidebarRowCell? {
        for row in 0..<outlineView.numberOfRows {
            if let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRowCell,
               ObjectIdentifier(cell.node) == key { return cell }
        }
        return nil
    }

    /// A folder could not be read: one toast per folder per window. The
    /// current folder's own failure is already told by the Browser.
    private func nodeUnreadable(_ node: FolderTreeNode) {
        guard let url = node.url else { return }
        let path = url.standardizedFileURL.path
        guard path != currentURL?.standardizedFileURL.path, toastedUnreadable.insert(path).inserted else { return }
        delegate?.folderTreeToast(SidebarCopy.cantRead(node.title))
    }

    private func revokeExpansionIntent(_ node: FolderTreeNode) {
        var pending = [node]
        while let next = pending.popLast() {
            expansionIntents[ObjectIdentifier(next)] = nil
            pending.append(contentsOf: next.children)
        }
    }

    /// The children of `node` are in: show them and open the row, keeping
    /// the selected folder selected. Rows above `node` do not move, so the
    /// scroll position holds.
    private func childrenArrived(_ node: FolderTreeNode) {
        guard outlineView.row(forItem: node) >= 0 else { return }
        if validViewport() == nil { beginViewportRestoration(captureViewportAnchor()) }
        viewportUpdateDepth += 1
        defer { viewportUpdateDepth -= 1; restorePendingViewport() }
        let selected = outlineView.selectedRow >= 0 ? outlineView.item(atRow: outlineView.selectedRow) : nil
        programmaticExpandDepth += 1
        outlineView.reloadItem(node, reloadChildren: true)
        if dataSource.isExpandable(node) { outlineView.expandItem(node) }
        else { outlineView.collapseItem(node) }
        programmaticExpandDepth -= 1
        if let path = node.url?.standardizedFileURL.path { pendingExpandPaths.remove(path) }
        if let selected {
            let row = outlineView.row(forItem: selected)
            if row >= 0, outlineView.selectedRow != row {
                isSelectingProgrammatically = true
                outlineView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                isSelectingProgrammatically = false
            }
        }
        // Folders the user had open last time, one level at a time.
        for child in node.children {
            if let path = child.url?.standardizedFileURL.path, pendingExpandPaths.contains(path) {
                expandProgrammatically(child)
            }
        }
    }

    // MARK: - Context menu

    /// Fixed order and words. No key equivalents: "New
    /// Folder…" used to show ⌘N, which is New Browser Window.
    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: SidebarCopy.openInNewWindow, action: #selector(menuOpenInNewWindow(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Reveal in Finder", action: #selector(menuReveal(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarCopy.copyPath, action: #selector(menuCopyPath(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: SidebarCopy.newFolder, action: #selector(menuNewFolder(_:)), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Add to Favorites", action: #selector(menuAddBookmark(_:)), keyEquivalent: "")
        menu.addItem(withTitle: "Remove from Favorites", action: #selector(menuRemoveFavorite(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarCopy.setAsWorkspace, action: #selector(menuSetWorkspace(_:)), keyEquivalent: "")
        menu.addItem(withTitle: SidebarCopy.clearWorkspace, action: #selector(menuClearWorkspace(_:)), keyEquivalent: "")
        for item in menu.items where !item.isSeparatorItem { item.target = self }
        // "Set as Destination ▸ 1 … 9", filled on open with
        // the current slot names.
        let parent = NSMenuItem(title: "Set as Destination", action: nil, keyEquivalent: "")
        parent.submenu = destinationMenu
        destinationMenu.delegate = self
        menu.addItem(parent)
        menu.addItem(.separator())
        let package = NSMenuItem(title: "Show Package Contents", action: #selector(menuPackageContents(_:)), keyEquivalent: "")
        package.target = self
        menu.addItem(package)
        menu.addItem(.separator())
        let eject = NSMenuItem(title: SidebarCopy.ejectMenu(""), action: #selector(menuEject(_:)), keyEquivalent: "")
        eject.target = self
        menu.addItem(eject)
        return menu
    }

    /// Where the destination slots live (tests use a throwaway suite).
    var destinationSlots: DestinationSlots = .standard

    /// Fills "Set as Destination ▸" for `folder`: one row per slot, the
    /// slot's current folder name (or "Empty"), a check on the slot that
    /// already points here.
    func fillDestinationMenu(for folder: URL?) {
        let menu = destinationMenu
        menu.removeAllItems()
        let slots = destinationSlots.slots()
        let here = folder.map(GroupList.canonical)
        for number in DestinationSlots.numbers {
            let slot = slots.indices.contains(number - 1) ? slots[number - 1] : nil
            let name = slot?.name ?? "Empty"
            let item = NSMenuItem(title: "\(number)  \(name)",
                                  action: #selector(menuSetDestination(_:)), keyEquivalent: "")
            item.target = self
            item.tag = number
            item.representedObject = folder
            item.isEnabled = folder != nil
            if let slot, let here, GroupList.canonical(slot.url) == here { item.state = .on }
            menu.addItem(item)
        }
    }

    let destinationMenu = NSMenu(title: "Set as Destination")

    @objc func menuSetDestination(_ sender: NSMenuItem) {
        guard let folder = sender.representedObject as? URL,
              DestinationSlots.numbers.contains(sender.tag) else { return }
        destinationSlots.set(sender.tag, folder: folder)
    }

    /// Test seam: stands in for the right-clicked row.
    var menuTargetForTesting: FolderTreeNode?

    private var menuTargetNode: FolderTreeNode? {
        if let menuTargetForTesting { return menuTargetForTesting }
        let row = outlineView.clickedRow
        if row < 0 { return nil }
        return outlineView.item(atRow: row) as? FolderTreeNode
    }

    @objc private func menuPackageContents(_ sender: Any?) {
        guard let node = menuTargetNode, node.isPackage, let url = node.url else { return }
        delegate?.folderTreeDidSelect(FolderSelection(url: url))
    }

    @objc private func menuOpenInNewWindow(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        delegate?.folderTreeRequestOpenInNewWindow(url)
    }

    @objc private func menuCopyPath(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(url.standardizedFileURL.path, forType: .string)
    }

    @objc private func menuEject(_ sender: Any?) {
        guard let volume = menuTargetNode?.volume, volume.isEjectable else { return }
        eject(volume)
    }

    @objc private func menuReveal(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        delegate?.folderTreeRequestReveal(url)
    }

    @objc private func menuNewFolder(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        delegate?.folderTreeRequestNewFolder(parent: url)
    }

    @objc private func menuAddBookmark(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        addFavorite(url)
    }

    @objc private func menuSetWorkspace(_ sender: Any?) {
        guard let url = menuTargetNode?.url else { return }
        setWorkspace(url)
    }

    @objc private func menuClearWorkspace(_ sender: Any?) {
        clearWorkspace()
    }

    @objc private func menuRemoveFavorite(_ sender: Any?) {
        guard let node = menuTargetNode, let index = favoriteIndex(of: node) else { return }
        removeFavorite(at: index)
    }

    // MARK: - Expansion persistence

    /// Saved open folders whose parent has not loaded yet.
    private var pendingExpandPaths: Set<String> = []

    private func persistOpenedPaths() {
        ShrikeDefaults.store.set(openedPaths, forKey: expansionKey)
    }

    /// The user opened a row by hand (chevron, → or ⌥→): remember it.
    func noteUserOpened(_ path: String) {
        openedPaths.removeAll { $0 == path }
        openedPaths.append(path)
        if openedPaths.count > Self.openedPathsLimit {
            openedPaths.removeFirst(openedPaths.count - Self.openedPathsLimit)
        }
        persistOpenedPaths()
    }

    private func noteUserClosed(_ path: String) {
        pendingExpandPaths.remove(path)
        guard openedPaths.contains(path) else { return }
        openedPaths.removeAll { $0 == path }
        persistOpenedPaths()
    }

    private func restoreExpandedState() {
        pendingExpandPaths = Set(openedPaths).union(reopenPaths)
        reopenPaths = []
        guard !pendingExpandPaths.isEmpty else { return }
        // Breadth-first over what is loaded: expand anything whose path
        // matches. An unloaded folder reads its children off the main
        // thread first; its own saved children open when they arrive.
        var queue: [FolderTreeNode] = dataSource.roots
        while !queue.isEmpty {
            let node = queue.removeFirst()
            if let url = node.url, node.kind != .favorite, pendingExpandPaths.contains(url.standardizedFileURL.path) {
                expandProgrammatically(node)
            }
            queue.append(contentsOf: node.children)
        }
    }
}

// MARK: - NSOutlineViewDataSource

// MARK: - Set as Destination ▸

extension FolderTreeViewController: NSMenuItemValidation {
    /// Items that do not apply are hidden (not greyed): "Add to Favorites"
    /// for folders not yet in Favorites, "Remove from Favorites" on a
    /// favorite row, the package item on packages, Eject on ejectable
    /// volumes. Section headers get nothing.
    public func validateMenuItem(_ item: NSMenuItem) -> Bool {
        let node = menuTargetNode
        let usable = node?.url != nil && node?.isMissing == false
        item.isHidden = false
        // A missing Workspace root offers only Clear Workspace.
        if node?.isWorkspaceRoot == true, node?.isMissing == true {
            let keep = item.action == #selector(menuClearWorkspace(_:))
            item.isHidden = !keep
            return keep
        }
        switch item.action {
        case #selector(menuSetWorkspace(_:)):
            let path = node?.url?.standardizedFileURL.path
            let hide = node?.url == nil || node?.isMissing == true || node?.isWorkspaceRoot == true
                || path == "/" || path == workspace.saved()?.path
            item.isHidden = hide
            return !hide
        case #selector(menuClearWorkspace(_:)):
            item.isHidden = node?.isWorkspaceRoot != true
            return node?.isWorkspaceRoot == true
        case #selector(menuPackageContents(_:)):
            item.isHidden = node?.isPackage != true
            return node?.isPackage == true
        case #selector(menuAddBookmark(_:)):
            let isFavorite = node?.kind == .favorite
            item.isHidden = node == nil || isFavorite
            return node?.url != nil && !isFavorite
        case #selector(menuRemoveFavorite(_:)):
            item.isHidden = node?.kind != .favorite
            return node?.kind == .favorite
        case #selector(menuEject(_:)):
            let volume = node?.kind == .volume ? node?.volume : nil
            item.isHidden = volume?.isEjectable != true
            if let volume { item.title = SidebarCopy.ejectMenu(volume.name) }
            return volume?.isEjectable == true
        case #selector(menuNewFolder(_:)), #selector(menuOpenInNewWindow(_:)):
            return usable
        default:
            return node?.url != nil
        }
    }
}

extension FolderTreeViewController: NSMenuDelegate {
    public func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === destinationMenu {
            fillDestinationMenu(for: menuTargetNode?.url)
            return
        }
        guard menu === outlineView.menu else { return }
        for item in menu.items where !item.isSeparatorItem { item.isEnabled = validateMenuItem(item) }
        hideRedundantSeparators(in: menu)
    }

    /// A separator shows only between two visible items.
    private func hideRedundantSeparators(in menu: NSMenu) {
        var lastVisibleWasItem = false
        var pending: NSMenuItem?
        for item in menu.items {
            if item.isSeparatorItem {
                item.isHidden = true
                if lastVisibleWasItem { pending = item }
            } else if !item.isHidden {
                if let pending { pending.isHidden = false }
                pending = nil
                lastVisibleWasItem = true
            }
        }
    }
}

extension FolderTreeViewController: NSOutlineViewDataSource {

    public func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
        dataSource.numberOfChildren(of: item as? FolderTreeNode)
    }

    public func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
        dataSource.child(index, of: item as? FolderTreeNode) ?? NSNull()
    }

    public func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
        guard let node = item as? FolderTreeNode else { return false }
        return dataSource.isExpandable(node)
    }

    // MARK: Drag and drop
    //
    // Drag a folder in from Finder (or the grid) onto Favorites to add it;
    // drag a favorite within the section to reorder it.

    static let favoriteRowType = NSPasteboard.PasteboardType("app.shrike.favorite-row")

    public func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> (any NSPasteboardWriting)? {
        guard let node = item as? FolderTreeNode, let index = favoriteIndex(of: node) else { return nil }
        let pbItem = NSPasteboardItem()
        pbItem.setString(String(index), forType: Self.favoriteRowType)
        return pbItem
    }

    /// Where a drop lands in Favorites (the insert index), or nil when the
    /// drop is refused. Also used by tests.
    func favoritesDropTarget(item: Any?, childIndex: Int, isReorder: Bool) -> Int? {
        if let node = item as? FolderTreeNode {
            if node.section == .favorites {
                return childIndex < 0 ? node.children.count : childIndex
            }
            if node.kind == .favorite, let index = favoriteIndex(of: node) { return index }
            return nil
        }
        // The section is hidden while empty: a drop anywhere adds the
        // first favorite.
        return dataSource.favoritesSection == nil && !isReorder ? 0 : nil
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        validateDrop info: any NSDraggingInfo,
        proposedItem item: Any?,
        proposedChildIndex index: Int
    ) -> NSDragOperation {
        let pb = info.draggingPasteboard
        let isReorder = pb.availableType(from: [Self.favoriteRowType]) != nil
            && (info.draggingSource as? NSOutlineView) === outlineView
        // Images on a folder row move or copy into it.
        if !isReorder, let transfer = imageDrop(pb, mask: info.draggingSourceOperationMask,
                                                item: item, childIndex: index) {
            outlineView.setDropItem(transfer.node, dropChildIndex: NSOutlineViewDropOnItemIndex)
            springLoad(transfer.node)
            return BrowserDropRules.operation(for: transfer.verb)
        }
        springLoad(nil)
        if !isReorder, !BrowserDropRules.droppedGroups(pb).isEmpty,
           Self.droppedFolders(pb).isEmpty {
            return []
        }
        guard let target = favoritesDropTarget(item: item, childIndex: index, isReorder: isReorder) else { return [] }
        if !isReorder, Self.droppedFolders(pb).isEmpty { return [] }
        outlineView.setDropItem(dataSource.favoritesSection, dropChildIndex: target)
        return isReorder ? .move : .link
    }

    public func outlineView(
        _ outlineView: NSOutlineView,
        acceptDrop info: any NSDraggingInfo,
        item: Any?,
        childIndex index: Int
    ) -> Bool {
        let pb = info.draggingPasteboard
        springLoad(nil)
        if (info.draggingSource as? NSOutlineView) === outlineView,
           let raw = pb.string(forType: Self.favoriteRowType), let from = Int(raw) {
            moveFavorite(from: from, to: index < 0 ? Int.max : index)
            return true
        }
        if let transfer = imageDrop(pb, mask: info.draggingSourceOperationMask, item: item, childIndex: index),
           let folder = transfer.node.url {
            delegate?.folderTreeRequestTransfer(transfer.verb, groups: transfer.groups, to: folder)
            return true
        }
        let folders = Self.droppedFolders(pb)
        let start = favoritesDropTarget(item: item, childIndex: index, isReorder: false) ?? 0
        for (offset, url) in folders.enumerated() {
            addFavorite(url, at: start + offset)
        }
        return !folders.isEmpty
    }

    /// A drag that rests on a closed folder row opens it, so the target
    /// can be a subfolder. The row is opened like a reveal: not saved as
    /// opened by the user. `nil` (another target, a drop) cancels.
    func springLoad(_ node: FolderTreeNode?) {
        guard let node else {
            springTask?.cancel(); springTask = nil; springNode = nil
            return
        }
        if springNode == ObjectIdentifier(node) { return }
        springTask?.cancel()
        springNode = ObjectIdentifier(node)
        guard !outlineView.isItemExpanded(node), dataSource.isExpandable(node) else { springTask = nil; return }
        let delay = springLoadDelay
        springTask = Task { @MainActor [weak self, weak node] in
            try? await Task.sleep(for: delay)
            guard let self, let node, !Task.isCancelled, self.springNode == ObjectIdentifier(node),
                  self.isDragInProgress(), !self.outlineView.isItemExpanded(node) else { return }
            self.springNode = nil
            self.expandProgrammatically(node)
        }
    }

    /// A drop of images ON a folder row (not between rows): the row, the
    /// groups and the verb by the Finder rules. Path only:
    /// the volume is found by prefix, nothing is read while dragging.
    func imageDrop(_ pb: NSPasteboard, mask: NSDragOperation, item: Any?, childIndex: Int)
        -> (node: FolderTreeNode, groups: [ImageGroup], verb: FileVerb)? {
        guard childIndex == NSOutlineViewDropOnItemIndex,
              let node = item as? FolderTreeNode, !node.isSection, !node.isMissing,
              let folder = node.url, isWritableDuringDrag(folder, pb) else { return nil }
        let groups = BrowserDropRules.droppedGroups(pb)
        guard let first = groups.first else { return nil }
        let sameVolume = BrowserDropRules.volumeRoot(first.primary) == BrowserDropRules.volumeRoot(folder)
        guard let verb = BrowserDropRules.sidebarVerb(modifiers: modifierFlagsProvider(), mask: mask,
                                                      sameVolume: sameVolume) else { return nil }
        return (node, groups, verb)
    }

    /// The last answer, per pasteboard change and URL list: one folder
    /// check per drag, not one per pointer move.
    private static var droppedFoldersCache: (key: DropFoldersKey, folders: [URL])?

    struct DropFoldersKey: Equatable {
        let changeCount: Int
        let urls: [URL]
    }

    static func droppedFolders(_ pb: NSPasteboard) -> [URL] {
        let urls = pb.readObjects(forClasses: [NSURL.self],
                                  options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let key = DropFoldersKey(changeCount: pb.changeCount, urls: urls)
        if let cached = droppedFoldersCache, cached.key == key { return cached.folders }
        let folders = urls.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
        droppedFoldersCache = (key, folders)
        return folders
    }
}

// MARK: - NSOutlineViewDelegate

extension FolderTreeViewController: NSOutlineViewDelegate {

    public func outlineView(
        _ outlineView: NSOutlineView,
        viewFor tableColumn: NSTableColumn?,
        item: Any
    ) -> NSView? {
        guard let node = item as? FolderTreeNode else { return nil }
        if node.isSection {
            // No custom font or colour; the source list draws
            // the group row title.
            let cell = NSTableCellView()
            cell.identifier = NSUserInterfaceItemIdentifier("FolderTree.Header")
            let label = NSTextField(labelWithString: node.title)
            label.translatesAutoresizingMaskIntoConstraints = false
            cell.addSubview(label)
            NSLayoutConstraint.activate([
                label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                label.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
            ])
            cell.textField = label
            cell.setAccessibilityLabel(node.title)
            cell.setAccessibilityRole(.group)
            return cell
        }
        updateIndentation()
        let cell = SidebarRowCell(node: node, iconSide: SidebarRowCell.iconSide(for: outlineView.effectiveRowSizeStyle))
        cell.onEject = { [weak self] volume in self?.eject(volume) }
        cell.isRowSelected = outlineView.selectedRowIndexes.contains(outlineView.row(forItem: node))
        cell.isCurrent = isCurrent(node)
        if loadingNodes.contains(ObjectIdentifier(node)) { cell.setLoading(true) }
        return cell
    }

    /// AppKit also asks this when accessibility inspects capabilities.
    /// Permission must be a pure structural query, never expansion intent.
    public func outlineView(_ outlineView: NSOutlineView, shouldExpandItem item: Any) -> Bool {
        guard let node = item as? FolderTreeNode else { return false }
        return dataSource.isExpandable(node)
    }

    public func outlineViewItemWillExpand(_ notification: Notification) {
        if viewportUpdateDepth == 0 { supersedeViewportRestoration() }
        guard let node = notification.userInfo?["NSObject"] as? FolderTreeNode, !node.isSection else { return }
        // Rows that the outline re-opens by itself under a row the user opens
        // (it remembers them) are not the user's own opening: only the first.
        if isUserToggle, userExpandTarget == nil, let path = node.url?.standardizedFileURL.path {
            userExpandTarget = ObjectIdentifier(node)
            noteUserOpened(path)
            // Everything the outline re-opens for this click happens before
            // this turn of the run loop ends.
            DispatchQueue.main.async { [weak self] in self?.userExpandTarget = nil }
        }
        guard !node.childrenLoaded else { return }
        let intent = UUID()
        expansionIntents[ObjectIdentifier(node)] = intent
        loadThenExpand(node, intent: intent)
    }

    /// The user opens or closes a row by hand (chevron, → or ⌥→): only
    /// those are remembered. Reveal and auto-expand pass `programmaticExpandDepth`.
    private var isUserToggle: Bool {
        programmaticExpandDepth == 0 && !isRestoringExpansionState && !isRefreshingHiddenPolicy
    }

    public func outlineViewItemWillCollapse(_ notification: Notification) {
        if viewportUpdateDepth == 0 { supersedeViewportRestoration() }
        guard let node = notification.userInfo?["NSObject"] as? FolderTreeNode else { return }
        revokeExpansionIntent(node)
    }

    public func outlineView(_ outlineView: NSOutlineView, isGroupItem item: Any) -> Bool {
        (item as? FolderTreeNode)?.isSection ?? false
    }

    /// Section headers do not collapse.
    public func outlineView(_ outlineView: NSOutlineView, shouldShowOutlineCellForItem item: Any) -> Bool {
        (item as? FolderTreeNode)?.isSection != true
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldCollapseItem item: Any) -> Bool {
        (item as? FolderTreeNode)?.isSection != true
    }

    public func outlineView(_ outlineView: NSOutlineView, shouldSelectItem item: Any) -> Bool {
        guard let node = item as? FolderTreeNode else { return false }
        if node.isMissing {
            // A missing favorite says why and stays put.
            if !isSelectingProgrammatically {
                delegate?.folderTreeToast(node.isWorkspaceRoot
                    ? SidebarCopy.workspaceFolderUnavailable(node.title)
                    : SidebarCopy.notAvailable(node.title))
            }
            return false
        }
        return !node.isSection
    }

    public func outlineViewSelectionDidChange(_ notification: Notification) {
        // The eject button shows on the selected row as well as on hover.
        for row in 0..<outlineView.numberOfRows {
            guard let cell = outlineView.view(atColumn: 0, row: row, makeIfNecessary: false) as? SidebarRowCell else { continue }
            cell.isRowSelected = outlineView.selectedRowIndexes.contains(row)
        }
        guard !isSelectingProgrammatically else { return }
        if viewportUpdateDepth == 0 { supersedeViewportRestoration() }
        let row = outlineView.selectedRow
        guard row >= 0,
              let node = outlineView.item(atRow: row) as? FolderTreeNode,
              let url = node.url else { return }
        // A key moved here: the reveal that follows must not open the folder
        // (so ↓ steps through siblings, never into children).
        keyboardPath = outlineView.selectionCameFromKeyboard ? url.standardizedFileURL.path : nil
        delegate?.folderTreeDidSelect(FolderSelection(url: url))
    }

    public func outlineViewItemDidExpand(_ notification: Notification) {
        recountDepthAndIndent()
    }

    public func outlineViewItemDidCollapse(_ notification: Notification) {
        recountDepthAndIndent()
        guard isUserToggle,
              let node = notification.userInfo?["NSObject"] as? FolderTreeNode,
              let path = node.url?.standardizedFileURL.path else { return }
        noteUserClosed(path)
    }
}

// MARK: - Outline view (⌫ removes a selected favorite)

@MainActor
final class SidebarOutlineView: NSOutlineView {
    var onDelete: (() -> Bool)?
    var onScroll: (() -> Void)?
    /// The drag left the sidebar or ended.
    var onDragEnd: (() -> Void)?
    /// Tab / ⇧Tab move to the next pane of the window's focus ring.
    var onTab: ((Bool) -> Bool)?
    /// Return, Enter and ⌘↓: focus goes to the photos.
    var onFocusPhotos: (() -> Void)?
    /// True while a key press (not the mouse) changes the selection. Read
    /// by the delegate to decide whether the reveal opens the folder.
    private(set) var selectionCameFromKeyboard = false

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onDragEnd?()
        super.draggingExited(sender)
    }

    override func draggingEnded(_ sender: any NSDraggingInfo) {
        onDragEnd?()
        super.draggingEnded(sender)
    }

    override func scrollWheel(with event: NSEvent) {
        onScroll?()
        super.scrollWheel(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        selectionCameFromKeyboard = false
        super.mouseDown(with: event)
    }

    override func keyDown(with event: NSEvent) {
        if BrowserFocusRing.isTab(event), onTab?(event.modifierFlags.contains(.shift)) == true { return }
        let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
        // 51 = Delete (⌫), 117 = Forward Delete.
        if mods.isEmpty, event.keyCode == 51 || event.keyCode == 117, onDelete?() == true { return }
        // 36 = Return, 76 = Enter, 125 = Down: with ⌘ it goes to the photos.
        if (mods.isEmpty && (event.keyCode == 36 || event.keyCode == 76)) || (mods == .command && event.keyCode == 125) {
            onFocusPhotos?()
            return
        }
        // 49 = Space: nothing in the sidebar. Unhandled, it would travel up to
        // the Browser's key map, where Space is "Open in Viewer".
        if mods.isEmpty, event.keyCode == 49 { return }
        // 123 = Left, 124 = Right. ⌥ is the same as plain: one level only
        // (AppKit's ⌥→ would open a whole subtree, which is a disk walk).
        if mods.isEmpty || mods == .option, event.keyCode == 123 || event.keyCode == 124 {
            selectionCameFromKeyboard = true
            defer { selectionCameFromKeyboard = false }
            if moveHorizontally(left: event.keyCode == 123) { return }
        }
        selectionCameFromKeyboard = true
        defer { selectionCameFromKeyboard = false }
        super.keyDown(with: event)
    }

    /// → opens a closed row, or moves to the first child of an open one; ←
    /// closes an open row, or moves to the parent. Returns false when there
    /// is nothing to do.
    @discardableResult
    func moveHorizontally(left: Bool) -> Bool {
        let row = selectedRow
        guard row >= 0, let node = item(atRow: row) as? FolderTreeNode, !node.isSection else { return true }
        let expandable = (dataSource?.outlineView?(self, isItemExpandable: node)) ?? false
        if left {
            if expandable, isItemExpanded(node) { collapseItem(node); return true }
            if let parent = node.parent, !parent.isSection {
                let parentRow = self.row(forItem: parent)
                if parentRow >= 0 { selectRowIndexes(IndexSet(integer: parentRow), byExtendingSelection: false); scrollRowToVisible(parentRow) }
            }
            return true
        }
        guard expandable else { return true }
        if !isItemExpanded(node) { expandItem(node); return true }
        if let first = node.children.first {
            let childRow = self.row(forItem: first)
            if childRow >= 0 { selectRowIndexes(IndexSet(integer: childRow), byExtendingSelection: false); scrollRowToVisible(childRow) }
        }
        return true
    }
}

// MARK: - Row cell

/// A sidebar row: symbol, name, and for ejectable volumes an eject button
/// shown on hover or when the row is selected (always with VoiceOver on).
@MainActor
final class SidebarRowCell: NSTableCellView {

    let node: FolderTreeNode
    var onEject: ((SidebarVolume) -> Void)?
    let ejectButton: NSButton?
    private let spinner = NSProgressIndicator()
    private var loadingGap: NSLayoutConstraint?
    private let iconView: NSImageView

    var isRowSelected = false { didSet { updateEject(); updateToolTip() } }
    /// The row of the folder the Browser shows: VoiceOver says so.
    /// A table cell exposes no AXValue to assistive tools, so the words are
    /// in the label too ("screenshots, current folder").
    var isCurrent = false {
        didSet {
            setAccessibilityValue(isCurrent ? SidebarCopy.currentFolderValue : nil)
            setAccessibilityLabel(isCurrent ? spokenName + ", " + SidebarCopy.currentFolderValue : spokenName)
        }
    }
    private var spokenName = ""
    private var isHovering = false { didSet { updateEject() } }

    /// The icon box side for a row size: the size AppKit gives the source
    /// list image view at Small, Medium and Large (16, 20 and 24 pt in
    /// System Settings › Appearance › Sidebar icon size). Every icon sits in
    /// a box of this width and height, so the names of one level start at
    /// one x position whatever each symbol's own width is.
    static func iconSide(for style: NSTableView.RowSizeStyle) -> CGFloat {
        switch style {
        case .small: return 16
        case .large: return 24
        default: return 20
        }
    }

    init(node: FolderTreeNode, iconSide: CGFloat = 20) {
        self.node = node
        if let volume = node.volume, volume.isEjectable {
            let label = SidebarCopy.ejectLabel(volume.name)
            let image = NSImage(systemSymbolName: "eject.fill", accessibilityDescription: label) ?? NSImage()
            let button = NSButton(image: image, target: nil, action: nil)
            button.isBordered = false
            button.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .regular)
            button.setAccessibilityLabel(label)
            button.toolTip = label
            ejectButton = button
        } else {
            ejectButton = nil
        }
        // Template image, no tint set in code; the source list tints it.
        let icon = NSImageView(image: NSImage(systemSymbolName: node.symbolName, accessibilityDescription: nil) ?? NSImage())
        icon.imageScaling = .scaleProportionallyDown
        icon.translatesAutoresizingMaskIntoConstraints = false
        // Decorative: the row already says the name. With no description
        // AppKit still names the symbol ("folder" reads "move" to VoiceOver).
        icon.markDecorative()
        iconView = icon
        super.init(frame: .zero)
        identifier = NSUserInterfaceItemIdentifier("FolderTree.Row")

        let label = NSTextField(labelWithString: node.title)
        label.translatesAutoresizingMaskIntoConstraints = false
        // A long name ends in "…" ("Macintosh H…"), never a
        // bare cut. One line; the label gives way before the row does.
        label.lineBreakMode = .byTruncatingTail
        label.usesSingleLineMode = true
        label.cell?.truncatesLastVisibleLine = true
        // The tooltip is set on the cell (below); the label
        // keeps at least 90 pt (the indent rule leaves it that room).
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let floor = label.widthAnchor.constraint(greaterThanOrEqualToConstant: SidebarIndent.minLabel)
        floor.priority = .defaultHigh
        addSubview(icon)
        addSubview(label)
        imageView = icon
        textField = label
        var constraints = [
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: iconSide),
            icon.heightAnchor.constraint(equalToConstant: iconSide),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 6),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            floor,
        ]
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isIndeterminate = true
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false
        spinner.isHidden = true
        addSubview(spinner)
        constraints += [
            spinner.widthAnchor.constraint(equalToConstant: 12),
            spinner.heightAnchor.constraint(equalToConstant: 12),
            spinner.centerYAnchor.constraint(equalTo: centerYAnchor),
            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ]
        if let ejectButton {
            ejectButton.target = self
            ejectButton.action = #selector(ejectTapped(_:))
            ejectButton.translatesAutoresizingMaskIntoConstraints = false
            addSubview(ejectButton)
            constraints += [
                ejectButton.widthAnchor.constraint(equalToConstant: 20),
                ejectButton.heightAnchor.constraint(equalToConstant: 20),
                ejectButton.centerYAnchor.constraint(equalTo: centerYAnchor),
                ejectButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4),
                label.trailingAnchor.constraint(lessThanOrEqualTo: ejectButton.leadingAnchor, constant: -4),
            ]
        } else {
            constraints.append(label.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor))
        }
        NSLayoutConstraint.activate(constraints)

        // The cell is not an accessibility "row": the outline's row view is
        // already the row and gives level, state and position.
        var spoken = node.title
        if node.isWorkspaceRoot { spoken += ", " + SidebarCopy.workspaceValue }
        if node.isMissing {
            alphaValue = 0.5
            toolTip = SidebarCopy.notAvailableTooltip
            spoken += ", " + SidebarCopy.notAvailableTooltip
        }
        if node.isDimmed {
            // Hidden folders and path rows: icon and name at 50 %, like Finder.
            icon.alphaValue = 0.5
            label.alphaValue = 0.5
            if node.isHidden { spoken += ", " + SidebarCopy.hiddenValue }
        }
        if node.isUnreadable {
            toolTip = SidebarCopy.cantReadTooltip
            spoken += ", " + SidebarCopy.cantReadValue
        }
        spokenName = spoken
        setAccessibilityLabel(spoken)
        if let url = node.url { setAccessibilityHelp(UserFacingPath.string(url)) }
        fixedToolTip = toolTip
        updateEject()
    }

    /// A tooltip set for a state (not available, can't read) wins.
    private var fixedToolTip: String?

    /// The name when it is cut; the selected row: the name and,
    /// on a new line, the folder's path.
    static func toolTip(name: String, path: String?, isCut: Bool, isSelected: Bool) -> String? {
        if isSelected, let path { return name + "\n" + path }
        return isCut ? name : nil
    }

    /// The name does not fit its label.
    var isNameCut: Bool {
        guard let label = textField else { return false }
        return label.cell.map { $0.cellSize.width > label.bounds.width + 0.5 } ?? false
    }

    private func updateToolTip() {
        guard fixedToolTip == nil else { return }
        let tip = Self.toolTip(name: node.title, path: node.url.map(UserFacingPath.string),
                               isCut: isNameCut, isSelected: isRowSelected)
        if toolTip != tip { toolTip = tip }
    }

    override func layout() {
        super.layout()
        updateToolTip()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

#if DEBUG
    /// Test seam.
    var iconViewForTesting: NSImageView { iconView }
#endif

    func setLoading(_ loading: Bool) {
        // The name gives way to the spinner only while a read is slow.
        if loading, loadingGap == nil {
            let gap = textField!.trailingAnchor.constraint(lessThanOrEqualTo: spinner.leadingAnchor, constant: -4)
            gap.isActive = true
            loadingGap = gap
        } else if !loading, let gap = loadingGap {
            gap.isActive = false
            loadingGap = nil
        }
        spinner.isHidden = !loading
        if loading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }

#if DEBUG
    var isShowingSpinner: Bool { !spinner.isHidden }
#endif

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard ejectButton != nil else { return }
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    private func updateEject() {
        ejectButton?.isHidden = !(isHovering || isRowSelected || NSWorkspace.shared.isVoiceOverEnabled)
    }

    @objc private func ejectTapped(_ sender: Any?) {
        if let volume = node.volume { onEject?(volume) }
    }
}


// MARK: - Indent for deep trees

/// The sidebar indent shrinks with depth so the deepest visible name keeps
/// `minLabel` points. Pure; tested.
enum SidebarIndent {
    /// Width a row uses besides its indent and its name: the source list's
    /// inset, the chevron gutter, the icon box, the gaps and the trailing
    /// margin. Measured at Medium (20 pt icons) on 2026-11-13: 65 pt for
    /// every level of a 10-level tree (the first guess was 52).
    static let fixed: CGFloat = 65
    /// A name is never squeezed below this.
    static let minLabel: CGFloat = 90
    /// Six was planned; measured, 6 leaves a deep path (a folder ~19
    /// levels below the disk) with ~20 pt of name, so the floor is 2 pt and
    /// the 90 pt name wins.
    static let minimumIndent: CGFloat = 2

    /// `clamp(floor((width - fixed - minLabel) / max(depth, 1)), minimumIndent ... shallow)`.
    static func indent(width: CGFloat, depth: Int, shallow: CGFloat) -> CGFloat {
        let room = (width - fixed - minLabel) / CGFloat(max(depth, 1))
        return min(shallow, max(minimumIndent, room.rounded(.down)))
    }
}

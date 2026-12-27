//
//  ViewerWindow+Trash.swift
//  ShrikeUI
//
//  Delete to Trash in the viewer: the displayed group
//  leaves the list and the next image shows in the same main-actor turn;
//  the file operation runs after, queued in press order. Undo puts the
//  group back at its old index. The empty state shows when the list runs
//  out.
//

import AppKit
import ShrikeCore
import ShrikeIO

extension ViewerWindow {

    // MARK: - Trash

    /// Removes `item`'s group from the list at once, shows the item at the
    /// same index (or the one before, at the end), then moves the files to
    /// the Trash. Presses made while an earlier trash still runs are queued
    /// in order; each one targets the item shown when it was pressed.
    /// `seen`: what is known of the photo; else it is the picture on the screen. An
    /// error card, a stand-in or the RAW says nothing about the photo's file: it goes.
    func trash(_ item: DisplayedItem, seen: OrientationWrites.Seen? = nil) {
        guard let index = list.place(of: item.group.primary),
              let group = list[index] else { return }
        let isOnScreen = displayedItem?.group.primary == group.primary && !item.isRAWShown
            && !contentRoot.isShowingDecodeError && contentRoot.imageView.showsPhotoNotStandIn
        let seen = seen ?? .init(isOnScreen ? contentRoot.pictureReadAt : .now)
        flushPendingOrientation()
        let removed = list.remove(primaries: [group.primary])
        alone.insert(group.primary.path)
        let folder = group.primary.deletingLastPathComponent()
        evictFromDecodeCache(group.primary)
        showAfterRemoval(at: index, folder: folder)
        // The folder watcher ignores Shrike's own trash, so a Browser
        // listing this folder would keep the photo until a folder switch.
        for browser in browsersListing(folder) { browser.dropTrashedItems([group.primary]) }

        let ops = fileOps, store = services.backupStore
        let trash = OrientationWrites.trash([group.primary], "Moving “\(FileNameFit.short(group.displayName))” to the Trash", on: contentRoot.toastHost,
                                            after: trashOrder, in: trashChain) { [weak self] entry, done in
            let file = await OrientationWrites.checkSeen([group.primary], [seen], in: entry, store)
            do {
                let receipt = try await ops.trash([group], asSeen: file)
                await entry.trashed(receipt)
                entry.end()
                done.open()
                self?.didTrash(receipt, removed: removed)
            } catch {
                entry.end()   // a question may follow
                done.open()
                await self?.trashFailed(removed, file, error: error)
            }
        }
        trashChain = trash.chain
        trashOrder = trash.work
    }

    /// Waits for every queued trash (tests).
    func waitForPendingTrash() async {
        await trashChain?.value
    }

    private func didTrash(_ receipt: TrashReceipt, removed: [RemovedGroup]) {
        windowUndoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.undoTrash(receipt, removed: removed) }
        }
        windowUndoManager.setActionName("Move to Trash")
        showUndoToast(BackupNotice.toast(
            ToastContent.trashed(FileActionCopy.movedToTrash(receipt.trashedGroups)),
            notSaved: receipt.backupsNotSaved, of: receipt.trashedGroups.count))
    }

    /// No Trash on the volume → the permanent-delete alert (Cancel puts the item back).
    /// Any other error → the item goes back where it was and an error toast.
    private func trashFailed(_ removed: [RemovedGroup], _ file: [URL: FileStamp], error: any Error) async {
        guard let entry = removed.first else { return }
        var error = error
        // The question is about the photo that was shown: another one that arrives at
        // the name just before it or while it is open is not deleted.
        var seen: [PhotoStamp] = []
        if case .noTrash? = error as? FileOpsError {
            seen = await SeenPhoto.stamps(of: [entry.group], file)
            if seen[0].isAnother { error = FileOpsError.changed(entry.group.primary) }
        }
        if case .noTrash? = error as? FileOpsError {
            let copy = FileActionCopy.noTrashDelete([entry.group])
            let choice = await presentFileAlert(
                message: copy.message, information: copy.information, buttons: copy.buttons
            )
            if choice == 0 {
                do {
                    try await SlowWork.watch("Deleting “\(FileNameFit.short(entry.group.displayName))”", on: contentRoot.toastHost) {
                        try await fileOps.deleteImmediately(entry.group, asSeen: seen[0])
                    }
                    // A look at the folder during the question can have listed it again.
                    compareDidRemove([entry.group.primary])
                    return
                } catch {
                    reinsert(removed)
                    contentRoot.toast(ToastContent(
                        FileActionCopy.deleteFailed(entry.group, error: error), kind: .error
                    ))
                    return
                }
            }
            reinsert(removed)
            return
        }
        reinsert(removed)
        contentRoot.toast(ToastContent(
            FileActionCopy.trashFailed(entry.group, error: error), kind: .error
        ))
    }

    /// The Browsers that list `folder`: the paired one and any other open one.
    func browsersListing(_ folder: URL) -> [BrowserWindowController] {
        var all: [BrowserWindowController] = []
        if let paired = pairedBrowser { all.append(paired) }
        for browser in WindowCoordinator.shared.browsers where !all.contains(where: { $0 === browser }) {
            all.append(browser)
        }
        return all.filter {
            guard let current = $0.currentFolder else { return false }
            return GroupList.canonical(current) == GroupList.canonical(folder)
        }
    }

    /// Puts removed groups back at their old indices and shows the first, but
    /// never in place of a photo that is edited.
    func reinsert(_ removed: [RemovedGroup]) {
        guard let first = removed.first else { return }
        // The files are back (restore or failed trash): Browsers list them again.
        let folder = first.group.primary.deletingLastPathComponent()
        for browser in browsersListing(folder) { browser.reloadCurrentFolder() }
        // A look at the folder can have listed them meanwhile.
        list.remove(primaries: Set(removed.map(\.group.primary)))
        // A RAW that a Move left behind is listed as a photo of its own, and stays one.
        let back = removed.map { RemovedGroup(index: $0.index, group: $0.group.keeping { list.index(of: $0) == nil }) }
        list.insert(back)
        if contentRoot.isEditModeActive { return syncListKeepingDisplayed() }
        hideEmptyState()
        reloadList(showing: min(first.index, list.count - 1))
    }

    func undoTrash(_ receipt: TrashReceipt, removed: [RemovedGroup]) {
        // Redo trashes the same photo again, by the name it came back with. Registered
        // inside the undo so it lands on the redo stack.
        let back = FileVersionStep()
        windowUndoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.redoTrash(back) }
        }
        windowUndoManager.setActionName("Move to Trash")
        let ops = fileOps
        let name = removed.first?.group.displayName ?? ""
        let originals = receipt.trashedGroups.map(\.primary)
        trashChain = OrientationWrites.fileWork(.move, originals, after: trashChain) { [weak self] entry in
            do {
                let result = try await SlowWork.watch("Putting back “\(FileNameFit.short(name))”", on: self?.contentRoot.toastHost) { try await ops.restore(receipt) }
                await entry.cameBack(result)
                back.url = result.photos.first?.now.primary
                back.seen = await .init(RealFile.read(back.url))
                entry.end()
                guard let self else { return }
                guard !result.groups.isEmpty else {
                    self.contentRoot.toast(ToastContent(FileActionCopy.noLongerInTrash(name), kind: .error))
                    return
                }
                let restored = result.photos.compactMap { one in
                    removed.first { $0.group.primary == one.source.primary }.map { RemovedGroup(index: $0.index, group: one.now) }
                }
                self.reinsert(restored)
                self.contentRoot.toast(BackupNotice.toast(ToastContent(
                    FileActionCopy.putBack(original: result.photos[0].source, restored: result.photos[0].now)
                ), notSaved: result.backupsNotSaved, of: result.groups.count))
                self.contentRoot.toastHost.arePutBack(result)
            } catch {
                self?.contentRoot.toast(ToastContent(FileActionCopy.putBackFailed(name, error: error), kind: .error))
            }
        }
    }

    private func redoTrash(_ back: FileVersionStep) {
        guard let url = back.url, let index = list.place(of: url), let current = list[index] else { return }
        trash(DisplayedItem(group: current, listIndex: index, generation: list.generation), seen: back.seen)
    }

    // MARK: - After a removal

    /// Shows the item now at `index` (clamped), or the empty state.
    func showAfterRemoval(at index: Int, folder: URL) {
        displayedItem = nil
        if list.isEmpty {
            reloadList(showing: 0)
            showEmptyState(ViewerEmptyStateView.noMoreImages(in: folder), folder: folder)
        } else {
            reloadList(showing: min(index, list.count - 1))
        }
    }

    func evictFromDecodeCache(_ url: URL) {
        let navigation = self.navigation
        Task { await navigation.decodeQueue.evict(url: url) }
    }

    // MARK: - Empty state

    var isShowingEmptyState: Bool { emptyStateView?.isHidden == false }

    func showEmptyState(_ text: String, folder: URL) {
        let view: ViewerEmptyStateView
        if let existing = emptyStateView {
            view = existing
        } else {
            view = ViewerEmptyStateView()
            view.translatesAutoresizingMaskIntoConstraints = false
            contentRoot.addSubview(view)
            NSLayoutConstraint.activate([
                view.centerXAnchor.constraint(equalTo: contentRoot.centerXAnchor),
                view.centerYAnchor.constraint(equalTo: contentRoot.centerYAnchor),
                view.widthAnchor.constraint(lessThanOrEqualTo: contentRoot.widthAnchor, constant: -40),
            ])
            emptyStateView = view
        }
        view.onShowFolder = { [weak self] in self?.showFolderInBrowser(folder) }
        view.onClose = { [weak self] in self?.performClose(nil) }
        view.setTitle(text)
        view.isHidden = false
        contentRoot.setEmptyStateChrome(true)
        title = "Shrike"
        subtitle = ""
        Culling.announce(text)
    }

    func hideEmptyState() {
        guard let view = emptyStateView, !view.isHidden else { return }
        view.isHidden = true
        contentRoot.setEmptyStateChrome(false)
    }

    /// "Show Folder in Browser": the paired Browser, or a new one.
    private func showFolderInBrowser(_ folder: URL) {
        if let browser = pairedBrowser {
            isParkedForBrowser = true
            orderOut(nil)
            browser.window?.makeKeyAndOrderFront(nil)
            scheduleHiddenTrim()
            return
        }
        let browser = WindowCoordinator.shared.openBrowser(at: folder, selecting: nil, services: services)
        pair(with: browser)
        browser.window?.makeKeyAndOrderFront(nil)
    }

    // MARK: - Alerts

    /// A sheet on this window; returns the index of the chosen button in
    /// `buttons`. Tests answer through `alertResponderForTesting`.
    func presentFileAlert(message: String, information: String, buttons: [ShrikeAlert.Button]) async -> Int? {
        if let responder = alertResponderForTesting { return responder(message) }
        return await ShrikeAlert.run(message: message, information: information, buttons: buttons, on: self)
    }
}

/// "No more images in “Italy 2026”." with Show Folder in Browser · Close
/// Window. Title 17 pt semibold white on the viewer black; buttons
/// 12 pt below, regular size, 8 pt apart.
final class ViewerEmptyStateView: NSView {

    static func noMoreImages(in folder: URL) -> String {
        "No more photos in “\(folder.lastPathComponent)”."
    }

    static func folderGone(_ folder: URL) -> String {
        "“\(folder.lastPathComponent)” is no longer available."
    }

    private let titleLabel = NSTextField(labelWithString: "")
    private(set) lazy var showFolderButton = NSButton(
        title: "Show Folder in Browser", target: self, action: #selector(showFolder(_:)))
    private(set) lazy var closeButton = NSButton(
        title: "Close Window", target: self, action: #selector(close(_:)))
    var onShowFolder: (() -> Void)?
    var onClose: (() -> Void)?

    init() {
        super.init(frame: .zero)
        titleLabel.font = .systemFont(ofSize: 17, weight: .semibold)
        titleLabel.textColor = .white
        titleLabel.alignment = .center
        titleLabel.lineBreakMode = .byTruncatingMiddle
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        showFolderButton.controlSize = .regular
        closeButton.controlSize = .regular
        // Standalone buttons over the canvas are glass on
        // macOS 26 and push buttons on 14 / 15.
        if #available(macOS 26, *) {
            showFolderButton.bezelStyle = .glass
            closeButton.bezelStyle = .glass
        }
        let buttons = NSStackView(views: [showFolderButton, closeButton])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        let stack = NSStackView(views: [titleLabel, buttons])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        appearance = NSAppearance(named: .darkAqua)
    }

    required init?(coder: NSCoder) { fatalError() }

    var title: String { titleLabel.stringValue }

    func setTitle(_ text: String) {
        titleLabel.stringValue = text
        titleLabel.setAccessibilityLabel(text)
    }

    @objc private func showFolder(_ sender: Any?) { onShowFolder?() }
    @objc private func close(_ sender: Any?) { onClose?() }
}

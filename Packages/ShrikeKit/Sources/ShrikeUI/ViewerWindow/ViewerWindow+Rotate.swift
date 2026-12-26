//
//  ViewerWindow+Rotate.swift
//  ShrikeUI
//
//  One rotate concept on top of the file
//  rotate:
//
//  * The view turns at once. JPEG / HEIC / TIFF get a new EXIF
//    orientation and PNG rotated pixels (`LosslessRotator`), written
//    500 ms after the last press on that file, or at once on navigation
//    and window close. Presses add up; a net-zero turn writes nothing.
//  * No toast on success; "Undo Rotate" / "Undo Flip" put the backed-up
//    bytes back.
//  * Types that can't be written (RAW, GIF, WebP, …) turn for viewing
//    only, with a once-per-window toast; the turn resets on navigation.
//  * Pairs: only the display file is written; the RAW never is.
//

import AppKit
import ShrikeCore
import ShrikeEdit
import ShrikeIO

/// Presses waiting to be written to one file.
struct PendingOrientation: Equatable {
    let url: URL
    let seen: OrientationWrites.Seen
    var ops: [OrientationOp]

    /// The net turn of all presses (identity = no write).
    var net: ExifOrientation { ops.reduce(.up) { $0.applying($1) } }
}

enum RotateCopy {
    static let viewOnlyRotate =
        "Rotated for viewing only. This file type can't be rotated without re-encoding, so the file is unchanged."
    static let viewOnlyFlip =
        "Flipped for viewing only. This file type can't be flipped without re-encoding, so the file is unchanged."
    /// Browser selection with some view-only types (they are skipped).
    static let browserSkipped =
        "Some files weren't rotated. Their file type can't be rotated without re-encoding."
    static let browserSkippedFlip =
        "Some files weren't flipped. Their file type can't be flipped without re-encoding."
    /// Pressed while, or just after, the photo went to the Trash.
    static func inTrash(_ name: String) -> String { "“\(FileNameFit.short(name))” was moved to the Trash. It wasn't rotated." }
    static func goingToTrash(_ names: [String]) -> String {
        names.count == 1 ? "“\(FileNameFit.short(names[0]))” is being moved to the Trash. It wasn't rotated."
                         : "\(names.count) photos are being moved to the Trash. They weren't rotated."
    }
    static func failed(_ name: String, error: (any Error)? = nil) -> String {
        let lead = "Couldn't rotate “\(FileNameFit.short(name))”."
        // Only what is surely true: who took it away is not known.
        switch error as? OrientationWrites.Refusal {
        case .gone?: return lead + " It is no longer in its folder."
        case .changed?: return lead + " It was moved or changed meanwhile."
        case nil: break
        }
        if error is FileOpsError { return lead + " " + ErrorReason.line(error!) }
        switch error as? LosslessRotateError {
        // These say more than "it didn't work".
        case .sourceMissing?, .backupFailed?, .permissionDenied?, .readOnlyDisk?, .diskFull?, .changedMeanwhile?:
            return lead + " " + ErrorReason.line(error!)
        default: return lead + " The file wasn't changed."
        }
    }

    /// Of a selection: how many, and the first of them with its reason.
    static func several(_ problems: [String], of total: Int, _ what: String) -> String? {
        guard problems.count > 1 else { return problems.first }
        return "\(problems.count) of \(total) \(what). \(problems[0])"
    }

    static func announcement(_ op: OrientationOp) -> String {
        switch op {
        case .rotate(let q):
            switch ((q % 4) + 4) % 4 {
            case 1: return "Rotated right"
            case 3: return "Rotated left"
            default: return "Rotated 180 degrees"
            }
        case .flipHorizontal: return "Flipped horizontally"
        case .flipVertical: return "Flipped vertically"
        }
    }
}

extension ViewerWindow {

    /// Quiet period before a rotate is written.
    static var orientationWriteDelay: Duration = .milliseconds(500)

    /// The fewest writes that give `net`: one op for a pure turn or flip,
    /// flip + turn for a mixed one, none for the identity.
    static func writeOps(for net: ExifOrientation) -> [OrientationOp] {
        var candidates: [[OrientationOp]] = [[]]
        candidates += (1...3).map { [.rotate(quarters: $0)] }
        candidates += [[.flipHorizontal], [.flipVertical]]
        candidates += (1...3).map { [.flipHorizontal, .rotate(quarters: $0)] }
        return candidates.first { $0.reduce(ExifOrientation.up) { $0.applying($1) } == net } ?? []
    }

    /// ⌘L / ⌘R / ⇧⌘R, flips, the toolbar, the context menu (outside edit
    /// mode). Turns the view now; schedules the file write.
    func orientFile(_ op: OrientationOp) {
        guard !contentRoot.isEditModeActive, contentRoot.imageView.image != nil else { return }
        // Never turn the previous photo's pixels behind an error card,
        // nor a RAW; the key says why.
        if contentRoot.isShowingDecodeError || rawBlocksEditing(displayedItem) {
            if let reason = greyReason(for: .rotateLeft) { contentRoot.toast(reason.toastText) }
            return
        }
        applyToView(op)
        Culling.announce(RotateCopy.announcement(op))
        guard let url = displayedItem?.group.primary, url.isFileURL else { return }

        guard services.backupStore != nil, orientationSupported(url) else {
            let copy: String
            if case .rotate = op { copy = RotateCopy.viewOnlyRotate } else { copy = RotateCopy.viewOnlyFlip }
            if let shown = displayedItem?.shownURL { viewOnlyTurnedURLs.insert(shown) }
            if !shownOnceToasts.contains(copy) {
                shownOnceToasts.insert(copy)
                contentRoot.toast(ToastContent(copy))
            }
            return
        }
        let seen = OrientationWrites.Seen(contentRoot.pictureReadAt)
        // A press about another picture is a turn of its own.
        if var pending = pendingOrientation, pending.url == url, pending.seen == seen {
            pending.ops.append(op)
            pendingOrientation = pending
        } else {
            flushPendingOrientation()
            pendingOrientation = PendingOrientation(url: url, seen: seen, ops: [op])
        }
        orientationTimer?.cancel()
        orientationTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: Self.orientationWriteDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingOrientation()
        }
    }

    private func orientationSupported(_ url: URL) -> Bool {
        if let known = orientationSupport[url] { return known }
        let supported = OrientationWrites.canTurn(url)
        orientationSupport[url] = supported
        return supported
    }

    private func applyToView(_ op: OrientationOp) {
        let view = contentRoot.imageView
        switch op {
        case .rotate(let q):
            view.rotateBy(degrees: Double(q) * 90)
            if q % 2 != 0 { swapDrawnSize() }
        case .flipHorizontal: view.flipHorizontal()
        case .flipVertical: view.flipVertical()
        }
        // The photo's corner moved: the LIVE badge follows.
        contentRoot.layoutLiveBadge()
    }

    /// An odd view turn swaps width and height of the drawn size at once;
    /// the zoom maths does not change.
    private func swapDrawnSize() {
        guard let url = displayedItem?.shownURL else { return }
        guard let size = headerPixelSizes[url] else {
            // Keyed like the write (`group.primary`); the size cache is keyed by the shown file.
            if let written = displayedItem?.group.primary { turnedWhileSizeUnknown[written] = url }
            return
        }
        let swapped = CGSize(width: size.height, height: size.width)
        headerPixelSizes[url] = swapped
        contentRoot.imageView.sourcePixelSize = swapped
        updateTitle()
    }

    /// Drops every cached drawn size (edit mode left): the next
    /// `updateTitle()` reads the file again.
    func forgetDrawnSizes() {
        headerPixelSizes.removeAll()
        viewOnlyTurnedURLs.removeAll()
        turnedWhileSizeUnknown.removeAll()
    }

    private static func inverse(_ op: OrientationOp) -> OrientationOp {
        if case .rotate(let q) = op { return .rotate(quarters: -q) }
        return op
    }

    /// Writes the pending presses now (timer, navigation, close).
    func flushPendingOrientation() {
        orientationTimer?.cancel()
        orientationTimer = nil
        guard let pending = pendingOrientation else { return }
        pendingOrientation = nil
        let writes = Self.writeOps(for: pending.net)
        guard !writes.isEmpty, let store = services.backupStore else { return }
        let rotator = LosslessRotator(backupStore: store)
        let url = pending.url
        orientationWritesInFlight += 1
        orientationWriteChain = OrientationWrites.joined(orientationWriteChain, OrientationWrites.rotate([url], owner: self) { [weak self] entry in
            defer { self?.orientationWritesInFlight -= 1 }
            let turned = await OrientationWrites.turn(url, writes, seen: pending.seen, with: rotator, in: entry, host: self?.contentRoot.toastHost) {
                self?.watcherScope.ignore(paths: [$0], for: .seconds(2))
            }
            switch turned {
            case .written(let now, let first):
                self?.orientationWriteLanded(url: now, pressedAt: url, first: first, ops: pending.ops)
                let turned = await RealFile.read(now)
                self?.contentRoot.pictureWasTurned(readAt: pending.seen.at, turned)
            case .inTrash:
                self?.orientationWriteFailed(url: url, ops: pending.ops, RotateCopy.inTrash(url.lastPathComponent))
                self?.contentRoot.toastHost.inTrash = [url]
            case .failed(let error):
                self?.orientationWriteFailed(url: url, ops: pending.ops, RotateCopy.failed(url.lastPathComponent, error: error))
                // Another photo may have the name now: show it, and the next turn is right.
                if case .changed? = error as? OrientationWrites.Refusal, self?.displayedItem?.group.primary == url { self?.redrawDisplayedKeepingView() }
            }
        })
    }

    /// Waits for every pending and running orientation write (tests).
    func waitForOrientationWrites() async {
        flushPendingOrientation()
        await orientationWriteChain?.value
    }

    /// `url`: where the photo is; `pressedAt`: where it was, when a Move or
    /// Rename came in between.
    private func orientationWriteLanded(url: URL, pressedAt: URL, first: LosslessRotateResult, ops: [OrientationOp]) {
        // The view already shows the turn: evict so the next visit
        // decodes the new orientation; no redraw now.
        let cache = services.thumbnailCache
        // The strip cell asks again once the old thumbnail is gone.
        Task { [weak self] in
            await cache.evict(url: url)
            guard let self else { return }
            await MainActor.run { _ = self.contentRoot.reloadFilmstripThumbnail(for: url, services: self.services) }
        }
        evictFromDecodeCache(url)
        // A size read that started before the write may have cached the unturned size.
        if let shown = turnedWhileSizeUnknown.removeValue(forKey: pressedAt) {
            headerPixelSizes[shown] = nil
            if displayedItem?.shownURL == shown { updateTitle() }
        }
        let key = list.index(of: url).flatMap { list[$0]?.primary } ?? url
        refreshBackupState(key)
        if displayedItem?.group.primary == url { contentRoot.reloadInspectorFile() }
        pairedBrowser?.fileContentsChanged([url])
        let allFlips = ops.allSatisfy { if case .rotate = $0 { return false }; return true }
        registerVersionUndo(url: url, step: FileVersionStep(record: first.backup),
                            actionName: allFlips ? "Flip" : "Rotate", undoToast: nil, redoToast: nil)
    }

    private func orientationWriteFailed(url: URL, ops: [OrientationOp], _ message: String) {
        if let displayed = displayedItem?.group.primary,
           GroupList.canonical(displayed) == GroupList.canonical(url) {
            for op in ops.reversed() { applyToView(Self.inverse(op)) }
        } else {
            headerPixelSizes[url] = nil
        }
        contentRoot.toast(ToastContent(message, kind: .error))
    }
}

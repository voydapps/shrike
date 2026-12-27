//
//  BrowserWindowController+Rotate.swift
//  ShrikeUI
//
//  Rotate / flip the Browser selection ("Browser: rotates
//  the selection"). Same rules as the viewer: lossless EXIF / PNG writes
//  500 ms after the last press, presses add up, view-only types are left
//  alone with a toast. The whole selection is one undo step.
//

import AppKit
import ShrikeCore
import ShrikeEdit
import ShrikeIO

/// Presses waiting for their write: one set of files, the ops in order.
struct BrowserPendingOrientation: Equatable {
    let urls: [URL]
    /// What the list says of each.
    let seen: [OrientationWrites.Seen]
    var ops: [OrientationOp]
    var net: ExifOrientation { ops.reduce(.up) { $0.applying($1) } }
}

extension BrowserWindowController {

    /// ⌘L / ⌘R / ⇧⌘R and the flips on the selection.
    func orientSelection(_ op: OrientationOp) {
        let selected = contentController.selectedItems.filter(\.url.isFileURL)
        guard !selected.isEmpty else { return }
        // On their way to the Trash, a turn could only fail. A photo being
        // moved or renamed is turned at its new place, without a word.
        let staying = selected.filter { !OrientationWrites.isGoingToTrash($0.url) }
        if staying.count < selected.count {
            toast(RotateCopy.goingToTrash(selected.filter { !staying.contains($0) }.map(\.url.lastPathComponent)))
        }
        guard !staying.isEmpty else { return }
        Culling.announce(RotateCopy.announcement(op))
        let writable = services.backupStore == nil ? [] : staying.filter { OrientationWrites.canTurn($0.url) }
        if writable.count < staying.count {
            if case .rotate = op { toast(RotateCopy.browserSkipped) } else { toast(RotateCopy.browserSkippedFlip) }
        }
        guard !writable.isEmpty else { return }
        let urls = writable.map(\.url), seen = seen(writable)
        if var pending = pendingOrientation, pending.urls == urls, pending.seen == seen {
            pending.ops.append(op)
            pendingOrientation = pending
        } else {
            flushPendingOrientation()
            pendingOrientation = BrowserPendingOrientation(urls: urls, seen: seen, ops: [op])
        }
        orientationTimer?.cancel()
        orientationTimer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: ViewerWindow.orientationWriteDelay)
            guard !Task.isCancelled else { return }
            self?.flushPendingOrientation()
        }
    }

    /// The photos as they are listed now, for work that is about them.
    func seen(_ items: [BrowserItem]) -> [OrientationWrites.Seen] {
        items.map { .init(at: listedAt, isPicture: false, stamp: FileContentStamp(size: $0.fileSize, modified: $0.modificationDate)) }
    }

    /// Writes the pending presses now (timer, folder change, quit).
    func flushPendingOrientation() {
        orientationTimer?.cancel()
        orientationTimer = nil
        guard let pending = pendingOrientation else { return }
        pendingOrientation = nil
        let writes = ViewerWindow.writeOps(for: pending.net)
        guard !writes.isEmpty, let store = services.backupStore else { return }
        let rotator = LosslessRotator(backupStore: store)
        let allFlips = pending.ops.allSatisfy { if case .rotate = $0 { return false }; return true }
        orientationWritesInFlight += 1
        orientationWriteChain = OrientationWrites.joined(orientationWriteChain, OrientationWrites.rotate(pending.urls, owner: self) { [weak self] entry in
            defer { self?.orientationWritesInFlight -= 1 }
            self?.watcherScope.ignore(paths: pending.urls, for: .seconds(2))
            var steps: [FileVersionStep] = []
            for (url, seen) in zip(pending.urls, pending.seen) {
                let step = FileVersionStep(record: nil, url)
                let turned = await OrientationWrites.turn(url, writes, seen: seen, with: rotator, in: entry, host: self?.busyHost) {
                    if $0 != url { self?.watcherScope.ignore(paths: [$0], for: .seconds(2)) }
                }
                switch turned {
                case .written(let now, let first):
                    step.record = first.backup
                    step.url = now
                case .inTrash:
                    step.problem = RotateCopy.inTrash(url.lastPathComponent)
                    step.isInTrash = true
                case .failed(let error): step.problem = RotateCopy.failed(url.lastPathComponent, error: error)
                }
                steps.append(step)
            }
            guard let self else { return }
            let done = steps.filter { $0.problem == nil }
            // Perhaps another photo has the name: list it, and the next turn is about that one.
            if done.count < steps.count { self.fileContentsChanged(steps.filter { $0.problem != nil }.compactMap(\.url)) }
            self.fileVersionsLanded(urls: done.compactMap(\.url))
            if !done.isEmpty { self.registerFileVersionUndo(done, actionName: allFlips ? "Flip" : "Rotate") }
            self.tell(steps, "photos weren't rotated")
        })
    }

    private func tell(_ steps: [FileVersionStep], _ what: String) {
        var problems: [String] = [], inTrash: [URL] = []
        for step in steps {
            guard let problem = step.problem else { continue }
            problems.append(problem)
            if step.isInTrash, let url = step.url { inTrash.append(url) }
        }
        guard let told = RotateCopy.several(problems, of: steps.count, what) else { return }
        toast(told, kind: .error)
        if inTrash.count == problems.count { toastHost.inTrash = inTrash }
    }

    /// Waits for every pending and running write (tests, quit).
    func waitForOrientationWrites() async {
        flushPendingOrientation()
        await orientationWriteChain?.value
    }

    var hasPendingOrientationWrites: Bool { pendingOrientation != nil || orientationWriteChain != nil }

    /// Thumbnails (and a paired viewer) refresh when the writes land
    /// (rotate, flip, revert, and their undo).
    /// `isTold`: the other windows know already.
    func fileVersionsLanded(urls: [URL], isTold: Bool = false) {
        guard !urls.isEmpty else { return }
        photoInfoCache.invalidate(urls)
        let cache = services.thumbnailCache
        Task { @MainActor [weak self] in
            for url in urls { await cache.evict(url: url) }
            self?.fileContentsChanged(urls)
        }
        for url in urls { pairedViewer?.didChangeFileOnDisk(url, fit: false, tells: false) }
        // Once for all: each message looks through whole lists.
        if !isTold { SwappedPhotos.announce(urls) }
    }

    /// One undo step for the whole selection: restore every kept copy.
    /// Each restore returns the record redo needs.
    func registerFileVersionUndo(_ steps: [FileVersionStep], actionName: String) {
        guard let undo = window?.undoManager else { return }
        undo.registerUndo(withTarget: steps[0]) { [weak self, steps] _ in
            MainActor.assumeIsolated {
                guard let self, let undo = self.window?.undoManager else { return }
                let inverse = steps.map { FileVersionStep(record: nil, $0.url) }, isUndo = undo.isUndoing
                self.registerFileVersionUndo(inverse, actionName: actionName)
                self.restoreVersions(from: steps, into: inverse, again: isUndo ? actionName : nil)
            }
        }
        undo.setActionName(actionName)
    }

    /// `again`: the name of the Undo, to be kept for the photos whose disk is away.
    private func restoreVersions(from steps: [FileVersionStep], into inverse: [FileVersionStep], again: String?) {
        guard let store = services.backupStore else { return }
        let urls = steps.compactMap(\.url)
        let task = OrientationWrites.rotate(urls, owner: self) { [weak self] entry in
            var places: [URL] = [], left: [FileVersionStep] = []
            for index in urls.indices {
                if let at = await OrientationWrites.restore(steps[index], urls[index], into: inverse[index], from: store, in: entry, host: self?.busyHost, scope: self?.watcherScope) { places.append(at) }
                else if inverse[index].isAway { left.append(steps[index]) }
            }
            self?.fileVersionsLanded(urls: places)
            if places.isEmpty {
                // Nothing was done, so there is nothing to do again.
                self?.window?.undoManager?.removeAllActions(withTarget: inverse[0])
            }
            if let again, !left.isEmpty { self?.registerFileVersionUndo(left, actionName: again) }
            self?.tell(inverse, "changes weren't undone")
        }
        for out in inverse { out.task = task }
        orientationWriteChain = OrientationWrites.joined(orientationWriteChain, task)
    }
}

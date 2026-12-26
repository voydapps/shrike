//
//  BrowserWindowController+Transfer.swift
//  ShrikeUI
//
//  Copy and Move to folder in the Browser. The selection
//  is snapshotted at the key press and goes as one action: one toast, one
//  undo step. Moved items leave the list; the selection moves on.
//

import AppKit
import ShrikeCore
import ShrikeIO

extension BrowserWindowController {

    func makeTransferCoordinator() -> FileTransferCoordinator {
        let coordinator = FileTransferCoordinator(window: window)
        coordinator.keepsBackups = services.backupStore != nil
        coordinator.presentAlert = { [weak self] title, info, buttons in
            guard let self else { return nil }
            if let responder = self.alertResponderForTesting { return responder(title) }
            return await ShrikeAlert.run(message: title, information: info, buttons: buttons, on: self.window)
        }
        // Progress shares the result's band above the photos, so it never
        // covers a file name.
        coordinator.showProgressToast = { [weak self] content in self?.showTransferProgress(content) }
        coordinator.updateProgressToast = { [weak self] content, ticket in
            self?.updateTransferProgress(content, matching: ticket)
        }
        coordinator.dismissProgressToast = { [weak self] ticket in
            self?.dismissTransferProgress(matching: ticket)
        }
        coordinator.ownsProgressToast = { [weak self] ticket in self?.ownsTransferProgress(ticket) ?? false }
        coordinator.onHUDPick = { [weak self] verb, choice in
            self?.clearChord()
            self?.fileToFolder(verb, choice)
        }
        coordinator.onHUDCancel = { [weak self] in self?.clearChord() }
        return coordinator
    }

    /// `C 1`, `M M`, … on the selection.
    func fileToFolder(_ verb: FileVerb, _ choice: DestinationChoice) {
        let groups = contentController.selectedItems.map(\.group)
        guard !groups.isEmpty else {
            NSSound.beep()
            return
        }
        let resolution = transfers.resolveNow(choice, verb: verb)
        if case .folder(let folder) = resolution {
            transfer(verb, groups, to: folder)
            return
        }
        let coordinator = transfers
        Task { @MainActor [weak self] in
            // Reserved in the panel's OK turn: ⌘Q right after asks.
            let box = ReservationBox()
            let folder = await coordinator.resolve(resolution) { _ in
                box.reservation = coordinator.reserveShowingProgress(verb, total: groups.count)
            }
            guard let self, let folder else { FileTransferCoordinator.release(box.reservation); return }
            self.transfer(verb, groups, to: folder, reservation: box.reservation)
        }
    }

    /// `canonical`: resolves a folder path through symbolic links (a disk
    /// call per path component). Run for every photo on the
    /// main thread, it froze the window ~2 s after Choose for 2000 photos; it
    /// now runs off the main thread, once per parent folder, and only for
    /// photos a plain path comparison cannot settle. Test seam.
    func transfer(_ verb: FileVerb, _ groups: [ImageGroup], to folder: URL,
                  reservation: FileTransferCoordinator.TransferReservation? = nil,
                  canonical: @escaping @Sendable (URL) -> String = { GroupList.canonical($0) }) {
        // Disk-free: every photo already sits in the folder by its plain path.
        let plainTarget = folder.standardizedFileURL.path
        if groups.allSatisfy({ $0.primary.deletingLastPathComponent().standardizedFileURL.path == plainTarget }) {
            FileTransferCoordinator.release(reservation)
            toast(FileTransferCopy.alreadyIn(groups, folder: folder))
            return
        }
        // Counts as running from here, with the selection count, while it
        // waits for earlier work; `run` corrects the total.
        let reserved = reservation ?? transfers.reserveShowingProgress(verb, total: groups.count)
        transfers.slots.setLast(folder, for: verb)
        let visible = verb == .move ? contentController.visibleItems.map(\.url) : []
        let ops = fileOps
        let coordinator = transfers
        // Turns just pressed belong to the photos that are copied or moved.
        flushPendingOrientation()
        let primaries = groups.map(\.primary)
        let task = OrientationWrites.fileWork(verb == .move ? .move : .copy, primaries,
                                              planned: verb == .move ? primaries.map { ($0, folder.appendingPathComponent($0.lastPathComponent)) } : [],
                                              after: trashChain, holdsQuit: false) { [weak self] entry in
            let work = await Task.detached(priority: .userInitiated) {
                Self.transferWork(groups, to: folder, canonical: canonical)
            }.value
            guard let first = work.first else {
                FileTransferCoordinator.release(reserved)
                self?.toast(FileTransferCopy.alreadyIn(groups, folder: folder))
                return
            }
            let next = verb == .move ? Self.selectionAfterRemoving(work.map(\.primary), from: visible) : nil
            let outcome = await coordinator.run(verb, work, to: folder, ops: ops, reservation: reserved) { await entry.replaced($0) }
            await entry.replaced(outcome.receipt?.notPutBack ?? [])
            if verb == .move { await entry.went((outcome.gone + outcome.goneInPart).map { ($0.source.primary, $0.result.primary) }) }
            entry.end()
            self?.finishTransfer(verb, outcome, of: work, folder: folder, next: next, fallback: first)
        }
        trashChain = task
    }

    /// The photos not already in `folder` (compared through symbolic
    /// links). Disk calls: call it off the main thread. One `canonical`
    /// call per distinct parent folder.
    nonisolated static func transferWork(_ groups: [ImageGroup], to folder: URL,
                                         canonical: (URL) -> String) -> [ImageGroup] {
        let target = canonical(folder)
        var parents: [String: Bool] = [:]
        return groups.filter { group in
            let parent = group.primary.deletingLastPathComponent()
            let key = parent.standardizedFileURL.path
            if let inside = parents[key] { return !inside }
            let inside = canonical(parent) == target
            parents[key] = inside
            return !inside
        }
    }

    private func finishTransfer(
        _ verb: FileVerb, _ outcome: FileTransferCoordinator.Outcome, of groups: [ImageGroup], folder: URL, next: URL?,
        fallback: ImageGroup
    ) {
        if verb == .move, !outcome.items.isEmpty {
            removeFromList(Set(outcome.gone.map(\.source.primary)), next: next)
            // Some files of a photo stayed: what is listed for it may differ now.
            if outcome.gone.count < outcome.items.count { reloadCurrentFolder() }
        }
        let misses = outcome.misses(of: groups)
        // The band for several photos, and for one whose files are not where
        // one would look for them: it stays until it is closed.
        let note = outcome.total == 1 ? outcome.note(verb) : nil
        let partly = note != nil || (outcome.total > 1 && !(misses.isEmpty && outcome.inBoth.isEmpty))
        if !partly, let failure = outcome.failures.first {
            // One photo: the toast says it all. It carries the count of the
            // LAST receipt (never read twice).
            let lost = outcome.receipt?.backupsNotSaved ?? 0
            toast(BackupNotice.appending(
                to: FileTransferCopy.failed(verb, failure.group, folder: folder, error: failure.error),
                notSaved: lost, of: max(outcome.items.count, 1), leadNamesPhotos: false), kind: .error)
        } else if !partly, outcome.items.isEmpty, let error = outcome.error {
            toast(FileTransferCopy.failed(verb, fallback, folder: folder, error: error), kind: .error)
        }
        guard let receipt = outcome.receipt, !receipt.isEmpty else {
            if partly {
                showFailures(verb, outcome, misses, note, folder: folder, undo: nil)
            } else if outcome.cancelled {
                toast(FileTransferCopy.cancelled(verb, done: 0, total: outcome.total))
            }
            return
        }
        SwappedPhotos.announce(receipt)
        registerTransferUndo(receipt)
        let mark = window?.undoManager.map(undoTopMark.stamp)
        if partly {
            showFailures(verb, outcome, misses, note, folder: folder) { [weak self] in
                guard let self, let mark else { return }
                self.undoTopMark.undo(mark, on: self.window?.undoManager)
            }
        }
        if !partly, misses.isEmpty {
            let text = outcome.cancelled
                ? FileTransferCopy.cancelled(verb, done: receipt.items.count, total: outcome.total)
                : FileTransferCopy.done(verb, receipt.items.map(\.source), folder: folder)
            let opening = FileTransferCopy.opening(text, cancelled: outcome.cancelled,
                                                   replacedPhotos: FileTransferCopy.replacedPhotos(receipt),
                                                   extraFilesTrashed: receipt.extraFilesTrashed)
            // The count of the LAST progress receipt.
            let line = FileTransferCopy.resultLine(opening, backupsNotSaved: receipt.backupsNotSaved,
                                                   of: receipt.items.count, extraFilesTrashed: receipt.extraFilesTrashed)
            showTransferNotice(line) { [weak self] in
                // Only this copy / move; a later change is undone from Edit ▸ Undo.
                guard let self, let mark else { return }
                self.undoTopMark.undo(mark, on: self.window?.undoManager)
            }
            // A later change disables this notice's Undo (Edit ▸ Undo names it).
            undoTopMark.onChange = { [weak self] in
                guard let self, self.transferNotice.message == line, self.transferNotice.buttonTitles == ["Undo"]
                else { return }
                self.transferNotice.disableButtons()
                self.undoTopMark.onChange = nil
            }
        }
    }

    /// How many landed, how many failed and why, with the names one click
    /// away. Undo takes back the ones that landed. `note`: only one photo.
    private func showFailures(_ verb: FileVerb, _ outcome: FileTransferCoordinator.Outcome, _ failures: [TransferMiss],
                              _ note: TransferPlaces.Note?, folder: URL, undo: (@MainActor () -> Void)?) {
        let counts = FileTransferCopy.partlyFailed(
            verb, done: outcome.items.count, inBoth: outcome.inBoth, failed: failures.count, skipped: outcome.skipped.count, total: outcome.total, folder: folder,
            reasons: TransferPlaces.reasons(failures), cancelled: outcome.cancelled)
        let several = [TransferPlaces.lead(failures, folder: folder), counts].compactMap { $0 }.joined(separator: " ")
        // The count of the LAST progress receipt.
        let line = FileTransferCopy.resultLine(note?.text ?? several, backupsNotSaved: outcome.receipt?.backupsNotSaved ?? 0,
                                               of: max(outcome.items.count, 1), extraFilesTrashed: outcome.receipt?.extraFilesTrashed ?? 0)
        let list = { [weak self] in
            let alert = TransferFailureList.alert(verb, failures, inBoth: outcome.inBoth)
            ShrikeAlert.present(alert, on: self?.window) { _ in }
        }
        if let note {
            // No Undo here: of a photo in both folders it would make a second
            // copy with a number, and an old photo is put back from the list.
            // Edit ▸ Undo still has it.
            return showTransferFailure(line, kind: note.isError ? .error : .info, buttons: placeButtons(note, list: list))
        }
        var buttons: [(String, () -> Void)] = [("Show List…", list)]
        if TransferPlaces.offersKept(failures) { buttons.append(("Kept Photos…", { [weak self] in self?.openKeptPhotos() })) }
        if let undo, !outcome.items.isEmpty {
            buttons.append(("Undo", { [weak self] in
                self?.hideTransferNotice()
                undo()
            }))
        }
        showTransferFailure(line, kind: failures.isEmpty ? .info : .error, buttons: buttons)
        guard undo != nil else { return }
        // A later change disables this notice's Undo; the list stays.
        undoTopMark.onChange = { [weak self] in
            guard let self, self.transferNotice.message == line else { return }
            self.transferNotice.disableButton(titled: "Undo")
            self.undoTopMark.onChange = nil
        }
    }

    private func placeButtons(_ note: TransferPlaces.Note, list: @escaping () -> Void) -> [(String, () -> Void)] {
        var buttons: [(String, () -> Void)] = []
        if note.offersKept { buttons.append(("Kept Photos…", { [weak self] in self?.openKeptPhotos() })) }
        if !note.show.isEmpty { buttons.append(("Show in Finder", { NSWorkspace.shared.activateFileViewerSelecting(note.show) })) }
        if !note.rest.isEmpty { buttons.append(("Show List…", list)) }
        return buttons
    }

    private func openKeptPhotos() {
        KeptPhotosPresenter.openList(on: window, store: services.backupStore ?? .shared, ratings: services.metadataStore)
    }

    private func registerTransferUndo(_ receipt: FileOpReceipt) {
        guard let undo = window?.undoManager else { return }
        undo.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated { target.undoTransfer(receipt) }
        }
        undo.setActionName(receipt.kind == .copy ? "Copy" : "Move")
    }

    func undoTransfer(_ receipt: FileOpReceipt) {
        let redo = FileVersionStep()
        // Nothing arrived then: there is nothing to do again.
        if !receipt.items.isEmpty, let undo = window?.undoManager {
            undo.registerUndo(withTarget: redo) { [weak self, redo] _ in
                _ = redo   // the target is not retained
                MainActor.assumeIsolated { self?.redoTransfer(receipt) }
            }
            undo.setActionName(receipt.kind == .copy ? "Copy" : "Move")
        }
        let ops = fileOps
        flushPendingOrientation()
        let order = trashOrder
        trashChain = OrientationWrites.undoTransfer(receipt, after: trashChain) { [weak self] entry in
            let (result, undone) = await SlowWork.watch("Undoing the \(receipt.kind == .copy ? "copy" : "move")", on: self?.busyHost) {
                await TransferPlaces.watching(ops) { try await ops.undo(receipt) }
            }
            let notSaved = undone.notSaved
            var failure: (any Error)?
            if case .failure(let error) = result { failure = error }
            await OrientationWrites.undone(receipt, undone, entry)
            SwappedPhotos.announce(receipt)
            guard let self else { return }
            // The band with this Undo is about the last copy or move: it is not true any more.
            if !undone.isNothing, self.transferNotice.buttonTitles.contains("Undo") { self.hideTransferNotice() }
            if let failure, undone.isNothing {
                self.window?.undoManager?.removeAllActions(withTarget: redo)
                if OrientationWrites.isAway(failure) { self.registerTransferUndo(receipt) }
            }
            if receipt.kind == .move, let folder = self.currentFolder {
                self.follow(folder: folder, selecting: receipt.items.first?.source.primary)
            }
            if let failure, let note = TransferPlaces.note(failure, receipt, undone) {
                self.showTransferFailure(note.text, kind: note.isError ? .error : .info, buttons: self.placeButtons(note) { [weak self] in
                    let alert = ShrikeAlert.make(message: "Undo could not put everything back", information: note.full,
                                                 buttons: [ShrikeAlert.Button("OK", role: .default)])
                    ShrikeAlert.present(alert, on: self?.window) { _ in }
                })
            } else if let failure {
                self.toast(BackupNotice.appending(to: FileTransferCopy.undoFailed(failure, folder: receipt.destination),
                                                  notSaved: notSaved, of: max(receipt.items.count, 1), leadNamesPhotos: false), kind: .error)
            } else if let renamed = TransferPlaces.renamedBack(receipt, undone) {
                self.showTransferNotice(BackupNotice.appending(to: renamed, notSaved: notSaved, of: max(receipt.items.count, 1), leadNamesPhotos: true))
            } else if let notice = BackupNotice.standaloneToast(lead: nil, notSaved: notSaved, of: max(receipt.items.count, 1)) {
                self.toast(notice)
            }
        }
        trashOrder = order
    }

    private func redoTransfer(_ receipt: FileOpReceipt) {
        transfer(receipt.kind == .copy ? .copy : .move, receipt.items.map(\.source), to: receipt.destination)
    }

    /// Waits for queued trashes, copies and moves (tests).
    func waitForPendingFileWork() async {
        while let task = trashChain {
            await task.value
            if trashChain == task { break }
        }
    }
}

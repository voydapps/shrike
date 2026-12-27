//
//  ViewerWindow+Rename.swift
//  ShrikeUI
//
//  Rename in the viewer: F2 / File ▸ Rename… opens the
//  sheet for the displayed group. Success shows no toast (the title
//  changes); the item keeps its place in the list. One undo step.
//

import AppKit
import ShrikeCore
import ShrikeIO

extension ViewerWindow {

    func renameDisplayed() {
        guard let item = displayedItem, !contentRoot.isEditModeActive else {
            NSSound.beep()
            return
        }
        let ops = fileOps
        let group = item.group
        let model = RenameSheetModel(group: group, validate: { ops.validate(stem: $0, for: group) })
        Task { @MainActor [weak self] in
            guard let self else { return }
            let stem: String?
            if let responder = self.renameResponderForTesting {
                stem = responder(model)
            } else {
                stem = await RenameSheet(model: model).run(on: self)
            }
            guard let stem, stem != model.oldStem else { return }
            self.rename(group, to: stem, registerUndo: true)
        }
    }

    /// Renames every file of `group`, queued behind other file work.
    func rename(_ group: ImageGroup, to stem: String, registerUndo: Bool) {
        runRename({ group }, planned: group.named(stem), { ops in try await ops.renameReporting(group, toStem: stem) }, done: { [weak self] result in
            if registerUndo { self?.registerRenameUndo(RenameStep(result)) }
        })
    }

    /// Undo / Redo of a rename: from its own result (filled in `from` when
    /// the earlier step finished), through this window's `FileOps` (the
    /// earlier-name memory is per instance; relaxed rules). Its result goes
    /// into `into`, which the step already registered on the other stack reads.
    func undoRename(from box: RenameStep, into next: RenameStep) {
        // Read after the earlier step ran (it may still be queued now).
        let name = box.result.map { $0.group.named($0.earlierStem) }
        runRename({ box.shownGroup }, planned: name, { ops in
            // The earlier step failed: told with the rename failure toast, never silent.
            guard let result = box.result else { throw CancellationError() }
            return try await ops.undoRename(result)
        }, done: { next.result = $0 })
    }

    private func runRename(_ shownGroup: @escaping @MainActor () -> ImageGroup?, planned name: URL?, _ work: @escaping @MainActor (FileOps) async throws -> RenameResult?,
                           done: @escaping @MainActor (RenameResult) -> Void) {
        let ops = fileOps
        flushPendingOrientation()
        let now = shownGroup()?.primary
        var plan: [(from: URL, to: URL)] = []
        if let now, let name { plan = [(now, name)] }
        trashChain = OrientationWrites.fileWork(.move, now.map { [$0] } ?? [], planned: plan,
                                                after: trashChain) { [weak self] entry in
            let group = shownGroup()
            do {
                let what = "Renaming “\(FileNameFit.short(group?.displayName ?? ""))”"
                guard let result = try await SlowWork.watch(what, on: self?.contentRoot.toastHost, { try await work(ops) }) else { return }
                if let group { await entry.went([(group.primary, result.group.primary)]) }
                entry.end()
                done(result)
                self?.didRename(from: group ?? result.group, to: result.group)
                if let notice = BackupNotice.standaloneToast(lead: BackupNotice.renamed,
                                                             notSaved: result.backupsNotSaved, of: 1) {
                    self?.contentRoot.toast(notice)
                }
            } catch {
                guard let group else { return }
                self?.contentRoot.toast(ToastContent(RenameCopy.failed(group, error: error), kind: .error))
            }
        }
    }

    private func didRename(from old: ImageGroup, to new: ImageGroup) {
        guard old.primary != new.primary else { return }
        var names: [String: URL] = [:]
        for (was, now) in zip(old.allURLs, new.allURLs) { names[GroupList.canonical(was)] = now }
        // As when another program renames it: the photo one sees has its new name in this turn, a key pressed next is for it.
        guard applyRenames(names) else { return }
        syncListKeepingDisplayed(names)
        // The name was perhaps that of a photo on the screen that another program took away,
        // or the file is not the one of the picture any more.
        settle([])
        if displayedItem?.group.primary == new.primary { followInBrowserSoon(new.primary) }
    }

    private func registerRenameUndo(_ step: RenameStep) {
        windowUndoManager.registerUndo(withTarget: self) { target in
            MainActor.assumeIsolated {
                // Registered here, while the manager is undoing, so the
                // inverse lands on the redo stack (and the other way round).
                let next = RenameStep(nil, source: step)
                target.registerRenameUndo(next)
                target.undoRename(from: step, into: next)
            }
        }
        windowUndoManager.setActionName("Rename")
    }
}

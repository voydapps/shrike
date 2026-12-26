//
//  BrowserWindowController+Revert.swift
//  ShrikeUI
//
//  File ▸ Revert to Original… in the Browser: acts on the
//  selection when it is ONE item that Shrike edited (pencil badge). Same
//  flow as the viewer: the Revert alert, the original's bytes replace the file
//  (the current bytes are kept first), the thumbnail and a paired viewer
//  refresh, toast "Reverted “x” to the original." · Undo. ⌘Z puts the
//  edited version back.
//

import AppKit
import ShrikeCore
import ShrikeIO

extension BrowserWindowController {

    /// The one selected item, when Shrike edited it and kept the original.
    var revertableSelection: BrowserItem? {
        let items = contentController.selectedItems
        guard items.count == 1, items[0].edited, items[0].url.isFileURL,
              services.backupStore != nil else { return nil }
        return items[0]
    }

    func revertSelectionToOriginal() {
        guard let item = revertableSelection, let store = services.backupStore else { return }
        let url = item.url
        let name = item.group.displayName
        revertTask = Task { @MainActor [weak self] in
            // `availability` checks that the file is still the one Shrike
            // wrote and that the original backup is readable.
            let availability = await store.availability(for: url)
            guard let self else { return }
            guard availability.canRevert, let original = availability.originalRecord else {
                self.toast(BackupNotice.revertNotPossible, kind: .error)
                return
            }
            let title = SaveCopy.revertTitle(name)
            let choice: Int?
            if let responder = self.alertResponderForTesting {
                choice = responder(title)
            } else {
                choice = await ShrikeAlert.run(
                    message: title, information: SaveCopy.revertMessage(original.createdAt),
                    buttons: [.cancel(), ShrikeAlert.Button("Revert", role: .default)], on: self.window
                )
            }
            guard choice == 1 else { return }
            // In line with the turns of this photo, whatever window they come from.
            self.flushPendingOrientation()
            await OrientationWrites.rotate([url], owner: nil) { [weak self] entry in
                guard let self else { return }
                self.watcherScope.ignore(paths: [url], for: .seconds(2))
                do {
                    let preRevert = try await OrientationWrites.revert(url, name, in: store, entry, on: self.busyHost)
                    self.fileVersionsLanded(urls: [url])
                    self.registerFileVersionUndo([FileVersionStep(record: preRevert, url)],
                                                 actionName: "Revert to Original")
                    self.undoToast(ToastContent(SaveCopy.reverted(name), actionTitle: "Undo"))
                } catch {
                    self.toast(SaveCopy.revertFailed(name, error: error), kind: .error)
                }
            }.value
        }
    }
}

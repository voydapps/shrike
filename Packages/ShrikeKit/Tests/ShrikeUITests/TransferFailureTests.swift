//
//  TransferFailureTests.swift
//  ShrikeUITests
//
//  A copy or move where photos fail says how many, why, and which; the
//  Replace question tells the truth on a disk without a Trash; no error
//  code reaches the user. No window is shown.
//

import XCTest
import AppKit
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

private struct SaysWhy: LocalizedError {
    var errorDescription: String? { "The photo could not be written" }
    var failureReason: String? { "the disk is full" }
}
private enum SaysNothing: Error { case broken, worse }

@MainActor
final class TransferFailureTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("transfer-fail-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Card", isDirectory: true)
        target = root.appendingPathComponent("Photos", isDirectory: true)
        for folder in [dir!, target!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    }

    override func tearDown() async throws {
        for url in (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        }
        try? FileManager.default.removeItem(at: root)
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Five photos on the "card"; the ones in `locked` can't be read.
    private func browser(locked: Set<Int>) async throws -> (BrowserWindowController, [ImageGroup]) {
        let urls = (1...5).map { dir.appendingPathComponent("p\($0).jpg") }
        for (index, url) in urls.enumerated() {
            try Data([0xFF, 0xD8, 0xFF, UInt8(index)]).write(to: url)
        }
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let browser = BrowserWindowController(services: services, initialFolder: dir)
        browser.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { url in
            try FileManager.default.removeItem(at: url)
            return url
        })
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        browser.transfers.conflictResponder = { _ in XCTFail("no question is expected here"); return ConflictAnswer(.skip) }
        let loaded = await waitUntil { browser.contentController.visibleItems.count == 5 }
        XCTAssertTrue(loaded)
        for index in locked {
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: urls[index - 1].path)
        }
        return (browser, urls.map { ImageGroup(primary: $0) })
    }

    // MARK: The Browser's result

    func testPartOfACopyFailedSaysHowManyWhyAndOffersUndo() async throws {
        let (browser, groups) = try await browser(locked: [2, 4])
        defer { browser.close() }
        browser.transfer(.copy, groups, to: target)
        await browser.waitForPendingFileWork()
        let band = browser.transferNotice
        XCTAssertTrue(band.message.hasPrefix("Copied 3 of 5 photos to “Photos”. 2 weren't copied. "), band.message)
        XCTAssertTrue(band.message.localizedCaseInsensitiveContains("permission"), "the reason: \(band.message)")
        XCTAssertEqual(band.kind, .error)
        XCTAssertEqual(band.buttonTitles, ["Show List…", "Undo", "Close"])

        browser.undoTopMark.undo(try XCTUnwrap(browser.window?.undoManager.map(browser.undoTopMark.stamp)),
                                 on: browser.window?.undoManager)
        await browser.waitForPendingFileWork()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [], "Undo takes back the three")
    }

    /// Undo from the menu: the band would go on saying that they were copied.
    func testTheBandGoesWhenItsCopyIsUndone() async throws {
        let (browser, groups) = try await browser(locked: [2])
        defer { browser.close() }
        browser.transfer(.copy, groups, to: target)
        await browser.waitForPendingFileWork()
        XCTAssertFalse(browser.transferNotice.isHidden)
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(try names(target), [])
        XCTAssertTrue(browser.transferNotice.isHidden, browser.transferNotice.message)
    }

    /// Select All, Move to Trash, and some stay: nothing is selected, and the panel says so.
    func testThePanelAfterATrashThatLeavesSome() async throws {
        let (browser, groups) = try await browser(locked: [])
        defer { browser.close() }
        let bin = root!
        browser.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { url in
            if url.lastPathComponent < "p3" { throw FileOpsError.io(url, reason: "“\(url.lastPathComponent)” is locked.") }
            let to = bin.appendingPathComponent(UUID().uuidString)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        browser.contentController.selectAll()
        XCTAssertEqual(browser.contentController.selectedItems.count, groups.count)
        browser.trash(browser.contentController.selectedItems)
        await browser.waitForPendingTrash()
        await browser.waitForInspectorInfo()
        XCTAssertEqual(browser.contentController.visibleItems.count, 2)
        XCTAssertEqual(browser.inspectorStateForTesting.count, browser.contentController.selectedItems.count)
        XCTAssertEqual(browser.contentController.selectedItems.count, 0)
    }

    func testAnotherChangeTurnsOnlyUndoOff() async throws {
        let (browser, groups) = try await browser(locked: [2])
        defer { browser.close() }
        browser.transfer(.copy, groups, to: target)
        await browser.waitForPendingFileWork()
        browser.undoTopMark.onChange?()
        XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show List…", "Undo", "Close"])
        XCTAssertEqual(browser.transferNotice.buttonsEnabled, [true, false, true])
    }

    func testAllFailedHasNoUndo() async throws {
        let (browser, groups) = try await browser(locked: [1, 2, 3, 4, 5])
        defer { browser.close() }
        browser.transfer(.copy, groups, to: target)
        await browser.waitForPendingFileWork()
        XCTAssertTrue(browser.transferNotice.message.hasPrefix("Couldn't copy 5 of 5 photos to “Photos”. "),
                      browser.transferNotice.message)
        XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show List…", "Close"])
    }

    /// Nothing arrived at all: every photo is counted and listed, in the band
    /// that stays, not one name in a message that goes away.
    func testAWholeCopyThatFailsIsNotAboutOnePhoto() async throws {
        for gone in [false, true] {
            let (browser, groups) = try await browser(locked: [])
            defer { browser.close() }
            let folder = target.appendingPathComponent(gone ? "Gone" : "Locked", isDirectory: true)
            if !gone {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            }
            browser.transfer(.copy, groups, to: folder)
            await browser.waitForPendingFileWork()
            let text = browser.transferNotice.message
            XCTAssertTrue(text.hasPrefix("Couldn't copy 5 of 5 photos to “\(folder.lastPathComponent)”. "), "gone \(gone): \(text)")
            XCTAssertTrue(text.contains(gone ? "folder" : "permission"), text)
            XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show List…", "Close"])
            XCTAssertNil(browser.toastHost.content, "no passing toast about one of them")
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        }
    }

    func testSkippedPhotosAreCounted() async throws {
        let (browser, groups) = try await browser(locked: [5])
        defer { browser.close() }
        for index in [1, 2] { try Data([1]).write(to: target.appendingPathComponent("p\(index).jpg")) }
        browser.transfers.conflictResponder = { _ in ConflictAnswer(.skip) }
        browser.transfer(.copy, groups, to: target)
        await browser.waitForPendingFileWork()
        let text = browser.transferNotice.message
        XCTAssertTrue(text.hasPrefix("Copied 2 of 5 photos to “Photos”. 2 were skipped. 1 wasn't copied. "), text)
    }

    /// The disk with the photos is unplugged, and plugged in again.
    private func disk() throws -> (folder: URL, plug: (Bool) throws -> Void) {
        let volumes = root.appendingPathComponent("Volumes", isDirectory: true), usb = volumes.appendingPathComponent("usb", isDirectory: true)
        let folder = usb.appendingPathComponent("Selects", isDirectory: true), away = root.appendingPathComponent("away")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        FileOps.volumes = volumes.standardizedFileURL.path + "/"
        addTeardownBlock { FileOps.volumes = "/Volumes/" }
        return (folder, { try FileManager.default.moveItem(at: $0 ? away : usb, to: $0 ? usb : away) })
    }

    private func names(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }

    func testUndoOfAMoveOrCopyWaitsForTheDisk() async throws {
        for (verb, inViewer) in [(FileVerb.move, false), (.copy, false), (.move, true), (.copy, true)] {
            let what = "\(verb) viewer \(inViewer)"
            let (folder, plug) = try disk()
            let (browser, groups) = try await browser(locked: [])
            defer { browser.close() }
            var services = ShrikeServices.makeDefault()
            services.backupStore = nil
            let viewer = ViewerWindow(groups: groups, startIndex: 0, services: services)
            defer { viewer.close() }
            viewer.fileOps = browser.fileOps
            viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
            viewer.transfers.conflictResponder = browser.transfers.conflictResponder
            let manager = try XCTUnwrap(inViewer ? viewer.undoManagerForTesting : browser.window?.undoManager)
            func done() async { if inViewer { await viewer.waitForPendingFileWork() } else { await browser.waitForPendingFileWork() } }
            func undo() async { manager.undo(); await done() }
            for group in groups.prefix(3) {
                if inViewer { viewer.transfer(verb, group, to: folder) } else { browser.transfer(verb, [group], to: folder) }
                await done()
            }
            await undo()
            XCTAssertEqual(try names(folder), ["p1.jpg", "p2.jpg"], what)

            try plug(false)
            for _ in 0..<2 {
                await undo()
                let said = inViewer ? viewer.contentRootForTesting.toastHost.content : browser.toastHost.content
                XCTAssertEqual(said?.message, "Couldn't undo. The disk “usb” is no longer connected.", what)
                XCTAssertTrue(manager.canUndo, what)
                XCTAssertFalse(manager.canRedo, what)
            }
            try plug(true)
            await undo()
            XCTAssertEqual(try names(folder), ["p1.jpg"], "\(what): the same step works now")
            manager.redo(); await done()
            XCTAssertEqual(try names(folder), ["p1.jpg", "p2.jpg"], what)
            while manager.canUndo { await undo() }
            XCTAssertEqual(try names(folder), [], what)
            XCTAssertEqual(try names(dir).count, 5, what)
            try FileManager.default.removeItem(at: folder)
        }
    }

    /// The Trash of a disk goes with the disk: the photo is not "no longer in the Trash".
    func testPutBackWhileTheDiskIsAway() async throws {
        let (folder, plug) = try disk(), photo = folder.appendingPathComponent("a.jpg")
        try Data([1]).write(to: photo)
        let bin = folder.deletingLastPathComponent().appendingPathComponent("bin.jpg")
        let ops = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { try FileManager.default.moveItem(at: $0, to: bin); return bin })
        let receipt = try await ops.trash([ImageGroup(primary: photo)])
        try plug(false)
        do { _ = try await ops.restore(receipt); XCTFail("the disk is away") } catch {
            XCTAssertEqual(FileActionCopy.putBackFailed("a.jpg", error: error), "Couldn't put back “a.jpg”. The disk “usb” is no longer connected.")
        }
        try plug(true)
        _ = try await ops.restore(receipt)
        XCTAssertEqual(try names(folder), ["a.jpg"])
    }

    /// Another disk of the same name is connected: its photos are other photos.
    func testUndoWaitsForItsOwnDisk() async throws {
        let (folder, plug) = try disk(), usb = folder.deletingLastPathComponent(), fm = FileManager.default
        func write(_ text: String, _ url: URL) throws { try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true); try Data(text.utf8).write(to: url) }
        func read(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
        for id in ["1", nil] {
            // From the Mac to the disk, and from the disk to the Mac.
            for (verb, toDisk) in [(FileVerb.move, true), (.copy, true), (.move, false)] {
                let what = "\(verb) to the disk \(toDisk), number \(id ?? "-")"
                let (browser, groups) = try await browser(locked: [])
                defer { browser.close() }
                let manager = try XCTUnwrap(browser.window?.undoManager)
                let onDisk = folder.appendingPathComponent("p1.jpg"), onMac = toDisk ? groups[0].primary : target.appendingPathComponent("p1.jpg")
                if let id { try write(id, usb.appendingPathComponent(".id")) }
                try? fm.removeItem(at: onDisk); try? fm.removeItem(at: onMac)
                try write("mine", toDisk ? onMac : onDisk)
                browser.transfer(verb, [ImageGroup(primary: toDisk ? onMac : onDisk)], to: toDisk ? folder : target)
                await browser.waitForPendingFileWork()
                XCTAssertEqual(read(toDisk ? onDisk : onMac), "mine", what)

                try plug(false)
                if id != nil { try write("2", usb.appendingPathComponent(".id")) }
                try write("another", toDisk ? onDisk : folder.appendingPathComponent("else.jpg"))
                manager.undo()
                await browser.waitForPendingFileWork()
                if id != nil {
                    XCTAssertEqual(browser.toastHost.content?.message, "Couldn't undo. The disk “usb” is no longer connected.", what)
                    XCTAssertTrue(manager.canUndo, what)
                    XCTAssertEqual(read(toDisk ? onDisk : folder.appendingPathComponent("else.jpg")), "another", what)
                    if !toDisk { XCTAssertNil(read(onDisk), "\(what): nothing is put on the other disk"); XCTAssertEqual(read(onMac), "mine", what) }
                }
                try fm.removeItem(at: usb)
                try plug(true)
                if id != nil {
                    manager.undo()
                    await browser.waitForPendingFileWork()
                    XCTAssertEqual(read(toDisk ? onMac : onDisk), "mine", what)
                    XCTAssertNil(read(toDisk ? onDisk : onMac), what)
                }
            }
            try? fm.removeItem(at: usb.appendingPathComponent(".id"))
        }
    }

    /// The viewer lists nothing of the other disk either.
    func testTheViewerDoesNotListAPhotoOfAnotherDisk() async throws {
        let (folder, plug) = try disk(), usb = folder.deletingLastPathComponent(), fm = FileManager.default
        let urls = ["p1.jpg", "p2.jpg"].map { folder.appendingPathComponent($0) }
        for url in urls { try Data([1]).write(to: url) }
        try Data("1".utf8).write(to: usb.appendingPathComponent(".id"))
        var services = ShrikeServices.makeDefault()
        services.backupStore = nil
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services)
        defer { viewer.close() }
        viewer.stopWatching()
        viewer.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil)
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfer(.move, ImageGroup(primary: urls[0]), to: target)
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(viewer.groups.map(\.primary), [urls[1]])
        try plug(false)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("2".utf8).write(to: usb.appendingPathComponent(".id"))
        try Data([2]).write(to: urls[0])
        viewer.performUndo()
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, "Couldn't undo. The disk “usb” is no longer connected.")
        XCTAssertEqual(viewer.groups.map(\.primary), [urls[1]])
        XCTAssertTrue(viewer.undoManagerForTesting.canUndo)
    }

    /// Two photos on the way back, and one step more is asked for before the first is refused.
    func testUndoTwiceWhileTheDiskIsAway() async throws {
        let (folder, plug) = try disk(), (browser, groups) = try await browser(locked: [])
        defer { browser.close() }
        let manager = try XCTUnwrap(browser.window?.undoManager)
        for group in groups.prefix(2) { browser.transfer(.move, [group], to: folder); await browser.waitForPendingFileWork() }
        try plug(false)
        manager.undo(); manager.undo()
        await browser.waitForPendingFileWork()
        try plug(true)
        XCTAssertFalse(manager.canRedo)
        XCTAssertEqual(try names(folder), ["p1.jpg", "p2.jpg"])
        while manager.canUndo { manager.undo(); await browser.waitForPendingFileWork() }
        XCTAssertEqual(try names(folder), [], "both can still be undone")
    }

    /// The photo itself is gone: that step can never work, so it does not stand before the older ones.
    func testUndoOfAMoveOfAPhotoThatIsGoneOffersNoRedo() async throws {
        let (browser, groups) = try await browser(locked: [])
        defer { browser.close() }
        let manager = try XCTUnwrap(browser.window?.undoManager)
        for group in groups.prefix(2) { browser.transfer(.move, [group], to: target); await browser.waitForPendingFileWork() }
        try FileManager.default.removeItem(at: target.appendingPathComponent("p2.jpg"))
        manager.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(browser.toastHost.content?.message, "Couldn't undo — “p2.jpg” no longer exists.")
        XCTAssertFalse(manager.canRedo)
        manager.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(try names(target), [])
        XCTAssertTrue(manager.canRedo)
    }

    func testAFailedUndoSaysWhy() {
        let copy = target.appendingPathComponent("a.jpg")
        XCTAssertEqual(FileTransferCopy.undoFailed(FileOpsError.notFound(copy), folder: target), "Couldn't undo — “a.jpg” no longer exists.")
        XCTAssertEqual(FileTransferCopy.undoFailed(FileOpsError.destinationUnavailable(target), folder: target),
                       "Couldn't undo — “Photos” no longer exists.")
        let denied = FileTransferCopy.undoFailed(FileOpsError.permissionDenied(copy), folder: target)
        XCTAssertFalse(denied.contains("no longer exists"), denied)
        XCTAssertTrue(denied.localizedCaseInsensitiveContains("permission"), denied)
        XCTAssertEqual(FileTransferCopy.undoFailed(SaysWhy(), folder: target), "Couldn't undo. The disk is full.")
        XCTAssertEqual(FileTransferCopy.undoFailed(SaysNothing.broken, folder: target), "Couldn't undo.")
    }

    func testAFailedPutBackSaysWhy() {
        let url = dir.appendingPathComponent("a.jpg")
        XCTAssertEqual(FileActionCopy.putBackFailed("a.jpg", error: FileOpsError.notFound(url)), FileActionCopy.noLongerInTrash("a.jpg"))
        let denied = FileActionCopy.putBackFailed("a.jpg", error: FileOpsError.permissionDenied(url))
        XCTAssertTrue(denied.hasPrefix("Couldn't put back “a.jpg”. ") && denied.localizedCaseInsensitiveContains("permission"), denied)
    }

    // MARK: Texts

    func testTheText() {
        func text(_ done: Int, _ failed: Int, _ total: Int, _ reasons: [String?], cancelled: Bool = false,
                  verb: FileVerb = .copy) -> String {
            FileTransferCopy.partlyFailed(verb, done: done, failed: failed, total: total, folder: target,
                                          reasons: reasons, cancelled: cancelled)
        }
        let full = "The disk is full."
        XCTAssertEqual(text(60, 40, 100, [full, full]),
                       "Copied 60 of 100 photos to “Photos”. 40 weren't copied. The disk is full.")
        XCTAssertEqual(text(99, 1, 100, [nil], verb: .move), "Moved 99 of 100 photos to “Photos”. 1 wasn't moved.")
        XCTAssertEqual(text(98, 2, 100, [full, nil]), "Copied 98 of 100 photos to “Photos”. 2 weren't copied.",
                       "different reasons: only the list names them")
        XCTAssertEqual(text(0, 5, 5, [full]), "Couldn't copy 5 of 5 photos to “Photos”. The disk is full.")
        XCTAssertEqual(text(3, 2, 10, [full], cancelled: true),
                       "Copied 3 of 10 photos to “Photos”. 2 weren't copied. The disk is full. The rest were canceled.")
    }

    func testTheListNamesEveryFailedPhoto() throws {
        let failures = (1...30).map {
            let url = dir.appendingPathComponent("IMG_\($0).jpg")
            return TransferMiss(group: ImageGroup(primary: url), error: FileOpsError.permissionDenied(url))
        }
        let lines = FileTransferCopy.failureList(.copy, failures).components(separatedBy: "\n")
        XCTAssertEqual(lines.count, 30)
        XCTAssertTrue(lines[29].hasPrefix("IMG_30.jpg: "), lines[29])
        let alert = TransferFailureList.alert(.copy, failures)
        XCTAssertEqual(alert.messageText, "30 photos weren't copied")
        let text = try XCTUnwrap((alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)
        XCTAssertEqual(text.string, FileTransferCopy.failureList(.copy, failures))
        XCTAssertFalse(text.isEditable)
        XCTAssertTrue(text.isSelectable)
    }

    func testReasonsNeverCarryACode() {
        XCTAssertEqual(ErrorReason.sentence(SaysWhy()), "The disk is full.")
        XCTAssertEqual(ErrorReason.line(SaysWhy()), "The photo could not be written.")
        XCTAssertNil(ErrorReason.sentence(SaysNothing.broken))
        XCTAssertTrue(ErrorReason.isMadeUp(SaysNothing.broken.localizedDescription), SaysNothing.broken.localizedDescription)
        XCTAssertFalse(ErrorReason.isMadeUp("Couldn't open IMG (12)."))
        XCTAssertTrue(ErrorReason.isMadeUp(NSError(domain: "a.b", code: -5).localizedDescription))
        XCTAssertEqual(ErrorReason.line(SaysNothing.worse), "Something went wrong with this file.")
        let url = dir.appendingPathComponent("x.jpg")
        XCTAssertNotNil(ErrorReason.sentence(FileOpsError.readOnlyVolume(url)))
        for error: any Error in [FileOpsError.nameTaken(url), FileOpsError.io(url, reason: "x"),
                                 FileOpsError.noTrash(volumeName: "NAS", url: url), LosslessRotateError.sourceMissing] {
            XCTAssertFalse(ErrorReason.isMadeUp(ErrorReason.line(error)), ErrorReason.line(error))
        }
        let system = CocoaError(.fileWriteOutOfSpace)
        XCTAssertFalse(ErrorReason.isMadeUp(ErrorReason.line(system)))
    }

    // MARK: Replace and the Trash

    func testReplaceTextPerDisk() {
        func text(_ trash: TrashAvailability, _ extra: [String] = [], days: Int? = 30) -> String {
            FileTransferCopy.conflictMessage(trash: trash, alsoReplacing: extra, backupDays: days)
        }
        XCTAssertEqual(text(.yes), "Replacing it moves the existing file to the Trash.")
        XCTAssertEqual(text(.no), "This disk has no Trash. Replacing it deletes the existing file. "
            + "Shrike keeps a backup for 30 days, so Undo can bring it back.")
        XCTAssertFalse(text(.no, ["a.CR3"]).contains("to the Trash"))
        XCTAssertTrue(text(.no, ["a.CR3"]).contains("also deletes “a.CR3”, because it belongs to the same photo."))
        XCTAssertFalse(text(.no, days: nil).contains("deletes"), "without a backup Replace stops")
        XCTAssertFalse(text(.unknown, days: nil).contains("deleted"))
        XCTAssertTrue(text(.unknown).hasSuffix("If this disk has no Trash, the file is deleted instead. "
            + "Shrike keeps a backup for 30 days, so Undo can bring it back."))
    }

    func testTrashCheck() {
        XCTAssertEqual(TrashAvailability.decide(found: true, isLocal: false), .yes)
        XCTAssertEqual(TrashAvailability.decide(found: false, isLocal: false), .no)
        XCTAssertEqual(TrashAvailability.decide(found: false, isLocal: true), .unknown, "a new local disk looks like this")
        XCTAssertEqual(TrashAvailability.decide(found: false, isLocal: nil), .unknown)
        XCTAssertEqual(TrashAvailability.check(target), .yes)
        XCTAssertNotEqual(TrashAvailability.check(URL(fileURLWithPath: "/dev")), .yes)
    }

    func testTheQuestionUsesTheCheckOffTheMainThread() async {
        let transfer = FileTransferCoordinator(window: nil)
        transfer.trashCheck = { _ in XCTAssertFalse(Thread.isMainThread); return .no }
        var shown = ""
        transfer.conflictAlertPresenter = { alert, completion in
            shown = alert.informativeText
            Task { @MainActor in completion(.abort) }
            return { _ in }
        }
        let url = target.appendingPathComponent("a.jpg")
        _ = await transfer.askConflict(FileConflict(incoming: ImageGroup(primary: dir.appendingPathComponent("a.jpg")),
                                                    existing: [url], destinationFolder: target, remainingConflicts: 0))
        XCTAssertTrue(shown.hasPrefix("This disk has no Trash. Replacing it deletes the existing file."), shown)
    }
}

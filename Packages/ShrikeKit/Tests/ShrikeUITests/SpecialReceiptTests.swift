//
//  SpecialReceiptTests.swift
//  ShrikeUITests
//
//  Two rare ends of a copy or move: nothing arrived but a replaced photo
//  could not be put back, and a photo another app changed during the move,
//  which is in both folders. No window is shown.
//

import XCTest
import AppKit
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class SpecialReceiptTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var store: BackupStore!
    /// The disk works again.
    private let repaired = OSAllocatedUnfairLock(initialState: false)

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("receipts-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Card", isDirectory: true)
        target = root.appendingPathComponent("Photos", isDirectory: true)
        for folder in [dir!, target!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private func write(_ names: String..., in folder: URL? = nil, _ text: String = "new") throws -> [URL] {
        try names.map { name in
            let url = (folder ?? dir).appendingPathComponent(name)
            try Data((text + name).utf8).write(to: url)
            return url
        }
    }

    private func text(_ url: URL) -> String? { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } }
    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    /// No Trash on the disk; the new photo can't be put in place and the old
    /// one can't be put back, until `repaired`.
    private func brokenDisk() -> FileOps {
        let repaired = self.repaired
        return FileOps(metadata: nil, backups: store, watchers: nil,
                       trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                       copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                       removeFile: { try FileManager.default.removeItem(at: $0) },
                       checkpoint: { step, url in
                           guard !repaired.withLock({ $0 }), url.lastPathComponent.contains("x.jpg") else { return }
                           if step == .place || step == .putBack { throw POSIXError(.EIO) }
                       })
    }

    /// Another app saves `name` in the moment the move removes it; once, so
    /// the Undo is left alone.
    private func changing(_ name: String) -> FileOps {
        let changed = OSAllocatedUnfairLock(initialState: false)
        return FileOps(metadata: nil, backups: store, watchers: nil,
                trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                removeFile: { try FileManager.default.removeItem(at: $0) },
                checkpoint: { step, url in
                    guard step == .removeSource, url.lastPathComponent == name else { return }
                    let first = changed.withLock { was in defer { was = true }; return !was }
                    if first { try Data("changed meanwhile".utf8).write(to: url) }
                })
    }

    private func services() -> ShrikeServices {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        return services
    }

    private func viewer(_ urls: [URL], _ ops: FileOps) -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
        viewer.markDisplayedForTesting(0)
        return viewer
    }

    private func browser(_ count: Int, _ ops: FileOps) async throws -> BrowserWindowController {
        let browser = BrowserWindowController(services: services(), initialFolder: dir)
        browser.fileOps = ops
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        browser.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
        let loaded = await waitUntil { browser.contentController.visibleItems.count == count }
        XCTAssertTrue(loaded)
        return browser
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func listed(_ browser: BrowserWindowController) -> [String] {
        browser.contentController.allItems.map(\.url.lastPathComponent).sorted()
    }

    // MARK: Nothing arrived, but Undo has work

    func testViewerTellsWhereTheOldPhotoIsAndUndoBringsItBack() async throws {
        let urls = try write("x.jpg")
        _ = try write("x.jpg", in: target, "old")
        let viewer = viewer(urls, brokenDisk())
        defer { viewer.close() }
        viewer.transfer(.copy, ImageGroup(primary: urls[0]), to: target)
        await viewer.waitForPendingFileWork()
        XCTAssertNotEqual(viewer.contentRootForTesting.toastHost.content?.message.hasPrefix("Copied"), true, "nothing was copied")
        let toast = viewer.contentRootForTesting.toastHost.content
        XCTAssertTrue(toast?.message.hasPrefix("The old “x.jpg” is safe in Shrike's backups. The new one was not copied: ") == true, toast?.message ?? "nothing")
        XCTAssertEqual(toast?.actionTitle, "Kept Photos…")
        XCTAssertEqual(toast?.customDuration, 12)
        XCTAssertNil(text(target.appendingPathComponent("x.jpg")))
        let undo = viewer.undoManagerForTesting
        XCTAssertTrue(undo.canUndo)

        repaired.withLock { $0 = true }
        viewer.performUndo()
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(text(target.appendingPathComponent("x.jpg")), "oldx.jpg", "Undo brings it back")
        XCTAssertFalse(undo.canRedo, "there is nothing to do again")
    }

    func testBrowserTellsItToo() async throws {
        for others in [[], ["a.jpg", "b.jpg"]] {
            for name in names(in: dir) + ["-"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
            for name in names(in: target) { try? FileManager.default.removeItem(at: target.appendingPathComponent(name)) }
            repaired.withLock { $0 = false }
            _ = try write("x.jpg")
            for other in others { _ = try write(other) }
            _ = try write("x.jpg", in: target, "old")
            let browser = try await browser(1 + others.count, brokenDisk())
            defer { browser.close() }
            browser.transfer(.copy, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            let band = browser.transferNotice
            XCTAssertTrue(band.message.hasPrefix(others.isEmpty ? "The old “x.jpg” is safe in Shrike's backups. The new one was not copied: "
                : "The old photo of 1 of them is safe in Shrike's backups. Copied 2 of 3 photos to “Photos”. 1 wasn't copied. "), band.message)
            XCTAssertEqual(band.buttonTitles, others.isEmpty ? ["Kept Photos…", "Close"] : ["Show List…", "Kept Photos…", "Undo", "Close"])
            XCTAssertEqual(band.kind, .error)
            XCTAssertNil(browser.toastHost.content)

            repaired.withLock { $0 = true }
            browser.window?.undoManager?.undo()
            await browser.waitForPendingFileWork()
            XCTAssertEqual(text(target.appendingPathComponent("x.jpg")), "oldx.jpg")
            XCTAssertEqual(names(in: target), ["x.jpg"])
            XCTAssertEqual(browser.window?.undoManager?.canRedo, !others.isEmpty, "Redo only when something was copied")
        }
    }

    // MARK: In both folders

    func testAPhotoChangedDuringTheMoveStaysInTheBrowsersListAndCountsOnce() async throws {
        _ = try write("a.jpg", "b.jpg", "c.jpg")
        let browser = try await browser(3, changing("b.jpg"))
        defer { browser.close() }
        browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
        await browser.waitForPendingFileWork()
        XCTAssertEqual(names(in: dir), ["b.jpg"])
        XCTAssertEqual(names(in: target), ["a.jpg", "b.jpg", "c.jpg"])
        let kept = await waitUntil { self.listed(browser) == ["b.jpg"] }
        XCTAssertTrue(kept, "\(listed(browser))")
        XCTAssertEqual(browser.transferNotice.message,
                       "Moved 3 photos to “Photos”. 1 of them is in both folders, because it was changed during the move.")
        XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show List…", "Undo", "Close"])
        XCTAssertEqual(browser.transferNotice.kind, .info, "nothing is missing")
        // Undo: two come home; the third finds its name taken.
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(names(in: dir), ["a.jpg", "b 2.jpg", "b.jpg", "c.jpg"])
        XCTAssertEqual(browser.transferNotice.message, "“b.jpg” is back in “Card” as “b 2.jpg”, because its name was taken.")
        XCTAssertEqual(FileTransferCopy.failureListTitle(.move, count: 0, inBoth: 1), "1 photo is in both folders")
        XCTAssertEqual(FileTransferCopy.failureListTitle(.move, count: 2, inBoth: 1), "2 photos weren't moved, 1 photo is in both folders")
    }

    func testAPhotoChangedDuringTheMoveStaysInTheViewersList() async throws {
        let urls = try write("a.jpg", "b.jpg")
        let viewer = viewer(urls, changing("a.jpg"))
        defer { viewer.close() }
        viewer.transfer(.move, ImageGroup(primary: urls[0]), to: target)
        XCTAssertEqual(viewer.groups.count, 1, "leaves the list at once")
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), ["a.jpg", "b.jpg"], "it is still there")
        let toast = viewer.contentRootForTesting.toastHost.content
        XCTAssertEqual(toast?.message, "“a.jpg” is in both folders. It was changed during the move, so Shrike did not delete it from “Card”.")
        XCTAssertEqual(toast?.kind, .text)
        XCTAssertEqual(toast?.actionTitle, "Show in Finder")
        XCTAssertEqual(viewer.undoManagerForTesting.undoActionName, "Move")
    }

    func testOnePhotoInBothFoldersHasNoUndoButton() async throws {
        _ = try write("a.jpg")
        let browser = try await browser(1, changing("a.jpg"))
        defer { browser.close() }
        browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
        await browser.waitForPendingFileWork()
        XCTAssertEqual(browser.transferNotice.message, "“a.jpg” is in both folders. It was changed during the move, so Shrike did not delete it from “Card”.")
        XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show in Finder", "Close"])
        XCTAssertEqual(browser.transferNotice.kind, .info)
        XCTAssertEqual(browser.window?.undoManager?.canUndo, true, "Edit ▸ Undo still has it")
    }

    /// RAW and JPEG, and only the RAW changes in the last moment.
    func testOnlyTheRAWStayed() async throws {
        for others in [[], ["q.jpg"]] {
            for folder in [dir!, target!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
            _ = try write("p.jpg", "p.CR3")
            for other in others { _ = try write(other) }
            let browser = try await browser(1 + others.count, changing("p.CR3"))
            defer { browser.close() }
            browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            XCTAssertEqual(names(in: dir), ["p.CR3"])
            XCTAssertEqual(browser.transferNotice.message, others.isEmpty
                ? "“p.CR3” is in both folders. It was changed during the move, so Shrike did not delete it from “Card”."
                : "Moved 2 photos to “Photos”. 1 of them is in both folders, because it was changed during the move.")
            XCTAssertNil(browser.toastHost.content, "one message, not two that contradict")
            let listed = await waitUntil { self.listed(browser) == ["p.CR3"] }
            XCTAssertTrue(listed, "\(self.listed(browser))")
        }
        for folder in [dir!, target!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
        let jpeg = try write("p.jpg")[0], raw = try write("p.CR3")[0], next = try write("q.jpg")[0]
        let pair = ImageGroup(primary: jpeg, companions: [.init(url: raw, kind: .raw)])
        let viewer = ViewerWindow(groups: [pair, ImageGroup(primary: next)], startIndex: 0, services: services())
        defer { viewer.close() }
        viewer.fileOps = changing("p.CR3")
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.markDisplayedForTesting(0)
        viewer.transfer(.move, pair, to: target)
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, "“p.CR3” is in both folders. It was changed during the move, so Shrike did not delete it from “Card”.")
        let back = await waitUntil { viewer.groups.map(\.primary.lastPathComponent) == ["p.CR3", "q.jpg"] }
        XCTAssertTrue(back, "\(viewer.groups.map(\.primary.lastPathComponent))")
    }

    // MARK: No safety copy between two network disks

    private func moved(_ names: [String], _ errors: [FileOpsError?]) -> FileTransferCoordinator.Outcome {
        let camera = URL(fileURLWithPath: "/Volumes/A/Camera"), trips = URL(fileURLWithPath: "/Volumes/B/Trips")
        var items: [FileOpReceipt.Item] = [], failures: [FileOpFailure] = []
        for (name, error) in zip(names, errors) {
            let from = ImageGroup(primary: camera.appendingPathComponent(name)), to = ImageGroup(primary: trips.appendingPathComponent(name))
            var item = FileOpReceipt.Item(source: from, result: to, replaced: [])
            if let error {
                item.keptSources = [from.primary]
                if case .keptWithoutSafetyCopy(_, true) = error { item.isKeptForLackOfRoom = true }
                failures.append(.init(group: from, error: error))
            }
            items.append(item)
        }
        return .init(receipt: FileOpReceipt(kind: .move, destination: trips, items: items), skipped: [], failures: failures, error: nil,
                     cancelled: false, total: names.count)
    }

    /// The photo is in both folders because it could not be made safe: it stays
    /// in the list, and the reason is the real one.
    func testAPhotoKeptBecauseThereWasNoSafetyCopy() {
        let a = URL(fileURLWithPath: "/Volumes/A/Camera/a.jpg")
        for (noRoom, text, line) in [
            (true, "“a.jpg” is in both folders. There was not enough free space on the startup disk for a safety copy, so Shrike did not delete it from “Camera”.",
             "a.jpg: In both folders. There was not enough free space on the startup disk for a safety copy."),
            (false, "“a.jpg” is in both folders. Shrike could not make a safety copy, so it did not delete it from “Camera”.",
             "a.jpg: In both folders. Shrike could not make a safety copy."),
        ] {
            let error = FileOpsError.keptWithoutSafetyCopy([a], noRoom: noRoom), one = moved(["a.jpg"], [error])
            XCTAssertEqual(one.note(.move)?.text, text)
            XCTAssertEqual(one.note(.move)?.isError, false)
            XCTAssertEqual(one.note(.move)?.show, [a])
            XCTAssertTrue(one.gone.isEmpty, "it stays in the list")
            XCTAssertEqual(FileTransferCopy.failureList(.move, one.inBoth), line)
        }
    }

    /// Several photos, each reason in its own sentence and with its own count.
    func testSeveralKeptPhotos() {
        let a = URL(fileURLWithPath: "/Volumes/A/Camera/a.jpg")
        let room = FileOpsError.keptWithoutSafetyCopy([a], noRoom: true), copy = FileOpsError.keptWithoutSafetyCopy([a], noRoom: false)
        let outcome = moved(["a.jpg", "b.jpg", "c.jpg", "d.jpg", "e.jpg"], [room, room, copy, .changedDuringMove([a]), nil])
        XCTAssertEqual(outcome.gone.map { $0.source.primary.lastPathComponent }, ["e.jpg"])
        XCTAssertEqual(FileTransferCopy.partlyFailed(.move, done: 5, inBoth: outcome.inBoth, failed: 0, total: 5, folder: URL(fileURLWithPath: "/Volumes/B/Trips"),
                                                     reasons: [], cancelled: false),
                       "Moved 5 photos to “Trips”. 1 of them is in both folders, because it was changed during the move. "
                       + "2 of them are in both folders, because there was not enough free space on the startup disk for safety copies. "
                       + "1 of them is in both folders, because Shrike could not make a safety copy.")
    }

    /// Another app saves the photo in the moment the Undo takes it back. It is
    /// back, and that comes first; the changed one stays, and that is said.
    func testAnUndoThatHadToKeepAPhoto() async throws {
        for count in [1, 3] {
            for folder in [dir!, target!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
            let all = ["a.jpg", "b.jpg", "c.jpg"].prefix(count).map { $0 }
            for name in all { _ = try write(name) }
            let strikes = OSAllocatedUnfairLock(initialState: 0), there = target!
            let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                              copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                              removeFile: { try FileManager.default.removeItem(at: $0) },
                              checkpoint: { step, url in
                                  // Only on the way back, and not the last one that is taken back.
                                  guard step == .removeSource, url.deletingLastPathComponent().lastPathComponent == there.lastPathComponent,
                                        url.lastPathComponent != "a.jpg" || count == 1 else { return }
                                  strikes.withLock { $0 += 1 }
                                  try Data("changed meanwhile".utf8).write(to: url)
                              })
            let browser = try await browser(count, ops)
            defer { browser.close() }
            browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            XCTAssertEqual(names(in: target), all)
            if count == 3 { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path) }
            browser.window?.undoManager?.undo()
            await browser.waitForPendingFileWork()
            XCTAssertEqual(names(in: dir), all)
            XCTAssertEqual(browser.transferNotice.message, count == 1
                ? "“a.jpg” is back in “Card”, but it is also still in “Photos”. It was changed after the move."
                : "The photos are back in “Card”, but 2 of them are also still in “Photos”. They were changed after the move.")
            XCTAssertEqual(browser.transferNotice.kind, .info)
            XCTAssertEqual(browser.transferNotice.buttonTitles, ["Show in Finder", "Close"])
            XCTAssertNil(browser.toastHost.content)
            XCTAssertEqual(names(in: target), count == 1 ? ["a.jpg"] : ["b.jpg", "c.jpg"])
        }
    }

    /// The same in the viewer, as a toast.
    func testAnUndoThatHadToKeepAPhotoInTheViewer() async throws {
        let photo = try write("a.jpg")[0], there = target!
        let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                          removeFile: { try FileManager.default.removeItem(at: $0) },
                          checkpoint: { step, url in
                              if step == .removeSource, url.deletingLastPathComponent().lastPathComponent == there.lastPathComponent { try Data("changed meanwhile".utf8).write(to: url) }
                          })
        let viewer = ViewerWindow(groups: [ImageGroup(primary: photo)], startIndex: 0, services: services())
        defer { viewer.close() }
        viewer.fileOps = ops
        viewer.markDisplayedForTesting(0)
        viewer.transfer(.move, ImageGroup(primary: photo), to: there)
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(names(in: there), ["a.jpg"])
        viewer.undoManagerForTesting.undo()
        await viewer.waitForPendingFileWork()
        let toast = viewer.contentRootForTesting.toastHost.content
        XCTAssertEqual(toast?.message, "“a.jpg” is back in “Card”, but it is also still in “Photos”. It was changed after the move.")
        XCTAssertEqual(toast?.kind, .text)
        XCTAssertEqual(toast?.actionTitle, "Show in Finder")
        XCTAssertEqual(names(in: dir), ["a.jpg"])
    }

    /// One photo is kept, and another one is gone for good: the real error is not hidden.
    func testARealErrorOfTheSameUndoComesFirst() async throws {
        _ = try write("a.jpg", "b.jpg")
        let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                          removeFile: { try FileManager.default.removeItem(at: $0) },
                          checkpoint: { [target] step, url in
                              if step == .removeSource, url.deletingLastPathComponent().lastPathComponent == target!.lastPathComponent { try Data("changed meanwhile".utf8).write(to: url) }
                          })
        let browser = try await browser(2, ops)
        defer { browser.close() }
        browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
        await browser.waitForPendingFileWork()
        try FileManager.default.removeItem(at: target.appendingPathComponent("a.jpg"))   // b is taken back first, then a
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(names(in: dir), ["b.jpg"])
        XCTAssertEqual(browser.transferNotice.message, "“a.jpg” no longer exists, so Undo could not bring it back.")
        XCTAssertEqual(browser.transferNotice.kind, .error)
        XCTAssertTrue(browser.transferNotice.buttonTitles.contains("Show List…"), "and the rest is there")
    }

    /// The moved photo was deleted: its old one is back, or safe, and that is said. In both windows.
    func testAnUndoWhoseNewPhotoIsGone() async throws {
        let store = store!
        for (blocked, text) in [(false, "“a.jpg” no longer exists, so Undo could not bring it back. The old “a.jpg” is back in “Photos”."),
                                (true, "The old “a.jpg” is safe in Shrike's backups, but Undo could not put it back. “a.jpg” no longer exists, so Undo could not bring it back.")] {
            for inViewer in [false, true] {
                for folder in [dir!, target!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
                let photo = try write("a.jpg")[0], there = target.appendingPathComponent("a.jpg")
                try Data("old".utf8).write(to: there)
                let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) },
                                  copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                                  removeFile: { try FileManager.default.removeItem(at: $0) },
                                  checkpoint: { step, url in if blocked, step == .putBack { throw FileOpsError.diskFull(url) } })
                if inViewer {
                    let viewer = ViewerWindow(groups: [ImageGroup(primary: photo)], startIndex: 0, services: services())
                    defer { viewer.close() }
                    viewer.fileOps = ops
                    viewer.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
                    viewer.markDisplayedForTesting(0)
                    viewer.transfer(.move, ImageGroup(primary: photo), to: target)
                    await viewer.waitForPendingFileWork()
                    try FileManager.default.removeItem(at: there)
                    viewer.undoManagerForTesting.undo()
                    await viewer.waitForPendingFileWork()
                    XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, text)
                    XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.actionTitle, blocked ? "Kept Photos…" : nil)
                } else {
                    let browser = try await browser(1, ops)
                    defer { browser.close() }
                    browser.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
                    browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
                    await browser.waitForPendingFileWork()
                    try FileManager.default.removeItem(at: there)
                    browser.window?.undoManager?.undo()
                    await browser.waitForPendingFileWork()
                    // The band says the first of them, and offers the list for the rest.
                    XCTAssertEqual(browser.transferNotice.message, blocked ? "The old “a.jpg” is safe in Shrike's backups, but Undo could not put it back." : text)
                    XCTAssertEqual(browser.transferNotice.buttonTitles.contains("Show List…"), blocked)
                    XCTAssertEqual(browser.transferNotice.buttonTitles.contains("Kept Photos…"), blocked)
                }
                XCTAssertEqual(names(in: target), blocked ? [] : ["a.jpg"])
            }
        }
    }

    /// An Undo can wait half a minute for a slow share. Another photo goes to the Trash meanwhile.
    func testATrashDoesNotWaitForTheUndoOfOtherPhotos() async throws {
        for inViewer in [false, true] {
            for folder in [dir!, target!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
            let bin = root.appendingPathComponent("Bin \(inViewer)", isDirectory: true)
            try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
            let photos = try write("a.jpg", "b.jpg", "c.jpg")
            let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
                let to = bin.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: to)
                return to
            }, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false }, removeFile: { try FileManager.default.removeItem(at: $0) },
                              isOnNetwork: { _ in true }, arrivalDelay: .seconds(3))
            let browser = try await browser(3, ops)
            defer { browser.close() }
            let viewer = ViewerWindow(groups: photos.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
            defer { viewer.close() }
            viewer.fileOps = ops
            viewer.markDisplayedForTesting(0)
            if inViewer { viewer.transfer(.move, ImageGroup(primary: photos[0]), to: target) }
            else { browser.transfer(.move, browser.contentController.visibleItems.prefix(1).map(\.group), to: target) }
            await viewer.waitForPendingFileWork()
            await browser.waitForPendingFileWork()
            XCTAssertEqual(names(in: target), ["a.jpg"])
            try FileManager.default.removeItem(at: target.appendingPathComponent("a.jpg"))    // the Undo looks twice for it
            (inViewer ? viewer.undoManagerForTesting : browser.window?.undoManager)?.undo()
            for name in ["b.jpg", "c.jpg"] {        // two in a row, in their order
                if inViewer { viewer.trash(DisplayedItem(group: ImageGroup(primary: dir.appendingPathComponent(name)), listIndex: 0, generation: 0)) }
                else { browser.trash(browser.contentController.allItems.filter { $0.url.lastPathComponent == name }) }
            }
            let gone = await waitUntil { self.names(in: bin) == ["b.jpg", "c.jpg"] }
            XCTAssertTrue(gone, "in the viewer \(inViewer)")
            XCTAssertFalse(names(in: dir).contains("a.jpg"), "the Undo still waits")
            await viewer.waitForPendingFileWork()
            await browser.waitForPendingFileWork()
            XCTAssertEqual(names(in: dir), ["a.jpg"], "and it ends as always")
        }
    }

    /// What was held, what is missing and what could not be saved: nothing is left out.
    func testNoErrorOfAnUndoIsLeftOut() {
        let camera = URL(fileURLWithPath: "/Volumes/A/Camera"), trips = URL(fileURLWithPath: "/Volumes/B/Trips")
        func item(_ name: String) -> FileOpReceipt.Item {
            FileOpReceipt.Item(source: ImageGroup(primary: camera.appendingPathComponent(name)), result: ImageGroup(primary: trips.appendingPathComponent(name)), replaced: [])
        }
        func full(_ names: [String], _ errors: [FileOpsError], moved: [String] = [], added: [String] = [], notSaved: Int = 0) -> String? {
            var done = TransferPlaces.Undone()
            done.errors = errors
            done.moved = moved.map { FileMove(from: trips.appendingPathComponent($0), to: camera.appendingPathComponent($0)) }
            done.added = Set(added.map { trips.appendingPathComponent($0) })
            done.notSaved = notSaved
            return TransferPlaces.note(errors[0], FileOpReceipt(kind: .move, destination: trips, items: names.map(item)), done)?.full
        }
        func gone(_ name: String) -> FileOpsError { .notFound(trips.appendingPathComponent(name)) }
        func held(_ name: String, _ cause: FileOpsError) -> FileOpsError {
            var left = TransferLeftovers()
            left.inBackups = [trips.appendingPathComponent(name)]
            return .notUndone(left, cause: cause)
        }
        let full1 = FileOpsError.diskFull(trips)
        XCTAssertNil(full(["a.jpg"], [gone("a.jpg")]), "the short line is enough")
        XCTAssertEqual(full(["a.jpg", "b.jpg"], [gone("a.jpg"), gone("b.jpg")]), "2 photos no longer exist, so Undo could not bring them back.")
        XCTAssertEqual(full(["a.jpg", "b.jpg", "c.jpg"], [gone("a.jpg"), gone("b.jpg")], moved: ["c.jpg"], added: ["a.jpg", "b.jpg"]),
                       "2 photos no longer exist, so Undo could not bring them back. 2 old photos are back in “Trips”.")
        XCTAssertEqual(full(["a.jpg", "b.jpg"], [gone("a.jpg"), held("b.jpg", full1)], moved: ["b.jpg"]),
                       "The old “b.jpg” is safe in Shrike's backups, but Undo could not put it back. The disk is full. “a.jpg” no longer exists, so Undo could not bring it back.")
        XCTAssertEqual(full(["a.jpg", "b.jpg"], [held("a.jpg", full1), held("b.jpg", full1)]),
                       "2 old photos are safe in Shrike's backups, but Undo could not put them back. The disk is full.")
        XCTAssertEqual(full(["a.jpg", "b.jpg"], [gone("a.jpg"), .changedDuringMove([trips.appendingPathComponent("b.jpg")])], moved: ["b.jpg"]),
                       "“a.jpg” no longer exists, so Undo could not bring it back. 1 of the photos that are back is also still in “Trips”. It was changed after the move.")
        XCTAssertEqual(full(["a.jpg", "b.jpg", "c.jpg"], [full1], moved: ["b.jpg", "c.jpg"]), "Undo brought back 2 of 3 photos. The disk is full.")
        XCTAssertEqual(full(["a.jpg", "b.jpg"], [full1, .permissionDenied(trips)]), "Couldn't undo. The disk is full. You don't have permission.")
        let lost = full(["a.jpg", "b.jpg"], [gone("a.jpg"), gone("b.jpg")], notSaved: 2) ?? ""
        XCTAssertTrue(lost.hasPrefix("2 photos no longer exist, so Undo could not bring them back. ") && lost.count > 80, lost)
    }

    /// The other reasons need two network disks: the texts, from what the Undo reports.
    func testWhyAnUndoKeptPhotos() {
        let camera = URL(fileURLWithPath: "/Volumes/A/Camera"), trips = URL(fileURLWithPath: "/Volumes/B/Trips"), names = ["a.jpg", "b.jpg", "c.jpg"]
        func note(_ all: Int, _ errors: [FileOpsError]) -> TransferPlaces.Note? {
            let items = names.prefix(all).map { FileOpReceipt.Item(source: ImageGroup(primary: camera.appendingPathComponent($0)), result: ImageGroup(primary: trips.appendingPathComponent($0)), replaced: []) }
            var done = TransferPlaces.Undone()
            done.errors = errors
            return TransferPlaces.note(errors[0], FileOpReceipt(kind: .move, destination: trips, items: items), done)
        }
        func room(_ i: Int) -> FileOpsError { .keptWithoutSafetyCopy([trips.appendingPathComponent(names[i])], noRoom: true) }
        func copy(_ i: Int) -> FileOpsError { .keptWithoutSafetyCopy([trips.appendingPathComponent(names[i])], noRoom: false) }
        XCTAssertEqual(note(1, [room(0)])?.text, "“a.jpg” is back in “Camera”, but it is also still in “Trips”. There was not enough free space on the startup disk for a safety copy.")
        XCTAssertEqual(note(3, [copy(0), copy(1)])?.text, "The photos are back in “Camera”, but 2 of them are also still in “Trips”. Shrike could not make safety copies.")
        XCTAssertEqual(note(3, [copy(0), .changedDuringMove([trips.appendingPathComponent("b.jpg")])])?.text,
                       "The photos are back in “Camera”, but 2 of them are also still in “Trips”. 1 of them: it was changed after the move. 1 of them: Shrike could not make a safety copy.")
        XCTAssertEqual(note(1, [room(0)])?.isError, false)
        XCTAssertEqual(note(1, [room(0)])?.show, [trips.appendingPathComponent("a.jpg")])
    }

    /// Shrike's own other window may have changed the file: no text says who.
    func testNoTextBlamesAnotherApp() {
        let url = URL(fileURLWithPath: "/P/a.jpg")
        func changed(_ n: Int) -> [TransferMiss] { (0..<n).map { _ in TransferMiss(group: ImageGroup(primary: url), error: FileOpsError.changedDuringMove([url])) } }
        for text in [SaveCopy.saveFailed("a.jpg", error: ExportError.changedMeanwhile), RotateCopy.failed("a.jpg", error: LosslessRotateError.changedMeanwhile),
                     ErrorReason.line(FileOpsError.changedDuringMove([url])), FileTransferCopy.undoFailed(FileOpsError.changedDuringMove([url]), folder: url),
                     SaveCopy.undoFailed("a.jpg", error: ExportError.changedMeanwhile), TransferPlaces.inBothSentence(changed(1))!, TransferPlaces.inBothSentence(changed(2))!] {
            XCTAssertFalse(text.localizedCaseInsensitiveContains("another app"), text)
        }
        XCTAssertEqual(SaveCopy.saveFailed("a.jpg", error: ExportError.changedMeanwhile),
                       "Couldn't save “a.jpg”. The photo was changed while Shrike was saving it. Nothing was overwritten.")
    }

    // MARK: Every kind of leftover

    func testEveryLeftover() {
        let old = URL(fileURLWithPath: "/P/Trips/IMG_1.jpg"), raw = URL(fileURLWithPath: "/P/Trips/IMG_1.CR3")
        func left(_ change: (inout TransferLeftovers) -> Void) -> FileOpsError {
            var left = TransferLeftovers()
            change(&left)
            return .notUndone(left, cause: .diskFull(old))
        }
        let inBackups = left { $0.inBackups = [old, raw] }, inTrash = left { $0.inTrash = [old] }, none = left { $0.withoutCopy = [old] }
        let stuck = left { $0.notMovedBack = [FileMove(from: URL(fileURLWithPath: "/C/IMG_1.CR3"), to: raw)] }
        func text(_ action: TransferPlaces.Action, _ error: FileOpsError) -> String? { TransferPlaces.note(action, error, receipt: nil)?.text }
        XCTAssertEqual(text(.copy, inBackups), "The old “IMG_1.jpg” is safe in Shrike's backups. The new one was not copied: the disk is full.", "RAW and JPEG are one photo")
        XCTAssertEqual(text(.move, inTrash), "The old “IMG_1.jpg” is safe in the Trash. The new one was not moved: the disk is full.")
        XCTAssertEqual(text(.undo, inBackups), "The old “IMG_1.jpg” is safe in Shrike's backups, but Undo could not put it back. The disk is full.")
        XCTAssertEqual(text(.copy, none), "The old “IMG_1.jpg” could not be put back, and there is no copy of it.")
        XCTAssertEqual(text(.move, stuck), "“IMG_1.CR3” is safe, but it is now in “Trips” and could not be moved back.")
        XCTAssertEqual(TransferPlaces.note(.move, stuck, receipt: nil)?.show, [raw])
        XCTAssertNil(TransferPlaces.note(.copy, FileOpsError.diskFull(old), receipt: nil))
        let both = left { $0.inBoth = [FileMove(from: URL(fileURLWithPath: "/C/IMG_1.CR3"), to: raw)] }
        XCTAssertEqual(text(.move, both), "“IMG_1.CR3” is in both folders. The move stopped halfway: the disk is full.")
        XCTAssertEqual(text(.undo, both), "“IMG_1.CR3” is in both folders. Undo stopped halfway: the disk is full.")
        XCTAssertEqual(TransferPlaces.note(.move, both, receipt: nil)?.show, [raw])
        // In the Trash: the button shows the file there.
        let trashed = URL(fileURLWithPath: "/T/IMG_1.jpg")
        var receipt = FileOpReceipt(kind: .copy, destination: old.deletingLastPathComponent(), items: [])
        receipt.notPutBack = [ReplacedFile(original: old, trashed: trashed, backup: nil)]
        XCTAssertEqual(TransferPlaces.note(.copy, inTrash, receipt: receipt)?.show, [trashed])
        // No copy left is told first, whatever else there is.
        let mixed = left { $0.withoutCopy = [old]; $0.inBackups = [raw]; $0.notMovedBack = [FileMove(from: old, to: raw)] }
        let note = TransferPlaces.note(.copy, mixed, receipt: nil)
        XCTAssertTrue(note?.text.hasSuffix("there is no copy of it.") == true)
        XCTAssertEqual(note?.rest.count, 2)
        XCTAssertEqual(note?.offersKept, true)
        // Several photos.
        func miss(_ error: FileOpsError) -> TransferMiss { TransferMiss(group: ImageGroup(primary: URL(fileURLWithPath: "/Camera/IMG_1.jpg")), error: error) }
        let folder = old.deletingLastPathComponent()
        XCTAssertEqual(TransferPlaces.lead([miss(inBackups), miss(inBackups), miss(.diskFull(old))], folder: folder), "The old photos of 2 of them are safe in Shrike's backups.")
        XCTAssertEqual(TransferPlaces.lead([miss(inBackups), miss(none)], folder: folder), "The old photo of 1 of them could not be put back, and there is no copy.")
        XCTAssertNil(TransferPlaces.lead([miss(.diskFull(old))], folder: folder))
        XCTAssertEqual(FileTransferCopy.failureList(.copy, [miss(inBackups)]), "IMG_1.jpg: Not copied. The old photo is safe in Shrike's backups. The disk is full.")
        XCTAssertEqual(FileTransferCopy.failureList(.move, [miss(.changedDuringMove([old]))]), "IMG_1.jpg: In both folders. The newest version is in “Camera”.")
    }

    func testANarrowBandKeepsItsFirstAndLastButton() {
        let band = InlineNotice(fixedHeight: InlineNotice.fixedBandHeight)
        band.setFrameSize(NSSize(width: 900, height: 32))
        band.show("Text", kind: .error, buttons: [("Show List…", {}), ("Kept Photos…", {}), ("Undo", {}), ("Close", {})])
        func shown() -> [String] { band.arrangedSubviews.compactMap { $0 as? NSButton }.filter { !$0.isHidden }.map(\.title) }
        XCTAssertEqual(shown().count, 4)
        band.setFrameSize(NSSize(width: 500, height: 32))
        XCTAssertEqual(shown(), ["Show List…", "Close"])
        band.setFrameSize(NSSize(width: 700, height: 32))
        XCTAssertEqual(shown().count, 4)
    }

    // MARK: Reasons

    /// No raw error text, whatever went wrong while saving, turning or undoing.
    func testEveryReasonIsInPlainWords() {
        let raw = "Error Domain=NSCocoaErrorDomain Code=512 \"x\" UserInfo={NSFilePath=/private/tmp/x}"
        let url = URL(fileURLWithPath: "/Volumes/X/a.jpg")
        let errors: [any Error] = [
            ExportError.backupFailed(underlying: raw), ExportError.atomicReplaceFailed(underlying: raw), ExportError.ioFailure(underlying: raw),
            ExportError.diskFull, ExportError.changedMeanwhile, ExportError.sourceMissing,
            LosslessRotateError.backupFailed(underlying: raw), LosslessRotateError.atomicReplaceFailed(underlying: raw),
            LosslessRotateError.transformFailed(underlying: raw), LosslessRotateError.changedMeanwhile, LosslessRotateError.diskFull,
            BackupError.copyFailed(underlying: raw), BackupError.restoreFailed(underlying: raw), BackupError.insufficientSpace(volumeName: "Mac"),
            BackupError.backupMissing, FileOpsError.diskFull(url), FileOpsError.changedDuringMove([url]),
        ]
        for error in errors {
            for text in [SaveCopy.saveFailed("a.jpg", error: error), SaveCopy.undoFailed("a.jpg", error: error), SaveCopy.revertFailed("a.jpg", error: error),
                         RotateCopy.failed("a.jpg", error: error), ErrorReason.line(error)] {
                XCTAssertFalse(["Error Domain", "Code=", "/private", "underlying", "Failed("].contains(where: text.contains), "\(error): \(text)")
                XCTAssertTrue(text.hasSuffix(".") , text)
                XCTAssertFalse(text.contains(".."), text)
            }
        }
        XCTAssertEqual(SaveCopy.saveFailed("a.jpg", error: ExportError.changedMeanwhile),
                       "Couldn't save “a.jpg”. The photo was changed while Shrike was saving it. Nothing was overwritten.")
        XCTAssertEqual(SaveCopy.saveFailed("a.jpg", error: nil), "Couldn't save “a.jpg”.")
        XCTAssertEqual(RotateCopy.failed("a.jpg", error: LosslessRotateError.changedMeanwhile),
                       "Couldn't rotate “a.jpg”. The photo was changed while Shrike was rotating it. It was not rotated.")
        XCTAssertEqual(SaveCopy.undoFailed("a.jpg", error: BackupError.backupMissing), "Couldn't undo — the kept copy of “a.jpg” is gone.")
        XCTAssertFalse(SaveCopy.undoFailed("a.jpg", error: FileOpsError.diskFull(url)).contains("gone"))
        XCTAssertEqual(FileActionCopy.trashFailed(ImageGroup(primary: url), error: FileOpsError.diskFull(url)),
                       "Couldn't move “a.jpg” to the Trash — the disk is full.")
    }
}

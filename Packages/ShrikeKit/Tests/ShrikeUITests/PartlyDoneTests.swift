//
//  PartlyDoneTests.swift
//  ShrikeUITests
//
//  An action on several photos that worked for some of them: one message says
//  how many are done, and which one is not and why.
//

import XCTest
import AppKit
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class PartlyDoneTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var bin: URL!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("partly-\(UUID().uuidString)", isDirectory: true)
        ViewerWindow.orientationWriteDelay = .seconds(120)
    }
    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        for path in (try? FileManager.default.subpathsOfDirectory(atPath: root.path)) ?? [] {
            try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: root.appendingPathComponent(path).path)
        }
        try? FileManager.default.removeItem(at: root)
    }

    /// a, b, c and d.jpg; `stay` can't go to the Trash.
    private func browser(_ stay: [String: FileOpsError]) async throws -> BrowserWindowController {
        let each = root.appendingPathComponent(UUID().uuidString)
        dir = each.appendingPathComponent("Photos", isDirectory: true)
        bin = each.appendingPathComponent("Bin", isDirectory: true)
        for folder in [dir!, bin!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        for name in ["a", "b", "c", "d"] { _ = try SaveFlowTests.writeImage(dir.appendingPathComponent(name + ".jpg"), type: .jpeg) }
        for (name, error) in stay {     // a real lock
            if case .io = error { try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: dir.appendingPathComponent(name).path) }
        }
        var services = ShrikeServices.makeDefault()
        services.backupStore = BackupStore(root: each.appendingPathComponent("Backups"))
        let bin = bin!, browser = BrowserWindowController(services: services, initialFolder: dir)
        browser.fileOps = FileOps(metadata: nil, backups: services.backupStore, watchers: nil, trashItem: { url in
            if let error = stay[url.lastPathComponent] { throw error }
            let to = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        let deadline = Date().addingTimeInterval(8)
        while browser.contentController.visibleItems.count != 4, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        return browser
    }
    private func pick(_ browser: BrowserWindowController, _ count: Int) -> [BrowserItem] { Array(browser.contentController.visibleItems.sorted { $0.url.path < $1.url.path }.prefix(count)) }
    private func locked(_ name: String) -> FileOpsError { .permissionDenied(URL(fileURLWithPath: "/x/" + name)) }

    private func finderLock(_ name: String) -> FileOpsError { .io(URL(fileURLWithPath: "/x/" + name), reason: "“\(name)” is locked. Unlock it in the Finder first (File > Get Info).") }

    func testTrash() async throws {
        let cases: [(Int, [String: FileOpsError], String, ToastContent.Kind, String?)] = [
            (3, [:], "Moved 3 items to the Trash.", .text, "Undo"),
            (3, ["b.jpg": locked("b.jpg")], "Moved 2 items to the Trash. Couldn't move “b.jpg” to the Trash — you don't have permission.", .error, "Undo"),
            (3, ["a.jpg": locked("a.jpg"), "b.jpg": locked("b.jpg")], "Moved “c.jpg” to the Trash. Couldn't move “a.jpg” and “b.jpg” to the Trash — you don't have permission.", .error, "Undo"),
            (4, ["a.jpg": locked("a.jpg"), "b.jpg": .diskFull(URL(fileURLWithPath: "/x/b.jpg")), "c.jpg": locked("c.jpg")],
             "Moved “d.jpg” to the Trash. Couldn't move “a.jpg” and 2 more to the Trash. “a.jpg”: you don't have permission.", .error, "Undo"),
            (1, ["a.jpg": finderLock("a.jpg")], "Couldn't move “a.jpg” to the Trash — it is locked. Unlock it in the Finder first (File > Get Info).", .error, nil),
            (2, ["a.jpg": finderLock("a.jpg"), "b.jpg": finderLock("b.jpg")], "Couldn't move “a.jpg” and “b.jpg” to the Trash — they are locked. Unlock them in the Finder first (File > Get Info).", .error, nil),
            (4, ["a.jpg": finderLock("a.jpg"), "b.jpg": finderLock("b.jpg"), "c.jpg": finderLock("c.jpg")],
             "Moved “d.jpg” to the Trash. Couldn't move “a.jpg” and 2 more to the Trash — they are locked. Unlock them in the Finder first (File > Get Info).", .error, "Undo"),
            (2, ["a.jpg": finderLock("a.jpg"), "b.jpg": locked("b.jpg")], "Couldn't move “a.jpg” and “b.jpg” to the Trash. “a.jpg”: it is locked. Unlock it in the Finder first (File > Get Info).", .error, nil),
            (1, ["a.jpg": locked("a.jpg")], "Couldn't move “a.jpg” to the Trash — you don't have permission.", .error, nil)]
        for (count, stay, text, kind, action) in cases {
            let browser = try await browser(stay)
            defer { browser.close() }
            browser.trash(pick(browser, count))
            await browser.waitForPendingTrash()
            XCTAssertEqual(browser.toastHost.content?.message, text)
            XCTAssertEqual(browser.toastHost.content?.kind, kind)
            XCTAssertEqual(browser.toastHost.content?.actionTitle, action)
            browser.toastHost.dismiss()
            XCTAssertNil(browser.toastHost.content, "one message")
        }
    }

    /// Locked photos that stay at a Move: one reason for all of them, and each its own in the list.
    func testMoveOfLockedPhotos() async throws {
        for (count, locks, text) in [
            (4, ["a.jpg", "b.jpg"], "Moved 2 of 4 photos to “To”. 2 weren't moved. They are locked. Unlock them in the Finder first (File > Get Info)."),
            (2, ["a.jpg", "b.jpg"], "Couldn't move 2 of 2 photos to “To”. They are locked. Unlock them in the Finder first (File > Get Info)."),
            (3, ["b.jpg"], "Moved 2 of 3 photos to “To”. 1 wasn't moved. “b.jpg” is locked. Unlock it in the Finder first (File > Get Info).")] {
            let browser = try await browser(Dictionary(uniqueKeysWithValues: locks.map { ($0, finderLock($0)) }))
            defer { browser.close() }
            browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
            let to = dir.deletingLastPathComponent().appendingPathComponent("To", isDirectory: true)
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            browser.transfer(.move, pick(browser, count).map(\.group), to: to)
            await browser.waitForPendingFileWork()
            XCTAssertEqual(browser.transferNotice.message, text)
        }
        let misses = ["a.jpg", "b.jpg"].map { TransferMiss(group: ImageGroup(primary: URL(fileURLWithPath: "/x/" + $0)), error: finderLock($0)) }
        XCTAssertEqual(FileTransferCopy.failureList(.move, misses), ["a", "b"].map { "\($0).jpg: It is locked. Unlock it in the Finder first (File > Get Info)." }.joined(separator: "\n"))
        let pair = [TransferMiss(group: ImageGroup(primary: URL(fileURLWithPath: "/x/a.jpg")), error: finderLock("a.ORF"))]
        XCTAssertEqual(FileTransferCopy.failureList(.move, pair), "a.jpg: “a.ORF” is locked. Unlock it in the Finder first (File > Get Info).")
    }

    /// A disk without a Trash: deleted after the question, but for one.
    func testDeleteForGood() async throws {
        let none = FileOpsError.noTrash(volumeName: "NAS", url: URL(fileURLWithPath: "/x"))
        let browser = try await browser(["a.jpg": none, "b.jpg": none, "c.jpg": none])
        defer { browser.close() }
        browser.alertResponderForTesting = { _ in
            for name in ["a.jpg", "b.jpg"] { try? Data("another one".utf8).write(to: self.dir.appendingPathComponent(name)) }   // changed: they stay
            return 0
        }
        browser.trash(pick(browser, 3))
        await browser.waitForPendingTrash()
        let text = browser.toastHost.content?.message ?? ""
        XCTAssertTrue(text.hasPrefix("Couldn't delete “a.jpg” and “b.jpg” — "), text)
        browser.toastHost.dismiss()
        XCTAssertNil(browser.toastHost.content, "one message")
    }

    func testUndoOfTheTrash() async throws {
        for (gone, text) in [([], "Put back 3 photos."), (["b.jpg"], "Put back 2 photos. “b.jpg” is no longer in the Trash."),
                             (["a.jpg", "b.jpg"], "Put back “c.jpg”. 2 photos are no longer in the Trash.")] {
            let browser = try await browser([:])
            defer { browser.close() }
            browser.trash(pick(browser, 3))
            await browser.waitForPendingTrash()
            for name in gone { try FileManager.default.removeItem(at: bin.appendingPathComponent(name)) }
            browser.window?.undoManager?.undo()
            await browser.waitForPendingTrash()
            XCTAssertEqual(browser.toastHost.content?.message, text)
            XCTAssertEqual(browser.toastHost.content?.kind, gone.isEmpty ? .text : .error)
        }
    }

    /// Nothing comes back, because the folder is gone: the photos are still in the Trash, and that is not denied.
    func testUndoOfTheTrashWithoutItsFolder() async throws {
        for count in [1, 3] {
            let browser = try await browser([:])
            defer { browser.close() }
            browser.trash(pick(browser, count))
            await browser.waitForPendingTrash()
            try FileManager.default.removeItem(at: dir)
            browser.window?.undoManager?.undo()
            await browser.waitForPendingTrash()
            let text = browser.toastHost.content?.message ?? ""
            XCTAssertFalse(text.contains("no longer in the Trash"), text)
            XCTAssertTrue(text.hasPrefix("Couldn't put back “a.jpg”"), text)
        }
    }

    func testTags() async throws {
        var told: [String] = [], landed = false
        let edits = ["a.jpg", "b.jpg", "c.jpg"].map { FinderTagEdit(url: root.appendingPathComponent("nowhere/" + $0), change: .set([])) }
        TagEditSession.enqueue(edits, onError: { told.append($0) }, landed: { landed = true })
        let deadline = Date().addingTimeInterval(8)
        while !landed, Date() < deadline { try? await Task.sleep(for: .milliseconds(5)) }
        XCTAssertEqual(told, ["Couldn't change the tags of “a.jpg” and 2 more."])
    }

    func testRotateAndItsUndo() async throws {
        let browser = try await browser([:])
        defer { browser.close() }
        browser.contentController.selectAll()
        for name in ["b.jpg", "c.jpg"] { try FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        browser.perform(.rotateRight)
        await browser.waitForOrientationWrites()
        let text = browser.toastHost.content?.message ?? ""
        XCTAssertTrue(text.hasPrefix("2 of 4 photos weren't rotated. Couldn't rotate “b.jpg”."), text)
        try FileManager.default.removeItem(at: browser.services.backupStore!.root)      // nothing to go back to
        browser.toastHost.dismiss()
        browser.window?.undoManager?.undo()
        await browser.waitForOrientationWrites()
        let undo = browser.toastHost.content?.message ?? ""
        XCTAssertTrue(undo.hasPrefix("2 of 2 changes weren't undone. Couldn't undo"), undo)
    }
}

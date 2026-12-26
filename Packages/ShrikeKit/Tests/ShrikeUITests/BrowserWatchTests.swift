//
//  BrowserWatchTests.swift
//  ShrikeUITests
//
//  (Browser side): the listed folder is watched; a batch of
//  outside changes lists it again; the folder going away stops the
//  watcher. Temp folders only.
//

import XCTest
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO

@MainActor
final class BrowserWatchTests: XCTestCase {

    private var dir: URL!

    override func setUp() async throws {
        dir = TestScratch.directory
            .appendingPathComponent("shrike-watch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data([0xFF, 0xD8, 0xFF]).write(to: dir.appendingPathComponent("a.jpg"))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func waitUntil(_ timeout: TimeInterval = 3, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    func testListedFolderIsWatchedAndFolderGoneStopsTheWatcher() async throws {
        let browser = BrowserWindowController(services: ShrikeServices.makeDefault(), initialFolder: dir)
        defer { browser.close() }
        let watching = await waitUntil { browser.folderWatcher != nil }
        XCTAssertTrue(watching)
        XCTAssertEqual(GroupList.canonical(browser.folderWatcher!.folder), GroupList.canonical(dir))
        XCTAssertTrue(FolderWatcherRegistry.shared.registered.contains { $0 === browser.folderWatcher })

        // An unrelated folder's change is ignored.
        browser.handleFolderChange(FolderChange(folderEvent: .deleted), in: dir.deletingLastPathComponent())
        XCTAssertNotNil(browser.folderWatcher)

        browser.handleFolderChange(FolderChange(folderEvent: .deleted), in: dir)
        XCTAssertNil(browser.folderWatcher)
        XCTAssertFalse(FolderWatcherRegistry.shared.registered.contains { GroupList.canonical($0.folder) == GroupList.canonical(self.dir) })
    }

    // (the list side): an added file appears after a change batch.
    func testAddedFileIsListedAfterAChangeBatch() async throws {
        let browser = BrowserWindowController(services: ShrikeServices.makeDefault(), initialFolder: dir)
        defer { browser.close() }
        let loaded = await waitUntil { browser.contentController.visibleItems.count == 1 }
        XCTAssertTrue(loaded)
        let b = dir.appendingPathComponent("b.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: b)
        browser.handleFolderChange(FolderChange(added: [b]), in: dir)
        let listed = await waitUntil { browser.contentController.visibleItems.count == 2 }
        XCTAssertTrue(listed)
    }

    // A file that appears after the listing was read but before it is on
    // screen used to fall between the old watcher's stop and the new one's
    // start (a Browser count stayed short after a burst of copies). The
    // watcher now starts when the listing begins, so the folder is listed again.
    func testFileCreatedWhileTheFolderIsListedTriggersAnotherListing() async throws {
        let calls = OSAllocatedUnfairLock(initialState: 0)
        let folder = dir!
        let browser = BrowserWindowController(
            services: ShrikeServices.makeDefault(), initialFolder: nil,
            folderEnumerator: { url, _ in
                // Other folders (the window's default one) are not ours.
                guard GroupList.canonical(url) == GroupList.canonical(folder) else { return [] }
                let n = calls.withLock { c -> Int in c += 1; return c }
                if n == 1 {
                    // Read done; the file lands before the listing is painted.
                    try Data([0xFF, 0xD8, 0xFF]).write(to: folder.appendingPathComponent("late.jpg"))
                    try await Task.sleep(for: .milliseconds(1500))
                }
                return []
            })
        defer { browser.close() }
        browser.navigate(to: folder)
        let relisted = await waitUntil(6) { calls.withLock { $0 } >= 2 }
        XCTAssertTrue(relisted, "the late file's change must list the folder again (listings: \(calls.withLock { $0 }))")
    }

    // A re-list (outside change, or the watcher seeing our own tag write)
    // keeps the WHOLE selection, not only its first item. Before the fix
    // only `selectedItems.first` survived, which made
    // TagEditorTests.testBrowserInspectorChipsRemoveAndAdd flaky.
    func testReListKeepsAMultiSelection() async throws {
        let b = dir.appendingPathComponent("b.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: b)
        let browser = BrowserWindowController(services: ShrikeServices.makeDefault(), initialFolder: dir)
        defer { browser.close() }
        let loaded = await waitUntil { browser.contentController.visibleItems.count == 2 }
        XCTAssertTrue(loaded)
        browser.contentController.selectAll()
        XCTAssertEqual(browser.contentController.selectedItems.count, 2)
        let c = dir.appendingPathComponent("c.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: c)
        browser.handleFolderChange(FolderChange(added: [c], modified: [b]), in: dir)
        let listed = await waitUntil { browser.contentController.visibleItems.count == 3 }
        XCTAssertTrue(listed)
        XCTAssertEqual(Set(browser.contentController.selectedItems.map(\.url.lastPathComponent)),
                       ["a.jpg", "b.jpg"])
    }
}

// A rating / flag / tag write is reported as "modified" but changes neither
// size nor content date: such a file keeps its thumbnail.
@MainActor
final class BrowserContentChangeTests: XCTestCase {
    func testOnlyAChangedContentCountsAsModified() throws {
        let dir = TestScratch.directory
            .appendingPathComponent("shrike-contentchange-ui-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: url)
        let item = try BrowserItem.make(from: url)

        FileAttributes.setRating(3, at: url)
        XCTAssertEqual(BrowserWindowController.contentChanged([url], items: [item]), [],
                       "an attribute write keeps the thumbnail")

        try Data([0xFF, 0xD8, 0xFF, 0x00, 0x01]).write(to: url)
        XCTAssertEqual(BrowserWindowController.contentChanged([url], items: [item]), [url],
                       "a rewrite is a content change")

        let unlisted = dir.appendingPathComponent("new.jpg")
        XCTAssertEqual(BrowserWindowController.contentChanged([unlisted], items: [item]), [unlisted],
                       "an unlisted file counts as changed")
    }
}

// The same through the real listing: its dates must compare equal to a fresh read.
@MainActor
final class BrowserListedContentChangeTests: XCTestCase {
    func testListedItemKeepsItsStampThroughARatingWrite() async throws {
        let dir = TestScratch.directory
            .appendingPathComponent("shrike-contentchange-list-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("a.jpg")
        try Data([0xFF, 0xD8, 0xFF]).write(to: url)
        let browser = BrowserWindowController(services: ShrikeServices.makeDefault(), initialFolder: dir)
        defer { browser.close() }
        await browser.listingTask?.value
        XCTAssertEqual(browser.contentController.allItems.count, 1)

        FileAttributes.setRating(5, at: url)
        XCTAssertEqual(BrowserWindowController.contentChanged([url], items: browser.contentController.allItems), [])
        try Data([0xFF, 0xD8, 0xFF, 0x00, 0x01]).write(to: url)
        XCTAssertEqual(BrowserWindowController.contentChanged([url], items: browser.contentController.allItems), [url])
    }

    // MARK: Tags

    /// Every way the field takes the focus selects all of its tags, and the next typed
    /// one replaced them. No window is shown.
    func testATypedTagIsAddedToTheOthersHoweverTheFieldGotTheFocus() async throws {
        let dir = TestScratch.directory.appendingPathComponent("tags-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recent = TagEditSession.recentTags
        defer { TagEditSession.recentTags = recent }
        for way in ["open", "late", "tab", "select", "color"] {
            let urls = try ["a", "b"].map { name -> URL in
                let url = dir.appendingPathComponent("tags-\(way)-\(name).jpg")
                try Data([0xFF, 0xD8, 0xFF]).write(to: url)
                return url
            }
            let old = ["one", "two"]
            let session = TagEditSession(groups: urls.map { ImageGroup(primary: $0) }, undoManager: UndoManager(), onChange: { _ in }, onError: { _ in },
                                         read: { urls in Dictionary(uniqueKeysWithValues: urls.map { ($0, old) }) })
            let controller = TagsPopoverController(session: session), field = controller.tokenField
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 160), styleMask: [.titled], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            func load() async { while !session.isLoaded { await Task.yield() } }
            if way != "late" { await load() }
            window.contentView = controller.view
            if way == "late" { await load() }
            switch way {
            case "tab":
                window.makeFirstResponder(controller.toggles.last)
                window.recalculateKeyViewLoop()
                window.makeFirstResponder(field)
            case "select": field.selectText(field)
            case "color":
                window.makeFirstResponder(field)
                controller.toggles[0].performClick(field)
            default: window.makeFirstResponder(field)
            }
            let editor = try XCTUnwrap(field.currentEditor() as? NSTextView, way)
            editor.insertText("three", replacementRange: NSRange(location: NSNotFound, length: 0))
            editor.insertText(",", replacementRange: NSRange(location: NSNotFound, length: 0))
            let end = Date().addingTimeInterval(5)
            while !session.commonTags.contains("three"), Date() < end { try await Task.sleep(for: .milliseconds(5)) }
            controller.applyRemovals()   // the field asks for it a moment after each change
            XCTAssertEqual(session.commonTags, way == "color" ? old + [controller.toggles[0].tag0.name, "three"] : old + ["three"], way)
        }
    }
}

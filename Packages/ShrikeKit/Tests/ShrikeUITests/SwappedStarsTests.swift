//
//  SwappedStarsTests.swift
//  ShrikeUITests
//
//  An Undo or Redo of a save, a Replace or a Revert puts another picture at a
//  name, and that picture has its own stars and flag. Every window that lists
//  it shows the ones the store has now. No window is shown.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class SwappedStarsTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var store: BackupStore!
    private var services: ShrikeServices!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("stars-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Card", isDirectory: true)
        target = root.appendingPathComponent("Photos", isDirectory: true)
        for folder in [dir!, target!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        services = ShrikeServices.makeDefault()
        services.backupStore = store
        CompareWindow.presentsWindows = false
    }

    override func tearDown() async throws {
        CompareWindow.current?.close()
        CompareWindow.presentsWindows = true
        try? FileManager.default.removeItem(at: root)
    }

    private func photo(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? dir).appendingPathComponent(name)
        _ = try SaveFlowTests.writeImage(url, type: .jpeg)
        return url
    }

    private func waitUntil(_ timeout: TimeInterval = 8, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func browser(_ folder: URL, _ count: Int) async -> BrowserWindowController {
        let browser = BrowserWindowController(services: services, initialFolder: folder)
        let loaded = await waitUntil { browser.contentController.visibleItems.count == count }
        XCTAssertTrue(loaded)
        return browser
    }

    /// The viewer undoes a save; the viewer itself, a Browser it is not paired
    /// with and Compare all show the stars of the picture that came back.
    func testEveryWindowReadsTheStarsAgainAfterAnUndoOfASave() async throws {
        let url = try photo("a.jpg"), other = try photo("b.jpg")
        let record = try await store.backup(url, reason: .save)
        let viewer = ViewerWindow(groups: [url, other].map { ImageGroup(primary: $0) }, startIndex: 0, services: services)
        defer { viewer.close() }
        viewer.markDisplayedForTesting(0)
        let browser = await browser(dir, 2)
        defer { browser.close() }
        let compare = CompareWindow.open(CompareRequest(list: [url, other].map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                         services: services, origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        let shown = await waitUntil { compare.panes.allSatisfy { $0.info != nil } }
        XCTAssertTrue(shown)
        viewer.registerVersionUndo(url: url, step: FileVersionStep(record: record), actionName: "Save", undoToast: nil, redoToast: nil)

        for (rating, flagged) in [(4, true), (2, false)] {   // Undo, then Redo
            try await services.metadataStore.setRating(rating, for: url)
            try await services.metadataStore.setFlag(flagged, for: url)
            if rating == 4 { viewer.performUndo() } else { viewer.undoManagerForTesting.redo() }
            await viewer.waitForFileVersionSwap()
            let inViewer = await waitUntil { viewer.cullingRecords[url]?.rating == rating && viewer.cullingRecords[url]?.flagged == flagged }
            XCTAssertTrue(inViewer, "viewer: \(String(describing: viewer.cullingRecords[url]))")
            let inBrowser = await waitUntil {
                browser.contentController.allItems.first { $0.url.lastPathComponent == "a.jpg" }.map { $0.rating == rating && $0.isFlagged == flagged } ?? false
            }
            XCTAssertTrue(inBrowser, "Browser")
            let inCompare = await waitUntil { compare.panes[0].record.rating == rating && compare.panes[0].record.flagged == flagged }
            XCTAssertTrue(inCompare, "Compare: \(compare.panes[0].record)")
        }
        XCTAssertEqual(viewer.cullingRecords[other]?.rating ?? 0, 0)
    }

    /// Copy with Replace and its Undo, seen by a window on the other folder.
    func testAWindowOnTheOtherFolderReadsTheStarsAfterReplaceAndUndo() async throws {
        let new = try photo("x.jpg"), old = try photo("x.jpg", in: target)
        try await services.metadataStore.setRating(5, for: old)
        let watching = ViewerWindow(groups: [ImageGroup(primary: old)], startIndex: 0, services: services)
        defer { watching.close() }
        watching.markDisplayedForTesting(0)
        watching.loadCullingRecords()
        let before = await waitUntil { watching.cullingRecords[old]?.rating == 5 }
        XCTAssertTrue(before)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        let copying = await browser(dir, 1)
        defer { copying.close() }
        copying.fileOps = FileOps(metadata: services.metadataStore, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        copying.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        copying.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
        copying.transfer(.copy, [ImageGroup(primary: new)], to: target)
        await copying.waitForPendingFileWork()
        let replaced = await waitUntil { (watching.cullingRecords[old]?.rating ?? 0) == 0 }
        XCTAssertTrue(replaced, "the new photo has no stars")
        copying.window?.undoManager?.undo()
        await copying.waitForPendingFileWork()
        let back = await waitUntil { watching.cullingRecords[old]?.rating == 5 }
        XCTAssertTrue(back, "the old photo has its stars again")
    }

    /// The comparison of a huge listing runs off the main thread.
    func testSwappedPhotosAreFoundInAHugeListing() async {
        let listed = (0..<50_000).map {
            BrowserItem(url: URL(fileURLWithPath: "/Volumes/Card/DCIM/100CANON/IMG_\($0).jpg"), displayName: "x", fileSize: 1, modificationDate: .distantPast, utType: .jpeg)
        }
        let swapped = [URL(fileURLWithPath: "/Volumes/Card/DCIM/x/../100CANON/IMG_49999.jpg"), URL(fileURLWithPath: "/Volumes/Card/other.jpg")]
        let found = await SwappedPhotos.matches(swapped, in: listed)
        XCTAssertEqual(found, [listed[49_999].url])
    }

    // MARK: Delete immediately

    /// Another photo arrives at the name while the question is open: it stays.
    func testDeleteOnlyDeletesThePhotoTheQuestionWasAbout() async throws {
        for window in ["viewer", "browser", "compare"] {
            let url = try photo("a.jpg"), other = try photo("b.jpg")
            let ops = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) })
            let swap: (String) -> Int? = { _ in
                try? FileManager.default.removeItem(at: url)
                try? Data("another photo".utf8).write(to: url)
                return 0
            }
            switch window {
            case "viewer":
                let viewer = ViewerWindow(groups: [url, other].map { ImageGroup(primary: $0) }, startIndex: 0, services: services)
                defer { viewer.close() }
                viewer.fileOps = ops
                viewer.markDisplayedForTesting(0)
                viewer.alertResponderForTesting = swap
                viewer.dispatch(.deleteToTrash)
                await viewer.waitForPendingTrash()
                XCTAssertEqual(viewer.groups.count, 2, "it is listed again")
                XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.kind, .error)
            case "browser":
                let browser = await browser(dir, 2)
                defer { browser.close() }
                browser.fileOps = ops
                browser.alertResponderForTesting = swap
                browser.trash(browser.contentController.visibleItems.filter { $0.url.lastPathComponent == "a.jpg" })
                await browser.waitForPendingTrash()
                XCTAssertEqual(browser.contentController.allItems.count, 2)
            default:
                let compare = CompareWindow.open(CompareRequest(list: [url, other].map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                                 services: services, origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
                compare.fileOps = ops
                let deadline = Date().addingTimeInterval(8)
                while compare.panes[0].loadedURL == nil, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
                compare.alertResponderForTesting = swap
                compare.trashFocused()
                await compare.waitForPendingTrash()
            }
            XCTAssertEqual((try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) }, "another photo", window)
        }
    }
}

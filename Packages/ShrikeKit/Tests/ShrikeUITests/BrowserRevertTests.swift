//
//  BrowserRevertTests.swift
//  ShrikeUITests
//
//  In the Browser: File ▸ Revert to Original… acts on the
//  selection when it is one edited item (the Revert alert → original bytes →
//  toast with Undo; ⌘Z puts the edit back). Disabled for no selection,
//  an unedited item, or several items. Temp folders and a temp
//  `BackupStore` only.
//

import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeUI

@MainActor
final class BrowserRevertTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var store: BackupStore!

    override func setUp() async throws {
        root = TestScratch.directory
            .appendingPathComponent("shrike-browser-revert-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: root)
    }

    @discardableResult
    private func writeJPEG(_ url: URL, red: CGFloat) throws -> Data {
        let cs = CGColorSpace(name: CGColorSpace.sRGB)!
        let ctx = CGContext(data: nil, width: 32, height: 24, bitsPerComponent: 8, bytesPerRow: 0,
                            space: cs, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: red, green: 0.5, blue: 0.7, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: 32, height: 24))
        let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return try Data(contentsOf: url)
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// a.jpg edited once by Shrike (original kept); b.jpg never edited.
    private func makeBrowser() async throws -> (BrowserWindowController, original: Data, edited: Data) {
        let a = dir.appendingPathComponent("a.jpg")
        let original = try writeJPEG(a, red: 0.1)
        _ = try await store.backup(a, reason: .save)
        let edited = try writeJPEG(a, red: 0.9)
        try writeJPEG(dir.appendingPathComponent("b.jpg"), red: 0.4)
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        let browser = BrowserWindowController(services: services, initialFolder: dir)
        let loaded = await waitUntil {
            browser.contentController.visibleItems.count == 2
                && browser.contentController.visibleItems.contains { $0.edited }
        }
        XCTAssertTrue(loaded)
        return (browser, original, edited)
    }

    func testEnabledOnlyForOneEditedItem() async throws {
        let (browser, _, _) = try await makeBrowser()
        defer { browser.close() }
        let a = dir.appendingPathComponent("a.jpg"), b = dir.appendingPathComponent("b.jpg")
        // The first photo (a.jpg, edited) is selected on open.
        XCTAssertTrue(browser.canPerform(.revertToOriginal), "the first photo is selected on open")
        browser.contentController.deselectAll()
        XCTAssertFalse(browser.canPerform(.revertToOriginal), "nothing selected")
        XCTAssertTrue(browser.contentController.select(urls: [b]))
        XCTAssertFalse(browser.canPerform(.revertToOriginal), "not edited")
        XCTAssertTrue(browser.contentController.select(urls: [a, b]))
        XCTAssertFalse(browser.canPerform(.revertToOriginal), "two items")
        XCTAssertTrue(browser.contentController.select(urls: [a]))
        XCTAssertTrue(browser.canPerform(.revertToOriginal))
    }

    func testRevertAsksThenRestoresTheOriginalAndUndoes() async throws {
        let (browser, original, edited) = try await makeBrowser()
        defer { browser.close() }
        let a = dir.appendingPathComponent("a.jpg")
        var asked: [String] = []
        browser.alertResponderForTesting = { title in asked.append(title); return 1 }
        XCTAssertTrue(browser.contentController.select(urls: [a]))

        browser.perform(.revertToOriginal)
        await browser.revertTask?.value

        XCTAssertEqual(asked, ["Revert “a.jpg” to the original?"])
        XCTAssertEqual(try Data(contentsOf: a), original)
        XCTAssertEqual(browser.toastHost.content?.message, "Reverted “a.jpg” to the original.")
        XCTAssertEqual(browser.toastHost.content?.actionTitle, "Undo")

        let undo = try XCTUnwrap(browser.window?.undoManager)
        XCTAssertEqual(undo.undoActionName, "Revert to Original")
        undo.undo()
        await browser.waitForOrientationWrites()
        XCTAssertEqual(try Data(contentsOf: a), edited, "⌘Z puts the edited version back")
    }

    // MARK: A notice's Undo undoes only its own action

    private func copyA(_ browser: BrowserWindowController, to folder: URL) async throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let trash = root.appendingPathComponent("Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        browser.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { url in
            let target = trash.appendingPathComponent(UUID().uuidString + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: target)
            return target
        })
        browser.transfer(.copy, [ImageGroup(primary: dir.appendingPathComponent("a.jpg"))], to: folder)
        await browser.trashChain?.value
        let copy = folder.appendingPathComponent("a.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(browser.transferNotice.buttonTitles, ["Undo"])
        return copy
    }

    private func pressNoticeUndo(_ browser: BrowserWindowController) throws {
        let button = try XCTUnwrap(browser.transferNotice.arrangedSubviews.compactMap { $0 as? NSButton }.first)
        if button.isEnabled { button.performClick(nil) }
    }

    func testCopyNoticeUndoIsDisabledAfterALaterRotateAndDoesNotUndoIt() async throws {
        let (browser, _, _) = try await makeBrowser()
        defer { browser.close() }
        let b = dir.appendingPathComponent("b.jpg")
        let copy = try await copyA(browser, to: root.appendingPathComponent("Dest", isDirectory: true))
        XCTAssertEqual(browser.transferNotice.buttonsEnabled, [true], "positive control")
        let beforeRotate = try Data(contentsOf: b)
        XCTAssertTrue(browser.contentController.select(urls: [b]))
        browser.perform(.rotateRight)
        browser.flushPendingOrientation()
        await browser.waitForOrientationWrites()
        let rotated = try Data(contentsOf: b)
        XCTAssertNotEqual(rotated, beforeRotate, "B was rotated")
        XCTAssertEqual(browser.transferNotice.buttonsEnabled, [false], "A's Undo can no longer be pressed")
        try pressNoticeUndo(browser)
        await browser.waitForOrientationWrites()
        XCTAssertEqual(try Data(contentsOf: b), rotated, "B is not undone")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path), "A stays (Edit ▸ Undo undoes it later)")
    }

    func testCopyNoticeUndoUndoesTheCopyWhenNothingCameAfter() async throws {
        let (browser, _, _) = try await makeBrowser()
        defer { browser.close() }
        let copy = try await copyA(browser, to: root.appendingPathComponent("Dest", isDirectory: true))
        XCTAssertEqual(browser.transferNotice.buttonsEnabled, [true])
        try pressNoticeUndo(browser)
        await browser.trashChain?.value
        let gone = await waitUntil { !FileManager.default.fileExists(atPath: copy.path) }
        XCTAssertTrue(gone, "the copy is undone")
    }

    /// An Undo toast goes away as soon as its action is no longer the one Undo would undo.
    func testRevertToastIsDismissedWhenALaterChangeComes() async throws {
        let (browser, _, _) = try await makeBrowser()
        defer { browser.close() }
        let a = dir.appendingPathComponent("a.jpg"), b = dir.appendingPathComponent("b.jpg")
        browser.alertResponderForTesting = { _ in 1 }
        XCTAssertTrue(browser.contentController.select(urls: [a]))
        browser.perform(.revertToOriginal)
        await browser.revertTask?.value
        XCTAssertEqual(browser.toastHost.content?.actionTitle, "Undo", "positive control")
        XCTAssertTrue(browser.contentController.select(urls: [b]))
        browser.perform(.rotateRight)
        browser.flushPendingOrientation()
        await browser.waitForOrientationWrites()
        XCTAssertNotEqual(browser.toastHost.content?.message, "Reverted “a.jpg” to the original.",
                          "the stale Undo toast is gone")
    }

    func testCancelLeavesTheFile() async throws {
        let (browser, _, edited) = try await makeBrowser()
        defer { browser.close() }
        let a = dir.appendingPathComponent("a.jpg")
        browser.alertResponderForTesting = { _ in 0 }
        XCTAssertTrue(browser.contentController.select(urls: [a]))
        browser.perform(.revertToOriginal)
        await browser.revertTask?.value
        XCTAssertEqual(try Data(contentsOf: a), edited)
    }
}

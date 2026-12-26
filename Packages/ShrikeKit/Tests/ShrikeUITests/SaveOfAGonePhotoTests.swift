//
//  SaveOfAGonePhotoTests.swift
//  ShrikeUITests
//
//  Another window moves or trashes a photo while it is edited here. Save says
//  that the photo is gone and keeps the edits: no question about a "changed"
//  file, no Save panel for a copy that could not be made. Every save ends. No
//  window is shown, and no dialog: every question has an answer here.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class SaveOfAGonePhotoTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var store: BackupStore!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("save-gone-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        target = root.appendingPathComponent("Selects", isDirectory: true)
        for folder in [dir!, target!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
    }

    override func tearDown() async throws { try? FileManager.default.removeItem(at: root) }

    private var asked: [String] = []

    /// A viewer in edit mode with one turn made.
    private func editing(_ name: String, width: Int = 400) async throws -> (viewer: ViewerWindow, url: URL) {
        let url = dir.appendingPathComponent(name), image = SaveFlowTests.image(width: width, height: width * 3 / 4)
        let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
        viewer.alertResponderForTesting = { [unowned self] in self.asked.append($0); return 0 }
        viewer.savePanelResponderForTesting = { [unowned self] _, _ in self.asked.append("Save panel"); return nil }
        try await until { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == url }
        viewer.contentRootForTesting.enterEditMode(image: image, url: url, landOn: .rotate)
        viewer.contentRootForTesting.editModeController.appendSnapped90(quarters: 1)
        let recipe = try XCTUnwrap(viewer.contentRootForTesting.editModeController.recipe)
        let deadline = Date().addingTimeInterval(6)
        while await recipe.operations.isEmpty, Date() < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return (viewer, url)
    }

    private func until(_ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(8)
        while !condition() {
            if Date() > deadline { return XCTFail("waited too long") }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    private func end(_ viewer: ViewerWindow) {
        if viewer.contentRootForTesting.editModeController.isActive { viewer.contentRootForTesting.editModeController.finalizeExit() }
        viewer.close()
    }

    func testAPhotoThatIsGoneIsNotAQuestion() async throws {
        for asPanel in [false, true] {
            let (viewer, url) = try await editing("a.jpg")
            defer { end(viewer) }
            try FileManager.default.moveItem(at: url, to: target.appendingPathComponent(asPanel ? "1.jpg" : "0.jpg"))
            let saved = await viewer.saveEditedFile(asPanel: asPanel)
            XCTAssertFalse(saved)
            XCTAssertEqual(asked, [])
            XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, SaveCopy.photoGone("a.jpg", from: "Photos"))
            XCTAssertTrue(viewer.contentRootForTesting.editModeController.isActive, "the edits stay open")
        }
    }

    /// A disk took the photo out of its folder, and Shrike has a copy: that is said, not only that it is gone.
    func testWhereThePhotoIsComesBeforeThatItIsGone() async throws {
        let text = "The disk took the photo out of its folder. It is safe in Shrike's backups: put it back with Kept Photos."
        for asPanel in [false, true] {
            let (viewer, url) = try await editing("d.jpg")
            defer { end(viewer) }
            let to = target.appendingPathComponent("d-\(asPanel).jpg"), copy = dir.appendingPathComponent("copy.jpg")
            viewer.savePanelResponderForTesting = { _, _ in copy }
            viewer.exportCheckpointForTesting = {
                guard $0 == .beforeCommit else { return }
                try FileManager.default.moveItem(at: url, to: to)
                throw FileOpsError.io(url, reason: text)
            }
            let saved = await viewer.saveEditedFile(asPanel: asPanel)
            XCTAssertFalse(saved)
            XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, "Couldn't save “\(asPanel ? "copy" : "d").jpg”. " + text)
        }
    }

    /// It leaves while the save is at work: at any of its steps.
    func testAPhotoThatLeavesDuringTheSave() async throws {
        for step in [ImageExporter.Checkpoint.decoded, .encoded, .beforeCommit] {
            let (viewer, url) = try await editing("b.jpg")
            defer { end(viewer) }
            let to = target.appendingPathComponent("b-\(step).jpg")
            viewer.exportCheckpointForTesting = { if $0 == step { try FileManager.default.moveItem(at: url, to: to) } }
            let saved = await viewer.saveEditedFile(asPanel: false)
            XCTAssertFalse(saved)
            XCTAssertEqual(asked, [], "\(step)")
            XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, SaveCopy.photoGone("b.jpg", from: "Photos"), "\(step)")
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path), "\(step): nothing appears at the old place")
            XCTAssertTrue(viewer.contentRootForTesting.editModeController.isActive)
        }
    }

    /// The short form of a test that did not end: saves against a turn, a Move
    /// and a Trash from another window, at different moments.
    func testSavesAgainstAnotherWindowAllEnd() async throws {
        for (index, kind) in ["move", "trash", "rotate", "move", "trash", "rotate", "move", "trash", "none"].enumerated() {
            let (viewer, url) = try await editing("\(kind)\(index).jpg", width: 2400)
            defer { end(viewer) }
            var services = ShrikeServices.makeDefault()
            services.backupStore = store
            let other = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
            defer { other.close() }
            let trash = root!
            other.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
                let to = trash.appendingPathComponent(url.lastPathComponent)
                try FileManager.default.moveItem(at: url, to: to)
                return to
            })
            other.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
            other.alertResponderForTesting = { [unowned self] in self.asked.append("other: " + $0); return 0 }
            other.savePanelResponderForTesting = { [unowned self] _, _ in self.asked.append("other: Save panel"); return nil }
            other.markDisplayedForTesting(0)
            other.imageViewForTesting.image = SaveFlowTests.image()
            asked = []
            let ended = expectation(description: "\(kind) \(index)")
            let save = Task { @MainActor in
                let saved = await viewer.saveEditedFile(asPanel: false)
                ended.fulfill()
                return saved
            }
            try await Task.sleep(for: .milliseconds(index * 9))   // on purpose: another moment each time
            switch kind {
            case "move": other.transfer(.move, ImageGroup(primary: url), to: target)
            case "trash": other.dispatch(.deleteToTrash)
            case "rotate": other.dispatch(.rotateRight); other.flushPendingOrientation()
            default: break
            }
            await fulfillment(of: [ended], timeout: 20)
            let saved = await save.value
            await other.waitForPendingFileWork()
            await other.waitForOrientationWrites()
            if kind == "move" || kind == "trash" { XCTAssertEqual(asked, [], "\(kind) \(index)") }
            if kind == "none" { XCTAssertTrue(saved) }
            XCTAssertEqual(OrientationWrites.countForTesting, 0)
            let copies = [dir!, target!, root!].filter { FileManager.default.fileExists(atPath: $0.appendingPathComponent(url.lastPathComponent).path) }
            XCTAssertEqual(copies.count, 1, "\(kind) \(index): the photo exists once")
        }
    }

    /// While a question is open nothing else in the app waits for the gate.
    func testNoQuestionIsAskedWhileTheGateIsHeld() async throws {
        let url = dir.appendingPathComponent("q.jpg")
        for folder in [dir!, target!] { _ = try SaveFlowTests.writeImage(folder.appendingPathComponent("q.jpg"), type: .jpeg) }
        let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: ShrikeServices.makeDefault())
        defer { viewer.close() }
        viewer.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) })
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.markDisplayedForTesting(0)
        var states: [String] = []
        viewer.transfers.conflictResponder = { _ in states.append("clash \(FileWorkStatus.current == nil)"); return ConflictAnswer(.skip) }
        viewer.alertResponderForTesting = { _ in states.append("delete \(FileWorkStatus.current == nil) line \(OrientationWrites.countForTesting)"); return 1 }
        viewer.transfer(.move, ImageGroup(primary: url), to: target)
        await viewer.waitForPendingFileWork()
        viewer.markDisplayedForTesting(0)
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(states, ["clash true", "delete true line 0"])
    }
}

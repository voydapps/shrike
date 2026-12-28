//
//  HeldGateTests.swift
//  ShrikeUITests
//
//  One gate lets one file operation of the app through at a time, so a disk
//  that hangs holds up all of them. The windows must stay alive meanwhile,
//  say what they wait for, and go on when it ends. No window is shown.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class HeldGateTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var trash: URL!
    private var store: BackupStore!
    private var holder: Task<Void, Never>?
    private let release = OrientationWrites.Gate()

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("held-gate-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        SlowWork.firstWord = .milliseconds(80)
        SlowWork.reason = .milliseconds(250)
        SlowWork.standstill = 0.1
    }

    override func tearDown() async throws {
        release.open()   // the gate is one for the whole process
        await holder?.value
        SlowWork.firstWord = .seconds(3)
        SlowWork.reason = .seconds(10)
        SlowWork.standstill = 8
        try? FileManager.default.removeItem(at: root)
    }

    /// Another operation holds the gate, as one on a hanging disk would.
    private func holdGate() async {
        let held = OrientationWrites.Gate(), release = self.release
        holder = Task.detached {
            await FileWorkGate.shared.enter(.backups)
            await held.open()
            await release.wait()
            FileWorkGate.shared.leave()
        }
        await held.wait()
    }

    private func photo(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        _ = try SaveFlowTests.writeImage(url, type: .jpeg)
        return url
    }

    private func viewer(_ url: URL) -> ViewerWindow {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
        let trash = trash!
        viewer.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        viewer.markDisplayedForTesting(0)
        viewer.imageViewForTesting.image = SaveFlowTests.image()
        return viewer
    }

    private func waitUntil(_ timeout: TimeInterval = TestWait.limit, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// Every kind of work: the window answers, says what it does and why it
    /// takes long, and it all ends when the disk does.
    func testWorkBehindAHangingDiskSaysSoAndEnds() async throws {
        let saved = try photo("v.jpg")
        let record = try await store.backup(saved, reason: .save)
        let work: [(String, String, @MainActor (ViewerWindow) -> Void, @MainActor (ViewerWindow) async -> Void)] = [
            ("t.jpg", "Moving “t.jpg” to the Trash…", { $0.dispatch(.deleteToTrash) }, { await $0.waitForPendingFileWork() }),
            ("n.jpg", "Renaming “n.jpg”…", { $0.rename(ImageGroup(primary: self.dir.appendingPathComponent("n.jpg")), to: "new", registerUndo: true) },
             { await $0.waitForPendingFileWork() }),
            ("r.jpg", "Rotating “r.jpg”…", { $0.dispatch(.rotateRight); $0.flushPendingOrientation() }, { await $0.waitForOrientationWrites() }),
            ("v.jpg", "Undoing the change to “v.jpg”…", {
                $0.registerVersionUndo(url: saved, step: FileVersionStep(record: record), actionName: "Save", undoToast: nil, redoToast: nil)
                $0.performUndo()
            }, { await $0.waitForFileVersionSwap() }),
        ]
        var viewers: [ViewerWindow] = []
        for (name, _, _, _) in work { viewers.append(viewer(name == "v.jpg" ? saved : try photo(name))) }
        defer { viewers.forEach { $0.close() } }
        await holdGate()
        // The main thread turns all the time. Its longest pause is counted in ticks of another
        // thread, so that a slow machine makes both slow.
        let elsewhere = OSAllocatedUnfairLock(initialState: 0)
        let clock = Task.detached { while !Task.isCancelled { elsewhere.withLock { $0 += 1 }; try? await Task.sleep(for: .milliseconds(5)) } }
        var turns = 0, longestPause = 0
        let ticking = Task { @MainActor in
            var last = elsewhere.withLock { $0 }
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
                let now = elsewhere.withLock { $0 }
                turns += 1
                longestPause = max(longestPause, now - last)
                last = now
            }
        }
        defer { clock.cancel(); ticking.cancel() }
        let begun = await waitUntil { turns > 0 }
        XCTAssertTrue(begun)
        for (viewer, one) in zip(viewers, work) { one.2(viewer) }
        for (viewer, one) in zip(viewers, work) {
            let host = viewer.contentRootForTesting.toastHost
            let told = await waitUntil { host.content?.message.hasPrefix(one.1) == true }
            XCTAssertTrue(told, "\(one.0): \(host.content?.message ?? "silence")")
            let why = await waitUntil { host.content?.message == one.1 + " A disk is slow to answer." }
            XCTAssertTrue(why, "\(one.0): \(host.content?.message ?? "silence")")
        }
        let atWork = turns, goesOn = await waitUntil { turns > atWork + 20 }
        XCTAssertTrue(goesOn, "the main thread goes on while the disk hangs")
        XCTAssertLessThan(longestPause, 100, "the main thread waited for the disk")
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("t.jpg").path), "nothing went on behind the gate")
        release.open()
        for (viewer, one) in zip(viewers, work) {
            await one.3(viewer)
            let gone = await waitUntil { viewer.contentRootForTesting.toastHost.content?.message.contains("slow to answer") != true }
            XCTAssertTrue(gone, "\(one.0): the notice goes when the work ends")
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("t.jpg").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: dir.appendingPathComponent("new.jpg").path))
        XCTAssertEqual(OrientationWrites.countForTesting, 0)
    }

    /// The Browser: Revert, and the Undo of a copy.
    func testRevertAndTheUndoOfACopySaySo() async throws {
        let url = try photo("e.jpg"), target = root.appendingPathComponent("Copies", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let recipe = EditRecipe()
        await recipe.append(.rotate90(quarters: 1))
        _ = try await ImageExporter(backupStore: store, metadataStore: nil)
            .export(recipe: recipe, from: url, to: url, format: .jpeg, quality: 0.9, preserveEXIF: true, stripGPS: false)
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        let browser = BrowserWindowController(services: services, initialFolder: dir), trash = trash!
        defer { browser.close() }
        browser.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        let loaded = await waitUntil { browser.contentController.visibleItems.first?.edited == true }
        XCTAssertTrue(loaded)
        browser.transfer(.copy, browser.contentController.visibleItems.map(\.group), to: target)
        await browser.waitForPendingFileWork()
        _ = browser.contentController.select(url: browser.contentController.visibleItems[0].url)
        await holdGate()
        browser.window?.undoManager?.undo()
        let undoing = await waitUntil { browser.toastHost.content?.message == "Undoing the copy… A disk is slow to answer." }
        XCTAssertTrue(undoing, browser.toastHost.content?.message ?? "silence")
        release.open()
        await browser.waitForPendingFileWork()
        await holder?.value
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("e.jpg").path))

        let again = OrientationWrites.Gate(), held = OrientationWrites.Gate()
        holder = Task.detached {
            await FileWorkGate.shared.enter(.backups)
            await held.open()
            await again.wait()
            FileWorkGate.shared.leave()
        }
        await held.wait()
        browser.alertResponderForTesting = { _ in 1 }
        browser.revertSelectionToOriginal()
        let reverting = await waitUntil { browser.toastHost.content?.message == "Reverting “e.jpg”… A disk is slow to answer." }
        again.open()
        XCTAssertTrue(reverting, browser.toastHost.content?.message ?? "silence")
        let done = await waitUntil { browser.toastHost.content?.message == SaveCopy.reverted("e.jpg") }
        XCTAssertTrue(done, browser.toastHost.content?.message ?? "silence")
    }

    /// Quick work shows nothing.
    func testQuickWorkIsSilent() async throws {
        SlowWork.firstWord = .seconds(3)
        let viewer = viewer(try photo("q.jpg"))
        defer { viewer.close() }
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        XCTAssertNil(viewer.contentRootForTesting.toastHost.content)
    }

    /// A Save in edit mode.
    func testASaveBehindAHangingDiskSaysSo() async throws {
        let host = ToastHostView(placement: .viewer), url = try photo("s.jpg")
        await holdGate()
        let exporter = ImageExporter(backupStore: store, metadataStore: nil), recipe = EditRecipe()
        await recipe.append(.rotate90(quarters: 1))
        let save = Task { @MainActor in
            try await SlowWork.watch("Saving “s.jpg”", on: host) {
                _ = try await exporter.export(recipe: recipe, from: url, to: url, format: .jpeg, quality: 0.9, preserveEXIF: true, stripGPS: false)
            }
        }
        let why = await waitUntil { host.content?.message == "Saving “s.jpg”… A disk is slow to answer." }
        XCTAssertTrue(why, host.content?.message ?? "silence")
        release.open()
        try await save.value
        XCTAssertNil(host.content)
    }

    /// Work that only takes long blames no disk.
    func testLongWorkWithoutADiskDoesNotBlameOne() async throws {
        let host = ToastHostView(placement: .viewer), done = OrientationWrites.Gate()
        let work = Task { @MainActor in await SlowWork.watch("Saving “panorama.jpg”", on: host) { await done.wait() } }
        let told = await waitUntil { host.content?.message == "Saving “panorama.jpg”… This is taking longer than usual." }
        XCTAssertTrue(told, host.content?.message ?? "silence")
        done.open()
        await work.value
    }

    /// The disk that holds everything up, by its name; and only while it does.
    func testTheDiskIsNamed() async throws {
        let host = ToastHostView(placement: .viewer), done = OrientationWrites.Gate(), release = self.release
        let held = OrientationWrites.Gate()
        holder = Task.detached {
            await FileWorkGate.shared.enter(.copy, at: URL(fileURLWithPath: "/Volumes/NAS/a.jpg"))
            await held.open()
            await release.wait()
            FileWorkGate.shared.leave()
        }
        await held.wait()
        let work = Task { @MainActor in await SlowWork.watch("Saving “a.jpg”", on: host) { await done.wait() } }
        let named = await waitUntil { host.content?.message == "Saving “a.jpg”… The disk “NAS” is slow to answer." }
        XCTAssertTrue(named, host.content?.message ?? "silence")
        release.open()
        await holder?.value
        let over = await waitUntil { host.content?.message == "Saving “a.jpg”… This is taking longer than usual." }
        XCTAssertTrue(over, host.content?.message ?? "silence")
        done.open()
        await work.value
    }

    /// The notice never covers a message or another progress card for good.
    func testTheNoticeGivesWay() async throws {
        let host = ToastHostView(placement: .viewer)
        host.show(ToastContent("Couldn't save.", kind: .error))
        let done = OrientationWrites.Gate()
        let work = Task { @MainActor in await SlowWork.watch("Renaming “a.jpg”", on: host) { await done.wait() } }
        let shown = await waitUntil { host.content?.progress != nil }
        XCTAssertTrue(shown)
        host.show(ToastContent("Something else."))
        done.open()
        await work.value
        XCTAssertEqual(host.content?.message, "Something else.", "only its own card is taken away")
    }
}

//
//  TurnFollowsThePhotoTests.swift
//  ShrikeUITests
//
//  A window can still show a photo that another window has moved. A turn
//  pressed there follows the photo, and never lands on another photo that has
//  its name now. When in doubt it fails and says so. No window is shown.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class TurnFollowsThePhotoTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var trash: URL!
    private var store: BackupStore!
    /// One for every window and rating write of a test, as the app has one: two connections to one database can
    /// refuse each other's commit as "locked". The database is the test's own, so no earlier test is at it.
    private var shared: ShrikeServices!
    private weak var lastViewer: ViewerWindow?
    private weak var lastBrowser: BrowserWindowController?

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("turn-follows-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        target = root.appendingPathComponent("Selects", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, target!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        // Not under `root`: a closed window can still be reading when the test ends.
        let own = TestScratch.directory.appendingPathComponent("turn-follows-services-\(UUID().uuidString)", isDirectory: true)
        shared = .makeDefault(storagePaths: .init(applicationSupport: own, caches: own, fallbackDirectory: own))
        ViewerWindow.orientationWriteDelay = .seconds(120)   // only an early write turns a file
        // The viewers have not heard of a move: a real report of the folder, sooner or
        // later, would take the photo off their list, and there is nothing to turn.
        ViewerWindow.watchFoldersForTesting = false
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        ViewerWindow.watchFoldersForTesting = true
        try? FileManager.default.removeItem(at: root)
        shared = nil
    }

    @discardableResult
    private func photo(_ name: String, in folder: URL? = nil) throws -> URL {
        let url = (folder ?? dir).appendingPathComponent(name)
        _ = try SaveFlowTests.writeImage(url, type: .jpeg)
        return url
    }

    /// "a.jpg:1 b.jpg:6": every photo of a folder with its orientation.
    private func turns(_ folder: URL) -> String {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        return names.map { name in
            let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            return "\(name):\(properties?[kCGImagePropertyOrientation] as? Int ?? 1)"
        }.joined(separator: " ")
    }

    private func ops() -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
    }

    private func services() -> ShrikeServices {
        var services = shared!
        services.backupStore = store
        return services
    }

    /// A viewer that has read and drawn its first photo. One that still reads shows what has the name by then,
    /// or that nothing is there.
    private func viewer(_ urls: URL...) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops()
        await wait { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == urls[0] && viewer.imageViewForTesting.image != nil }
        lastViewer = viewer
        return viewer
    }

    private func browser(_ count: Int) async throws -> BrowserWindowController {
        let browser = BrowserWindowController(services: services(), initialFolder: dir)
        browser.fileOps = ops()
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        browser.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
        let deadline = TestWait.end
        while browser.contentController.visibleItems.count != count, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(browser.contentController.visibleItems.count, count)
        lastBrowser = browser
        return browser
    }

    private func press(_ viewer: ViewerWindow) async -> String? {
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        return viewer.contentRootForTesting.toastHost.content?.message
    }

    /// The Undo of a Move finds the name taken, so the photo comes back with a number.
    func testAfterAnUndoThatFoundTheNameTaken() async throws {
        for during in [false, true] {
            let a = try photo("a.jpg"), moved = target.appendingPathComponent("a.jpg")
            let browser = try await browser(1)
            defer { browser.close() }
            browser.transfer(.move, [ImageGroup(primary: a)], to: target)
            await browser.waitForPendingFileWork()
            let viewer = await viewer(moved)
            defer { viewer.close() }
            try photo("a.jpg")   // another photo
            browser.window?.undoManager?.undo()
            if !during { await browser.waitForPendingFileWork() }
            let toast = await press(viewer)
            await browser.waitForPendingFileWork()
            XCTAssertEqual(turns(dir), "a 2.jpg:6 a.jpg:1", "during \(during): the photo of the window, not the one that has its name; \(toast ?? "-")")
            for name in ["a.jpg", "a 2.jpg"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// Replace, then Undo: the old photo is at the name again, and the window still shows the new one.
    func testAfterTheUndoOfAReplace() async throws {
        for during in [false, true] {
            let a = try photo("a.jpg"), there = try photo("a.jpg", in: target)
            let browser = try await browser(1)
            defer { browser.close() }
            browser.transfer(.move, [ImageGroup(primary: a)], to: target)
            await browser.waitForPendingFileWork()
            let viewer = await viewer(there)
            defer { viewer.close() }
            browser.window?.undoManager?.undo()
            if !during { await browser.waitForPendingFileWork() }
            _ = await press(viewer)
            await browser.waitForPendingFileWork()
            XCTAssertEqual(turns(dir) + " | " + turns(target), "a.jpg:6 | a.jpg:1", "during \(during)")
            try? FileManager.default.removeItem(at: a)
        }
    }

    /// Two photos in the Trash, one of them is gone when they are put back.
    func testAfterAPutBackWhereOnePhotoIsMissing() async throws {
        let a = try photo("a.jpg")
        try photo("b.jpg")
        let browser = try await browser(2)
        defer { browser.close() }
        let viewer = await viewer(a)
        defer { viewer.close() }
        browser.trash(browser.contentController.visibleItems)
        await browser.waitForPendingTrash()
        for name in try FileManager.default.contentsOfDirectory(atPath: trash.path) where name.hasSuffix("-a.jpg") {
            try FileManager.default.removeItem(at: trash.appendingPathComponent(name))
        }
        browser.window?.undoManager?.undo()
        await browser.waitForPendingTrash()
        let toast = await press(viewer)
        XCTAssertEqual(turns(dir), "b.jpg:1", "b is another photo")
        XCTAssertNotNil(toast, "and the user is told")
    }

    /// A photo left long ago; the window shows a later one that had the same name.
    func testAnOldMoveSaysNothingAboutALaterPhoto() async throws {
        let a = try photo("a.jpg")
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        try photo("a.jpg")
        let viewer = await viewer(a)
        defer { viewer.close() }
        try FileManager.default.removeItem(at: a)
        let toast = await press(viewer)
        XCTAssertEqual(turns(target), "a.jpg:1")
        XCTAssertEqual(toast?.hasPrefix("Couldn't rotate “a.jpg”."), true, toast ?? "silence")
    }

    /// At the new place is another file now.
    func testAnotherPhotoAtTheNewPlaceIsLeftAlone() async throws {
        let a = try photo("a.jpg"), moved = target.appendingPathComponent("a.jpg")
        let viewer = await viewer(a)
        defer { viewer.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        try FileManager.default.removeItem(at: moved)
        try photo("a.jpg", in: target)
        let toast = await press(viewer)
        XCTAssertEqual(turns(target), "a.jpg:1")
        XCTAssertEqual(toast?.hasPrefix("Couldn't rotate “a.jpg”."), true, toast ?? "silence")
    }

    // MARK: The picture on the screen

    /// A photo of its own size, so a picture on the screen tells which one it is.
    private func photo(_ name: String, in folder: URL? = nil, _ width: Int, _ height: Int) throws {
        let image = SaveFlowTests.image(width: width, height: height)
        let to = CGImageDestinationCreateWithURL((folder ?? dir).appendingPathComponent(name) as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(to, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
    }

    /// A viewer that really decoded and painted its first photo.
    private func showing(_ urls: URL...) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops()
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        await wait { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == urls[0] && viewer.imageViewForTesting.image != nil }
        return viewer
    }

    private func wait(_ condition: () async -> Bool) async {
        let deadline = TestWait.end
        while await !condition() {
            if Date() > deadline { return XCTFail("waited too long") }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func onScreen(_ viewer: ViewerWindow) -> Double {
        viewer.imageViewForTesting.image.map { Double($0.width) / Double($0.height) } ?? 0
    }

    /// The photo moved away and another one came in one breath: the viewer
    /// draws the new one, so a turn is about the new one.
    func testATurnIsAboutThePictureDrawnAgain() async throws {
        try photo("a.jpg", 400, 300)
        let a = dir.appendingPathComponent("a.jpg"), viewer = await showing(a)
        defer { viewer.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        try photo("a.jpg", 600, 200)
        await viewer.redrawDisplayedKeepingViewNow()
        XCTAssertEqual(onScreen(viewer), 3, accuracy: 0.1, "the new photo is on the screen")
        _ = await press(viewer)
        XCTAssertEqual(turns(dir) + " | " + turns(target), "a.jpg:6 | a.jpg:1")
    }

    /// Two presses, and the other photo came between them: one turn each.
    func testASecondPressIsAboutThePictureOfItsMoment() async throws {
        try photo("a.jpg", 400, 300)
        let a = dir.appendingPathComponent("a.jpg"), viewer = await showing(a), other = await showing(a)
        defer { viewer.close(); other.close() }
        viewer.dispatch(.rotateRight)
        // Not through the line, which would write the first press: as another app does it.
        try FileManager.default.moveItem(at: a, to: root.appendingPathComponent("elsewhere.jpg"))
        try photo("a.jpg", 600, 200)
        await viewer.redrawDisplayedKeepingViewNow()
        viewer.dispatch(.rotateRight)
        XCTAssertEqual(viewer.pendingOrientation?.ops.count, 1, "not added to a turn of the other picture")
        await viewer.waitForOrientationWrites()
    }

    /// The next photo was decoded ahead, then it moved. Its picture is on the
    /// screen, also when another photo has its name now.
    func testANeighbourDecodedAheadIsTheOneOfItsPicture() async throws {
        for another in [false, true] {
            try photo("0.jpg", 300, 300)
            try photo("a.jpg", 400, 300)
            let first = dir.appendingPathComponent("0.jpg"), a = dir.appendingPathComponent("a.jpg")
            let viewer = await showing(first, a)
            defer { viewer.close() }
            await wait { await viewer.navigation.cachedEntry(at: 1) != nil }
            let browser = try await browser(2)
            defer { browser.close() }
            browser.transfer(.move, [ImageGroup(primary: a)], to: target)
            await browser.waitForPendingFileWork()
            if another { try photo("a.jpg", 600, 200) }
            viewer.dispatch(.nextImage)
            await wait { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == a }
            XCTAssertEqual(onScreen(viewer), 4.0 / 3, accuracy: 0.05, "the moved photo is on the screen")
            let toast = await press(viewer)
            XCTAssertEqual(turns(target), "a.jpg:6", "another \(another): \(toast ?? "-")")
            XCTAssertEqual(turns(dir), another ? "0.jpg:1 a.jpg:1" : "0.jpg:1")
            for folder in [dir!, target!] { for name in ["0.jpg", "a.jpg"] { try? FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
        }
    }

    /// The Browser knows when it read the folder, not what each small picture
    /// shows. With another photo at the name it turns neither, and says so.
    func testTheBrowserRefusesWhenItCannotKnow() async throws {
        let a = try photo("a.jpg")
        let browser = try await browser(1)
        defer { browser.close() }
        browser.stopWatching()
        let viewer = await viewer(a)
        defer { viewer.close() }
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfer(.move, ImageGroup(primary: a), to: target)
        await viewer.waitForPendingFileWork()
        try photo("a.jpg")
        browser.contentController.selectAll()
        let listedAt = browser.listedAt
        browser.perform(.rotateRight)
        await browser.waitForOrientationWrites()
        XCTAssertEqual(turns(dir) + " | " + turns(target), "a.jpg:1 | a.jpg:1")
        XCTAssertEqual(browser.toastHost.content?.message, RotateCopy.failed("a.jpg", error: OrientationWrites.Refusal.changed))
        // Now it is listed, and the next press is about that one.
        await wait { browser.listedAt > listedAt }
        XCTAssertEqual(browser.contentController.selectedItems.count, 1)
        browser.perform(.rotateRight)
        await browser.waitForOrientationWrites()
        XCTAssertEqual(turns(dir) + " | " + turns(target), "a.jpg:6 | a.jpg:1")
    }

    /// With nothing at the name there is no doubt: the photo is followed.
    func testTheBrowserFollowsAPhotoThatLeft() async throws {
        let a = try photo("a.jpg"), browser = try await browser(1), viewer = await viewer(a)
        defer { browser.close(); viewer.close() }
        browser.stopWatching()
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfer(.move, ImageGroup(primary: a), to: target)
        await viewer.waitForPendingFileWork()
        browser.contentController.selectAll()
        browser.perform(.rotateRight)
        await browser.waitForOrientationWrites()
        XCTAssertEqual(turns(target), "a.jpg:6")
    }

    /// Asked before a larger picture takes the place of the one on the screen.
    func testAPhotoThatLeftIsKnownByWhenItWasRead() async throws {
        let a = try photo("a.jpg"), before = ReadMoment.now
        let browser = try await browser(1)
        defer { browser.close() }
        XCTAssertFalse(OrientationWrites.hasLeft(a, since: before))
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        XCTAssertTrue(OrientationWrites.hasLeft(a, since: before))
        XCTAssertFalse(OrientationWrites.hasLeft(a, since: .now), "a picture read later is of what is there then")
    }

    /// Replace took the photo of the window away, and another one has its name.
    func testAPhotoThatWasReplacedIsNotTheNewOne() async throws {
        for verb in [FileVerb.move, .copy] {
            for undo in [false, true] {
                let new = try photo("a.jpg"), old = try photo("a.jpg", in: target)
                let window = await viewer(old)
                defer { window.close() }
                let browser = try await browser(1)
                defer { browser.close() }
                browser.transfer(verb, [ImageGroup(primary: new)], to: target)
                await browser.waitForPendingFileWork()
                if undo {
                    browser.window?.undoManager?.undo()
                    await browser.waitForPendingFileWork()
                }
                let toast = await press(window)
                // After the Undo the old photo is back, and it is the one on the screen.
                XCTAssertFalse(turns(dir).contains(":6"), "\(verb) undo \(undo): \(turns(dir)) | \(turns(target))")
                XCTAssertEqual(turns(target), undo ? "a.jpg:6" : "a.jpg:1", "\(verb)")
                XCTAssertEqual(toast, undo ? nil : "Couldn't rotate “a.jpg”. It was moved or changed meanwhile.", "\(verb) undo \(undo)")
                // A window that read the new photo turns it.
                if !undo {
                    let fresh = await viewer(old)
                    defer { fresh.close() }
                    _ = await press(fresh)
                    XCTAssertEqual(turns(target), "a.jpg:6", "\(verb)")
                }
                for folder in [dir!, target!, trash!] {
                    for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
                }
            }
        }
    }

    /// Several photos replace others, and the window reads its new photo while the rest still runs.
    /// Also when the word that the old one is gone comes late, as on a slow Mac.
    func testAWindowThatReadTheNewPhotoDuringTheReplace() async throws {
        defer { OrientationWrites.noteDelayForTesting = nil }
        for (verb, delay) in [(FileVerb.move, nil), (.copy, nil), (.move, Duration.milliseconds(50)), (.copy, .milliseconds(50))] {
            OrientationWrites.noteDelayForTesting = delay
            for name in ["a.jpg", "b.jpg", "c.jpg"] { try photo(name); try photo(name, in: target) }
            let window = await viewer(target.appendingPathComponent("a.jpg"))
            defer { window.close() }
            let browser = try await browser(3)
            defer { browser.close() }
            browser.transfers.conflictResponder = { conflict in
                // The question about c: a is there long since, b perhaps not yet told.
                if conflict.existing.first?.lastPathComponent == "c.jpg" { window.markDisplayedForTesting(0) }
                return ConflictAnswer(.replace)
            }
            browser.transfer(verb, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            _ = await press(window)
            XCTAssertEqual(turns(target), "a.jpg:6 b.jpg:1 c.jpg:1", "\(verb) late \(delay != nil): the first press")
            for folder in [dir!, target!, trash!] {
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// A long copy with Replace: a is replaced, the rest still runs, and the window shows the old a.
    func testATurnPressedWhileTheCopyGoesOn() async throws {
        defer { OrientationWrites.noteDelayForTesting = nil }
        for (showsNew, delay) in [(false, nil), (true, nil), (false, Duration.milliseconds(50)), (true, .milliseconds(50))] {
            OrientationWrites.noteDelayForTesting = delay
            for name in ["a.jpg", "b.jpg", "c.jpg"] { try photo(name); try photo(name, in: target) }
            let window = await viewer(target.appendingPathComponent("a.jpg"))
            defer { window.close() }
            let browser = try await browser(3), other = BrowserWindowController(services: services(), initialFolder: target)
            defer { browser.close(); other.close() }
            let deadline = TestWait.end
            while other.contentController.visibleItems.count != 3, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(other.contentController.visibleItems.count, 3)
            other.stopWatching()   // the Browser of that folder does not list it again
            let listedAt = other.listedAt, started = ReadMoment.now
            var pressed: Task<String?, Never>?
            browser.transfers.conflictResponder = { conflict in
                if conflict.existing.first?.lastPathComponent == "c.jpg" {
                    if showsNew { window.markDisplayedForTesting(0) }
                    pressed = Task {
                        if showsNew {
                            // Read before the old one is known to be gone, pressed after it.
                            if delay != nil { await self.wait { OrientationWrites.hasLeft(self.target.appendingPathComponent("a.jpg"), since: started) } }
                            return await self.press(window)
                        }
                        XCTAssertTrue(other.listedAt == listedAt, "it still shows the old photos")
                        _ = other.contentController.select(url: self.target.appendingPathComponent("b.jpg"))
                        other.perform(.rotateRight)
                        other.flushPendingOrientation()
                        return await self.press(window)
                    }
                }
                return ConflictAnswer(.replace)
            }
            browser.transfer(.copy, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            _ = await pressed?.value
            await other.waitForOrientationWrites()
            XCTAssertEqual(turns(target), showsNew ? "a.jpg:6 b.jpg:1 c.jpg:1" : "a.jpg:1 b.jpg:1 c.jpg:1", "shows the new one: \(showsNew), late \(delay != nil)")
            for folder in [dir!, target!, trash!] {
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    /// In doubt the turn is refused, the window reads its photo again, and the next one is right.
    func testAfterARefusalTheWindowReadsAgain() async throws {
        let old = try photo("a.jpg", in: target)
        try photo("a.jpg")
        let window = await viewer(old)
        defer { window.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        window.stopWatching()               // no other reason to read it again
        browser.transfers.conflictResponder = { _ in
            window.markDisplayedForTesting(0)   // read while the copy runs: the old photo
            return ConflictAnswer(.replace)
        }
        browser.transfer(.copy, browser.contentController.visibleItems.map(\.group), to: target)
        await browser.waitForPendingFileWork()
        let toast = await press(window)
        XCTAssertEqual(toast, "Couldn't rotate “a.jpg”. It was moved or changed meanwhile.")
        XCTAssertEqual(turns(target), "a.jpg:1")
        let deadline = TestWait.end
        while window.redrawCount == 0, Date() < deadline { try? await Task.sleep(for: .milliseconds(10)) }
        _ = await press(window)
        XCTAssertEqual(turns(target), "a.jpg:6")
    }

    /// Moved, moved back in the Finder, moved again: it is the same photo all the time.
    func testMovedBackInTheFinderAndMovedAgain() async throws {
        let a = try photo("a.jpg"), there = target.appendingPathComponent("a.jpg")
        let window = await viewer(a)
        defer { window.close() }
        for round in 1...2 {
            let browser = try await browser(1)
            browser.transfer(.move, browser.contentController.visibleItems.map(\.group), to: target)
            await browser.waitForPendingFileWork()
            browser.close()
            if round == 1 { try FileManager.default.moveItem(at: there, to: a) }
        }
        let toast = await press(window)
        XCTAssertEqual(turns(target), "a.jpg:6", toast ?? "-")
    }

    // MARK: Refused only in doubt, and with true words

    /// Trashed or moved, then put back in the Finder: the very same file.
    func testAPhotoPutBackByTheFinderIsTurned() async throws {
        for trashed in [true, false] {
            let a = try photo("a.jpg"), viewer = await viewer(a)
            defer { viewer.close() }
            let browser = try await browser(1)
            defer { browser.close() }
            if trashed {
                browser.trash(browser.contentController.visibleItems)
                await browser.waitForPendingTrash()
                let there = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: trash.path).first)
                try FileManager.default.moveItem(at: trash.appendingPathComponent(there), to: a)
            } else {
                browser.transfer(.move, [ImageGroup(primary: a)], to: target)
                await browser.waitForPendingFileWork()
                try FileManager.default.moveItem(at: target.appendingPathComponent("a.jpg"), to: a)
            }
            let toast = await press(viewer)
            XCTAssertEqual(turns(dir), "a.jpg:6", "trashed \(trashed): \(toast ?? "-")")
            try FileManager.default.removeItem(at: a)
        }
    }

    /// In the Trash is said only when nothing is at the place.
    func testAnotherFileAtThePlaceIsNotInTheTrash() async throws {
        let a = try photo("a.jpg"), viewer = await viewer(a)
        defer { viewer.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.trash(browser.contentController.visibleItems)
        await browser.waitForPendingTrash()
        let gone = await press(viewer)
        XCTAssertEqual(gone, RotateCopy.inTrash("a.jpg"))
        try photo("a.jpg")
        let toast = await press(viewer)
        XCTAssertEqual(toast, "Couldn't rotate “a.jpg”. It was moved or changed meanwhile.")
        XCTAssertEqual(turns(dir), "a.jpg:1")
    }

    /// Saved in edit mode at the new place: still the same photo.
    func testAPhotoSavedAtItsNewPlaceIsTurned() async throws {
        let a = try photo("a.jpg"), moved = target.appendingPathComponent("a.jpg"), old = await viewer(a)
        defer { old.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        let editor = await showing(moved)
        defer { editor.close() }
        editor.alertResponderForTesting = { XCTFail($0); return 0 }
        editor.savePanelResponderForTesting = { _, _ in XCTFail("Save panel"); return nil }
        editor.contentRootForTesting.enterEditMode(image: SaveFlowTests.image(), url: moved, landOn: .rotate)
        editor.contentRootForTesting.editModeController.appendSnapped90(quarters: 1)
        let recipe = try XCTUnwrap(editor.contentRootForTesting.editModeController.recipe)
        await wait { await !recipe.operations.isEmpty }
        let saved = await editor.saveEditedFile(asPanel: false)
        XCTAssertTrue(saved)
        let before = turns(target), toast = await press(old)
        XCTAssertNotEqual(turns(target), before, toast ?? "-")
    }

    /// /private/var and /var are one folder, whether the photo is there or not.
    func testFoldersUnderPrivate() async throws {
        let real = root.path.hasPrefix("/private") ? root.path : "/private" + root.path
        dir = URL(fileURLWithPath: real).appendingPathComponent("Photos", isDirectory: true)
        target = URL(fileURLWithPath: real).appendingPathComponent("Selects", isDirectory: true)
        let a = try photo("a.jpg"), early = await viewer(a)
        defer { early.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        for expected in [6, 3] {
            let toast = await press(early)
            XCTAssertEqual(turns(target), "a.jpg:\(expected)", toast ?? "-")
        }
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        let toast = await press(early)
        XCTAssertEqual(turns(dir), "a.jpg:8", toast ?? "-")
    }

    /// What must go on working: there, there and back, and after Shrike's own turn at the new place.
    func testItStillFollowsTheRealPhoto() async throws {
        let a = try photo("a.jpg"), moved = target.appendingPathComponent("a.jpg")
        let early = await viewer(a)
        defer { early.close() }
        let browser = try await browser(1)
        defer { browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        let late = await viewer(moved)
        defer { late.close() }
        _ = await press(late)
        XCTAssertEqual(turns(target), "a.jpg:6")
        late.undoManagerForTesting.undo()
        await late.waitForFileVersionSwap()
        XCTAssertEqual(turns(target), "a.jpg:1")
        _ = await press(early)
        XCTAssertEqual(turns(target), "a.jpg:6", "Shrike itself changed the photo: still the same one")
        browser.window?.undoManager?.undo()
        await browser.waitForPendingFileWork()
        XCTAssertEqual(turns(dir), "a.jpg:6")
        _ = await press(early)
        XCTAssertEqual(turns(dir) + turns(target), "a.jpg:3", "home again")
    }

    // MARK: An Undo is about the photo, not about the name

    private enum Kind: CaseIterable { case viewer, browser, compare }
    private typealias Turned = (undo: () async -> String?, redo: () async -> String?, close: () -> Void)

    /// `a` turned once in a window of that kind.
    private func turned(_ kind: Kind, _ a: URL) async throws -> Turned {
        switch kind {
        case .viewer:
            let window = await viewer(a), toast = window.contentRootForTesting.toastHost, undo = window.undoManagerForTesting
            _ = await press(window)
            func run(_ step: () -> Void) async -> String? { toast.dismiss(); step(); await window.waitForFileVersionSwap(); return toast.content?.message }
            return ({ await run(undo.undo) }, { await run(undo.redo) }, { window.close() })
        case .browser:
            let window = try await browser(1), undo = window.window!.undoManager!
            window.contentController.selectAll()
            window.perform(.rotateRight)
            await window.waitForOrientationWrites()
            func run(_ step: () -> Void) async -> String? { window.toastHost.dismiss(); step(); await window.waitForOrientationWrites(); return window.toastHost.content?.message }
            return ({ await run(undo.undo) }, { await run(undo.redo) }, { window.close() })
        case .compare:
            CompareWindow.presentsWindows = false
            let other = root.appendingPathComponent("Other", isDirectory: true)
            try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
            let window = CompareWindow.open(CompareRequest(list: [a, try photo("z.jpg", in: other)].map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                            services: services(), origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
            await wait { window.panes.allSatisfy { $0.view.imageView.image != nil } }
            window.rotateFocused(.rotate(quarters: 1))
            await window.waitForOrientationWrites()
            await haveRead(window)
            let undo = window.compareUndoManager
            func run(_ step: () -> Void) async -> String? {
                let told = window.toastsForTesting.count
                step()
                await window.waitForOrientationWrites()
                return window.toastsForTesting.count > told ? window.toastsForTesting.last : nil
            }
            return ({ await run(undo.undo) }, { await run(undo.redo) }, { window.close(); CompareWindow.presentsWindows = true })
        }
    }

    /// Every pane has read its photo as the file is now. A turn and its Undo end before that: a photo that takes
    /// the name now would be the one the pane reads, and then the pane rightly stays with it.
    private func haveRead(_ window: CompareWindow) async {
        await wait { window.panes.allSatisfy { pane in
            let url = window.list[pane.index].primary, now = FileContentStamp.read(url)
            return now != nil && pane.readAt.stamp == now && pane.loadedURL == url && pane.view.imageView.image != nil
        } }
    }

    /// `work` ends with a call to all windows to look at their files again (a move, an Undo). Compare looks at one
    /// pane after the other, and nothing says when. The photo of the second pane is a new one, so when that one is
    /// read, the first pane's file has been looked at too, and what comes to its name now is not noticed.
    private func looked(_ window: CompareWindow, after work: () async -> Void) async throws {
        let second = window.panes[1], url = window.list[second.index].primary
        try photo(url.lastPathComponent, in: url.deletingLastPathComponent(), 300, 300)
        let new = try XCTUnwrap(FileContentStamp.read(url))
        XCTAssertNotEqual(second.readAt.stamp, new)
        await work()
        await wait { second.readAt.stamp == new }
    }

    private func content(_ url: URL) -> Data? { try? Data(contentsOf: url) }
    private static let changed = "Couldn't undo the change to “a.jpg”. It was moved or changed meanwhile."
    private static let gone = "Couldn't undo the change to “a.jpg”. It is no longer in its folder."
    private static let inTrash = "Couldn't undo the change to “a.jpg”. It was moved to the Trash."

    /// Renamed or moved in Shrike: Undo and Redo go with the photo, whether another one has the old name or not.
    func testUndoFollowsThePhotoToItsNewPlace() async throws {
        for kind in Kind.allCases {
            for (moves, taken) in [(false, false), (false, true), (true, false), (true, true)] {
                let what = "\(kind) moves \(moves) taken \(taken)"
                let a = try photo("a.jpg"), old = content(a), window = try await turned(kind, a), new = content(a)
                defer { window.close() }
                XCTAssertNotEqual(old, new, what)
                let there = moves ? target.appendingPathComponent("a.jpg") : dir.appendingPathComponent("x.jpg")
                let browser = try await browser(1)
                defer { browser.close() }
                func leave() async {
                    if moves { browser.transfer(.move, [ImageGroup(primary: a)], to: target) } else { browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false) }
                    await browser.waitForPendingFileWork()
                }
                // A rename calls nobody.
                if moves, kind == .compare { try await looked(XCTUnwrap(CompareWindow.current), after: leave) } else { await leave() }
                if taken { try photo("a.jpg", 600, 200) }
                let other = content(a)
                for round in 1...2 {
                    var toast = await window.undo()
                    XCTAssertEqual(content(there), old, "\(what) undo \(round) \(toast ?? "-")")
                    XCTAssertEqual(content(a), other, "\(what) undo \(round)")
                    if kind == .compare, let compare = CompareWindow.current {
                        await wait { compare.panes[0].loadedURL.map(RealFile.plain) == RealFile.plain(there) && compare.panes[0].view.imageView.image != nil }
                        XCTAssertEqual(compare.panes[0].loadedURL.map(RealFile.plain), RealFile.plain(there), "\(what): the pane shows it at its place")
                    }
                    toast = await window.redo()
                    XCTAssertEqual(content(there), new, "\(what) redo \(round) \(toast ?? "-")")
                    XCTAssertEqual(content(a), other, "\(what) redo \(round)")
                }
                for url in [a, there] { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// Renamed in the Finder: Shrike cannot know where it is, so nothing is written, and the user is told.
    func testUndoLeavesTheNameAloneAfterARenameInTheFinder() async throws {
        for kind in Kind.allCases {
            for taken in [false, true] {
                let a = try photo("a.jpg"), window = try await turned(kind, a), new = content(a), x = dir.appendingPathComponent("x.jpg")
                defer { window.close() }
                try FileManager.default.moveItem(at: a, to: x)
                if taken { try photo("a.jpg", 600, 200) }
                let other = content(a), toast = await window.undo()
                XCTAssertEqual(toast, taken ? Self.changed : Self.gone, "\(kind)")
                XCTAssertEqual(content(a), other, "\(kind) taken \(taken)")
                XCTAssertEqual(content(x), new, "\(kind) taken \(taken)")
                for url in [a, x] { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// In the Trash, also after a rename or with another photo at the name: nothing is written. Put back in the Finder: the same photo again.
    func testUndoAndTheTrash() async throws {
        trash = root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: true)
        for (renames, taken, back) in [(false, false, false), (false, true, false), (true, false, false), (true, true, false), (false, false, true)] {
            let what = "renames \(renames) taken \(taken) back \(back)"
            let a = try photo("a.jpg"), old = content(a), window = try await turned(.viewer, a), new = content(a)
            defer { window.close() }
            let browser = try await browser(1)
            defer { browser.close() }
            if renames {
                browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false)
                await browser.waitForPendingFileWork()
                await wait { browser.contentController.visibleItems.first?.url.lastPathComponent == "x.jpg" }
            }
            browser.trash(browser.contentController.visibleItems)
            await browser.waitForPendingTrash()
            let inTrash = trash.appendingPathComponent(try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: trash.path).first))
            if taken { try photo("a.jpg", 600, 200) }
            if back { try FileManager.default.moveItem(at: inTrash, to: a) }
            let other = content(a), toast = await window.undo()
            if back {
                XCTAssertEqual(content(a), old, "\(what) \(toast ?? "-")")
                _ = await window.redo()
                XCTAssertEqual(content(a), new, what)
                let first = await store.availability(for: a).originalRecord
                XCTAssertEqual(first.flatMap { content($0.backupURL) }, old, "its history is with it again")
            } else {
                XCTAssertEqual(toast, Self.inTrash, what)
                XCTAssertEqual(content(a), other, what)
                XCTAssertEqual(content(inTrash), new, what)
            }
            XCTAssertEqual(turns(dir).isEmpty, !taken && !back, what)
            for url in [a, inTrash] { try? FileManager.default.removeItem(at: url) }
        }
    }

    /// Two turns, a rename, two Undos. Then a write that failed after its backup was made: the photo is still the same one.
    func testTwoUndosInARowAfterARename() async throws {
        for fails in [false, true] {
            let a = try photo("a.jpg"), x = dir.appendingPathComponent("x.jpg"), old = content(a), window = try await turned(.viewer, a), once = content(a)
            defer { window.close() }
            let second = await viewer(a)
            defer { second.close() }
            _ = await press(second)
            let browser = try await browser(1)
            defer { browser.close() }
            browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false)
            await browser.waitForPendingFileWork()
            if fails { _ = try await store.backup(x, reason: .rotate) }
            second.undoManagerForTesting.undo()
            let toast = await window.undo()     // pressed while the first may still run
            XCTAssertEqual(content(x), old, toast ?? "-")
            XCTAssertNotEqual(old, once)
            XCTAssertNil(content(a))
            try FileManager.default.removeItem(at: x)
        }
    }

    /// Another photo took the name and was turned too, so the first one's backups were put aside: only the second Undo is possible.
    func testUndoWhenTheNextPhotoAtTheNameWasTurnedToo() async throws {
        let a = try photo("a.jpg"), first = try await turned(.viewer, a)
        defer { first.close() }
        try FileManager.default.removeItem(at: a)
        try photo("a.jpg", 600, 200)
        let other = content(a), second = try await turned(.viewer, a), new = content(a)
        defer { second.close() }
        XCTAssertNotEqual(other, new)
        var toast = await first.undo()
        XCTAssertEqual(toast, Self.changed)
        XCTAssertEqual(content(a), new)
        toast = await second.undo()
        XCTAssertEqual(content(a), other, toast ?? "-")
        XCTAssertEqual(turns(dir), "a.jpg:1", "no file with a name of its own")
    }

    /// Turned through a link: the Undo writes the photo, and the link stays one.
    func testUndoThroughALink() async throws {
        let real = try photo("real.jpg", in: target), old = content(real), a = dir.appendingPathComponent("a.jpg")
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: real)
        let window = try await turned(.viewer, a), new = content(real)
        defer { window.close() }
        XCTAssertNotEqual(old, new)
        var toast = await window.undo()
        XCTAssertEqual(content(real), old, toast ?? "-")
        toast = await window.redo()
        XCTAssertEqual(content(real), new, toast ?? "-")
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: a.path), real.path)
    }

    /// ⌫ and ⌘Z in one breath: the turn is refused, because the photo is in the Trash. Once it is put back, nobody says so again.
    func testThatItIsInTheTrashIsNotSaidOfAPhotoThatIsBack() async throws {
        for kind in Kind.allCases {
            let a = try photo("a.jpg"), old = content(a), window = try await turned(kind, a), new = content(a)
            defer { window.close() }
            let host: ToastHostView, undo: UndoManager, ends: () async -> Void
            switch kind {
            case .viewer:
                let viewer = try XCTUnwrap(lastViewer)
                (host, undo, ends) = (viewer.contentRootForTesting.toastHost, viewer.undoManagerForTesting, { await viewer.waitForPendingTrash() })
                viewer.dispatch(.deleteToTrash)
            case .browser:
                let browser = try XCTUnwrap(lastBrowser)
                (host, undo, ends) = (browser.toastHost, browser.window!.undoManager!, { await browser.waitForPendingTrash() })
                browser.trash(browser.contentController.visibleItems)
            case .compare:
                let compare = try XCTUnwrap(CompareWindow.current)
                compare.fileOps = ops()
                (host, undo, ends) = (compare.toastHost, compare.compareUndoManager, { await compare.waitForPendingTrash() })
                compare.trash(listIndex: 0)
            }
            let told = await window.undo()
            XCTAssertEqual(told, Self.inTrash, "\(kind)")
            await ends()
            XCTAssertNil(content(a), "\(kind)")
            undo.undo()
            await ends()
            XCTAssertEqual(content(a), new, "\(kind)")
            XCTAssertNotEqual(old, new)
            var said: [String] = []
            while let text = host.content?.message, said.count < 9 { said.append(text); host.dismiss() }
            XCTAssertTrue(said.contains("Put back “a.jpg”."), "\(kind) \(said)")
            XCTAssertFalse(said.contains(Self.inTrash), "\(kind) \(said)")
            try FileManager.default.removeItem(at: a)
        }
    }

    /// Compare: each ⌘Z takes back one turn more, and Redo brings them again.
    func testUndoAndRedoOfTwoTurnsInCompare() async throws {
        let a = try photo("a.jpg"), old = content(a), window = try await turned(.compare, a), once = content(a)
        defer { window.close() }
        let compare = try XCTUnwrap(CompareWindow.current)
        compare.rotateFocused(.rotate(quarters: 1))
        await compare.waitForOrientationWrites()
        let twice = content(a)
        XCTAssertEqual(turns(dir), "a.jpg:3")
        for (step, expected) in [(window.undo, once), (window.undo, old), (window.redo, once), (window.redo, twice)] {
            let toast = await step()
            XCTAssertEqual(content(a), expected, toast ?? "-")
        }
    }

    /// Several photos: the one that is not surely the same stays, the others turn back.
    func testUndoOfSeveralLeavesTheStrangerAlone() async throws {
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try photo(name) }
        let window = try await browser(3), b = dir.appendingPathComponent("b.jpg")
        defer { window.close() }
        window.contentController.selectAll()
        window.perform(.rotateRight)
        await window.waitForOrientationWrites()
        XCTAssertEqual(turns(dir), "a.jpg:6 b.jpg:6 c.jpg:6")
        try FileManager.default.removeItem(at: b)
        try photo("b.jpg", 600, 200)
        let other = content(b)
        window.window?.undoManager?.undo()
        await window.waitForOrientationWrites()
        XCTAssertEqual(turns(dir), "a.jpg:1 b.jpg:1 c.jpg:1")
        XCTAssertEqual(content(b), other)
        XCTAssertEqual(window.toastHost.content?.message, "Couldn't undo the change to “b.jpg”. It was moved or changed meanwhile.")
    }

    /// The Undo of a Save, of a photo with a RAW: the JPEG goes back at its new name, the toast has that name, the RAW is not touched.
    func testUndoOfASaveAfterARename() async throws {
        let a = try photo("a.jpg"), old = content(a), raw = dir.appendingPathComponent("a.ORF")
        try Data("raw".utf8).write(to: raw)
        let record = try await store.backup(a, reason: .save)
        try photo("a.jpg", 300, 300)
        await store.noteWritten(a)
        let new = content(a), window = await viewer(a), group = ImageGroup(primary: a, companions: [.init(url: raw, kind: .raw)])
        defer { window.close() }
        window.registerVersionUndo(url: a, step: FileVersionStep(record: record), actionName: "Save", undoToast: SaveCopy.saveUndone, redoToast: SaveCopy.saved)
        let browser = try await browser(1)
        defer { browser.close() }
        browser.rename(group, to: "x", registerUndo: false)
        await browser.waitForPendingFileWork()
        let toast = window.contentRootForTesting.toastHost
        window.undoManagerForTesting.undo()
        await window.waitForFileVersionSwap()
        XCTAssertEqual(content(dir.appendingPathComponent("x.jpg")), old)
        XCTAssertEqual(toast.content?.message, SaveCopy.saveUndone("x.jpg"))
        window.undoManagerForTesting.redo()
        await window.waitForFileVersionSwap()
        XCTAssertEqual(content(dir.appendingPathComponent("x.jpg")), new)
        XCTAssertEqual(toast.content?.message, SaveCopy.saved("x.jpg"))
        XCTAssertEqual(turns(dir), "x.ORF:1 x.jpg:1")
        XCTAssertEqual(content(dir.appendingPathComponent("x.ORF")), Data("raw".utf8))
    }

    // MARK: A turn is about the photo on the screen

    func testATurnNeverFollowsAnotherPhotoOfTheSameName() async throws {
        for kind in [Kind.viewer, .compare] {
            for (isBack, isSaved) in [(false, false), (true, false), (false, true)] {
                let what = "\(kind) back \(isBack) saved \(isSaved)", a = try photo("a.jpg"), old = content(a), window = try await turned(kind, a)
                defer { window.close() }
                let compare = kind == .compare ? CompareWindow.current : nil
                // The window has read the photo again before the next one gets its name.
                if let compare {
                    try await looked(compare) { _ = await window.undo() }
                    await haveRead(compare)
                } else {
                    let viewer = try XCTUnwrap(lastViewer)
                    _ = await window.undo()
                    await wait { viewer.contentRootForTesting.pictureReadAt.stamp == FileContentStamp.read(a) }
                }
                XCTAssertEqual(content(a), old)
                try photo("c.jpg", 600, 200)
                let browser = try await browser(2), moved = target.appendingPathComponent("a.jpg")
                defer { browser.close() }
                browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false)
                browser.rename(ImageGroup(primary: dir.appendingPathComponent("c.jpg")), to: "a", registerUndo: false)
                func leave() async {
                    browser.transfer(.move, [ImageGroup(primary: a)], to: target)
                    await browser.waitForPendingFileWork()
                }
                if let compare { try await looked(compare, after: leave) } else { await leave() }
                if isBack { try FileManager.default.moveItem(at: moved, to: a) }     // in the Finder
                if isSaved {
                    let before = FileStamp(of: moved)
                    try photo("a.jpg", in: target, 500, 200)
                    await OrientationWrites.rewrote(moved, before, FileStamp(of: moved))
                }
                let place = isBack ? a : moved, other = content(place)
                if kind == .viewer { _ = await press(try XCTUnwrap(lastViewer)) } else {
                    let compare = try XCTUnwrap(CompareWindow.current)
                    compare.rotateFocused(.rotate(quarters: 1))
                    await compare.waitForOrientationWrites()
                }
                XCTAssertNotNil(other, what)
                XCTAssertEqual(content(place), other, "\(what): nobody saw this photo")
                for url in [place, dir.appendingPathComponent("x.jpg")] { try? FileManager.default.removeItem(at: url) }
            }
        }
    }

    /// Two ways to read the same date.
    func testAStampOfAFileIsTheStampOfItsContent() async throws {
        let a = try photo("a.jpg")
        for i in 0..<4000 {
            var times = [timespec(tv_sec: 900_000_000 + i * 286_413, tv_nsec: i * 2_477_123 % 1_000_000_000), timespec(tv_sec: 900_000_000 + i * 286_413, tv_nsec: (i * 7_919_477 + 500) % 1_000_000_000)]
            XCTAssertEqual(utimensat(AT_FDCWD, a.path, &times, 0), 0)
            XCTAssertEqual(try OrientationWrites.content(XCTUnwrap(FileStamp(of: a))), FileContentStamp.read(a), "\(times[1])")
        }
    }

    /// Reverted at its new place: still the photo the old window shows.
    func testAPhotoRevertedAtItsNewPlaceIsTurned() async throws {
        let a = try await turnedOnDisk().a, moved = target.appendingPathComponent("a.jpg"), old = await showing(a), browser = try await browser(1)
        defer { old.close(); browser.close() }
        browser.transfer(.move, [ImageGroup(primary: a)], to: target)
        await browser.waitForPendingFileWork()
        await OrientationWrites.rotate([moved], owner: nil) { [store] entry in _ = try? await OrientationWrites.revert(moved, "a.jpg", in: store!, entry, on: nil) }.value
        XCTAssertEqual(turns(target), "a.jpg:1")
        let toast = await press(old)
        XCTAssertEqual(turns(target), "a.jpg:6", toast ?? "-")
    }

    /// After a refusal the pane reads the name again. Until that picture is there, the window still shows the first photo.
    func testTheSecondPressAfterARefusalInCompare() async throws {
        let a = try photo("a.jpg"), window = try await turned(.compare, a), pane = try XCTUnwrap(CompareWindow.current).panes[0]
        let compare = try XCTUnwrap(CompareWindow.current), reading = OrientationWrites.Gate()
        defer { reading.open(); window.close() }
        await pane.loadTask?.value
        pane.listTask = Task { await reading.wait() }       // every reading from now on waits for it
        try FileManager.default.moveItem(at: a, to: dir.appendingPathComponent("x.jpg"))
        try photo("a.jpg", 600, 200)
        let other = content(a)
        for press in 1...2 {
            compare.rotateFocused(.rotate(quarters: 1))
            await compare.waitForOrientationWrites()
            XCTAssertEqual(content(a), other, "press \(press)")
        }
    }

    // MARK: Where the backups are

    /// A turn at a.jpg, the backup it made, and the Undo of it from a window that shows the photo there.
    private func turnedOnDisk() async throws -> (a: URL, old: Data?, new: Data?, record: BackupRecord) {
        let a = try photo("a.jpg"), old = content(a)
        let done = try await LosslessRotator(backupStore: store).rotate(url: a, quarters: 1)
        return (a, old, content(a), done.backup)
    }

    private func undo(_ record: BackupRecord, _ url: URL) async -> String {
        var said = ""
        await OrientationWrites.rotate([url], owner: nil) { [store] entry in
            let inverse = FileVersionStep()
            let at = await OrientationWrites.restore(FileVersionStep(record: record), url, into: inverse, from: store!, in: entry, host: nil, scope: nil)
            said = at?.lastPathComponent ?? inverse.problem ?? "-"
        }.value
        return said
    }

    /// Shrike moved the photo to a disk that is not connected now, and a copy with the same date is at the old name: the history stays with the photo.
    func testUndoLeavesTheHistoryOfAPhotoWhoseDiskIsAway() async throws {
        let (a, _, new, record) = try await turnedOnDisk(), there = URL(fileURLWithPath: "/Volumes/no such disk \(UUID().uuidString)/a.jpg")
        await store.rekey(from: a, to: there)
        let said = await undo(record, a), histories = await store.records(for: there).count
        XCTAssertEqual(histories, 1)
        XCTAssertEqual(content(a), new)
        XCTAssertEqual(said, "Couldn't undo the change to “a.jpg”. Its folder can't be found.")
    }

    func testUndoAfterPutBackWhenTheTrashHasAnotherFileOfThatName() async throws {
        let (a, old, _, record) = try await turnedOnDisk(), bin = root.appendingPathComponent(".Trash", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let trashed = bin.appendingPathComponent("a.jpg")
        await store.rekey(from: a, to: trashed)     // there and back in the Finder
        try photo("a.jpg", in: bin, 600, 200)
        let other = content(trashed), said = await undo(record, a)
        XCTAssertEqual(content(a), old, said)
        XCTAssertEqual(content(trashed), other)
    }

    /// Renamed by another window while the Undo waits for its turn: the window is told the name the photo has.
    func testUndoSaysWhereThePhotoIs() async throws {
        let (a, old, _, record) = try await turnedOnDisk(), n = dir.appendingPathComponent("n.jpg")
        await FileWorkGate.shared.enter(.copy, at: a)
        let done = Task { @MainActor in await undo(record, a) }
        await wait { FileWorkGate.shared.waitingCount == 1 }
        try FileManager.default.moveItem(at: a, to: n)
        await store.rekey(from: a, to: n)
        FileWorkGate.shared.leave()
        let said = await done.value
        XCTAssertEqual(content(n), old)
        XCTAssertEqual(said, "n.jpg")
    }

    /// The photo is gone, and another one with its very size and date has the name it had before.
    func testUndoLeavesAnotherPhotoWithTheSameSizeAndDateAlone() async throws {
        let (a, _, new, record) = try await turnedOnDisk(), n = dir.appendingPathComponent("n.jpg")
        var info = stat()
        XCTAssertEqual(lstat(a.path, &info), 0)
        try FileManager.default.moveItem(at: a, to: n)
        await store.rekey(from: a, to: n)
        try FileManager.default.removeItem(at: n)
        var bytes = try XCTUnwrap(new)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: a)
        var times = [info.st_mtimespec, info.st_mtimespec]
        XCTAssertEqual(utimensat(AT_FDCWD, a.path, &times, 0), 0)
        let said = await undo(record, a)
        XCTAssertEqual(content(a), bytes, said)
    }

    /// The photo was moved, and the next one at its name went to the Trash: that says nothing about the first.
    func testUndoWhenTheNextPhotoAtTheNameIsInTheTrash() async throws {
        for kind in Kind.allCases {
            let a = try photo("a.jpg"), old = content(a), window = try await turned(kind, a), there = target.appendingPathComponent("a.jpg")
            defer { window.close() }
            let first = try await browser(1)
            defer { first.close() }
            first.transfer(.move, [ImageGroup(primary: a)], to: target)
            await first.waitForPendingFileWork()
            try photo("a.jpg", 600, 200)
            let second = try await browser(1)
            defer { second.close() }
            second.trash(second.contentController.visibleItems)
            await second.waitForPendingTrash()
            XCTAssertNil(content(a))
            let toast = await window.undo()
            XCTAssertEqual(content(there), old, "\(kind) \(toast ?? "-")")
            XCTAssertNil(content(a), "\(kind)")
            try? FileManager.default.removeItem(at: there)
        }
    }

    // MARK: Compare

    private func compare(_ groups: [ImageGroup]) async -> CompareWindow {
        CompareWindow.presentsWindows = false
        let window = CompareWindow.open(CompareRequest(list: groups, shown: [0, 1], truncated: false), services: services(), origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        window.fileOps = ops()
        await wait { window.panes.allSatisfy { $0.view.imageView.image != nil } }
        return window
    }

    private func rename(_ group: ImageGroup, _ name: String) async throws {
        let browser = try await browser(1)
        browser.rename(group, to: name, registerUndo: false)
        await browser.waitForPendingFileWork()
        browser.close()
    }

    /// The pane has its picture of `url`, and the picture lies (16 x 8) or stands.
    private func shows(_ pane: ComparePane, _ url: URL, stands: Bool) async {
        await wait { pane.loadedURL.map(RealFile.plain) == RealFile.plain(url) && pane.view.imageView.image.map { $0.height > $0.width } == stands }
    }

    /// ⌫ on a name that another photo has now: that one stays.
    func testCompareTrashesOnlyThePhotoThatIsSeen() async throws {
        let a = try photo("a.jpg"), z = try photo("z.jpg", in: target), window = await compare([a, z].map { ImageGroup(primary: $0) })
        defer { window.close(); CompareWindow.presentsWindows = true }
        try FileManager.default.moveItem(at: a, to: dir.appendingPathComponent("x.jpg"))
        try photo("a.jpg", 600, 200)
        let other = content(a)
        window.trashFocused()
        await window.waitForPendingTrash()
        XCTAssertEqual(content(a), other)
        XCTAssertEqual(window.toastsForTesting.last, "Couldn't move “a.jpg” to the Trash — it was moved or changed meanwhile.")
        XCTAssertEqual(window.list.map(\.primary), [a, z], "it is in the window again")
        // Now the window has read it, and it is the photo that is seen.
        await wait { window.panes[0].view.imageView.image.map { $0.width > 2 * $0.height } == true }
        window.trashFocused()
        await window.waitForPendingTrash()
        XCTAssertNil(content(a))
    }

    func testAPhotoTurnedInOnePaneIsTurnedInTheOther() async throws {
        let urls = try ["a.jpg", "b.jpg", "c.jpg"].map { try photo($0) }, window = await compare(urls.map { ImageGroup(primary: $0) })
        defer { window.close(); CompareWindow.presentsWindows = true }
        await wait { let queue = window.panes[1].queue
            let hasRead = await queue.spawnedIndicesForTesting().contains(0), state = await queue.stateForTesting()
            return hasRead && state.contains("inFlight=[]") }
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        window.step(1, allPanes: false)
        window.focus(1)
        window.step(-1, allPanes: false)
        await wait { window.panes[1].loadedURL == urls[0] && window.panes[1].view.imageView.image != nil }
        XCTAssertEqual(window.panes[1].view.imageView.image.map { $0.height > $0.width }, true, "as the file is now")
    }

    /// Undo, the name back, Undo again: the pane has the name of now.
    func testComparePaneFollowsEveryName() async throws {
        let a = try photo("a.jpg"), z = try photo("z.jpg", in: target), window = await compare([a, z].map { ImageGroup(primary: $0) })
        defer { window.close(); CompareWindow.presentsWindows = true }
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        await haveRead(window)      // or it finds nothing at the old name, and a pane without a picture is not turned
        try await rename(ImageGroup(primary: a), "m")
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turns(dir), "m.jpg:3")
        await shows(window.panes[0], dir.appendingPathComponent("m.jpg"), stands: false)
        for (name, stands) in [("x", true), ("a", false)] {
            let now = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: dir.path).first { !$0.hasPrefix(".") })
            try await rename(ImageGroup(primary: dir.appendingPathComponent(now)), name)
            window.compareUndoManager.undo()
            await window.waitForOrientationWrites()
            await shows(window.panes[0], dir.appendingPathComponent(name + ".jpg"), stands: stands)
        }
        XCTAssertEqual(turns(dir), "a.jpg:1")
    }

    func testComparePaneOfAPairAfterARename() async throws {
        for withRAW in [true, false] {
            let a = try photo("a.jpg"), raw = dir.appendingPathComponent("a.ORF"), z = try photo("z.jpg", in: target)
            try Data("raw".utf8).write(to: raw)
            let pair = ImageGroup(primary: a, companions: [.init(url: raw, kind: .raw)]), window = await compare([pair, ImageGroup(primary: z)])
            defer { window.close(); CompareWindow.presentsWindows = true }
            window.rotateFocused(.rotate(quarters: 1))
            await window.waitForOrientationWrites()
            try await rename(pair, "x")
            let x = dir.appendingPathComponent("x.jpg"), newRAW = dir.appendingPathComponent("x.ORF")
            if !withRAW { try FileManager.default.removeItem(at: newRAW) }
            window.compareUndoManager.undo()
            await window.waitForOrientationWrites()
            await shows(window.panes[0], x, stands: false)
            XCTAssertEqual(window.list[0].companions.map { $0.url.lastPathComponent }, withRAW ? ["x.ORF"] : [])
            for url in [x, newRAW] { try? FileManager.default.removeItem(at: url) }
        }
    }

    // MARK: Errors about photos that are back

    /// The Browser's sentence about two photos goes when both are back, and one about a photo of that name in another folder stays.
    func testOnlyTheErrorsAboutThePhotosThatAreBackGo() async throws {
        for elsewhere in [false, true] {
            let names = elsewhere ? ["a.jpg"] : ["a.jpg", "b.jpg"]
            for name in names { try photo(name) }
            let browser = try await browser(names.count), undo = browser.window!.undoManager!, host = browser.toastHost
            defer { browser.close() }
            browser.contentController.selectAll()
            browser.perform(.rotateRight)
            await browser.waitForOrientationWrites()
            browser.trash(browser.contentController.visibleItems)
            undo.undo()     // of the turn: ⌫ is still on its way
            await browser.waitForOrientationWrites()
            await browser.waitForPendingTrash()
            let error = (elsewhere ? "" : "2 of 2 changes weren't undone. ") + Self.inTrash
            XCTAssertEqual(turns(dir), "")
            if elsewhere {
                let photos = names.map { ImageGroup(primary: target.appendingPathComponent($0)) }
                host.show(ToastContent("Put back 2 photos."))
                host.arePutBack(RestoreResult(photos: photos.map { .init(source: $0, now: $0) }, failures: []))
            } else {
                undo.undo()
                await browser.waitForPendingTrash()
                XCTAssertEqual(turns(dir), "a.jpg:6 b.jpg:6")
            }
            var said: [String] = []
            while let text = host.content?.message, said.count < 9 { said.append(text); host.dismiss() }
            XCTAssertEqual(said.contains(error), elsewhere, "\(said)")
            for name in names { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    // MARK: Delete in the viewer

    /// A viewer with the photos on the screen, not a stand-in.
    private func seen(_ urls: URL...) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops()
        await isSeen(viewer, urls[0])
        return viewer
    }

    private func isSeen(_ viewer: ViewerWindow, _ url: URL) async {
        await wait { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == url && viewer.imageViewForTesting.showsPhotoNotStandIn }
    }

    private func delete(_ viewer: ViewerWindow) async -> String? {
        viewer.contentRootForTesting.toastHost.dismiss()
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        return viewer.contentRootForTesting.toastHost.content?.message
    }

    private static let notTrashed = "Couldn't move “a.jpg” to the Trash — it was moved or changed meanwhile."

    /// Another program put another photo at the name, and no report of the folder has come.
    func testTheViewerTrashesOnlyThePhotoThatIsSeen() async throws {
        let a = try photo("a.jpg"), b = try photo("b.jpg"), viewer = await seen(a, b)
        defer { viewer.close() }
        try FileManager.default.moveItem(at: a, to: dir.appendingPathComponent("x.jpg"))
        try photo("a.jpg", 600, 200)
        let other = content(a), toast = await delete(viewer)
        XCTAssertEqual(content(a), other)
        XCTAssertEqual(toast, Self.notTrashed)
        XCTAssertEqual(viewer.groups.map(\.primary), [a, b], "it is in the window again")
        // Now the window has read it, and it is the photo that is seen.
        await isSeen(viewer, a)
        XCTAssertEqual(onScreen(viewer), 3, accuracy: 0.1)
        _ = await delete(viewer)
        XCTAssertNil(content(a))
    }

    func testRedoOfADeleteTrashesOnlyThePhotoThatWasPutBack() async throws {
        for isTaken in [false, true] {
            let a = try photo("a.jpg"), b = try photo("b.jpg"), viewer = await seen(a, b)
            defer { viewer.close() }
            _ = await delete(viewer)
            XCTAssertNil(content(a))
            if isTaken { try photo("a.jpg", 600, 200) }
            viewer.undoManagerForTesting.undo()
            await viewer.waitForPendingTrash()
            if isTaken {        // it came back with a number, and the window lists the other one too
                let back = dir.appendingPathComponent("a 2.jpg")
                await isSeen(viewer, back)
                viewer.setGroups([back, a, b].map { ImageGroup(primary: $0) }, startIndex: 2)
                await isSeen(viewer, b)
            } else {
                await isSeen(viewer, a)
                try FileManager.default.moveItem(at: a, to: dir.appendingPathComponent("x.jpg"))
                try photo("a.jpg", 600, 200)
            }
            let other = content(a)
            XCTAssertNotNil(other)
            viewer.undoManagerForTesting.redo()
            await viewer.waitForPendingTrash()
            XCTAssertEqual(content(a), other, "taken \(isTaken)")
            XCTAssertNil(content(dir.appendingPathComponent("a 2.jpg")), "taken \(isTaken)")
            for name in ["a.jpg", "b.jpg", "x.jpg"] { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
        }
    }

    /// Refusing one of these would be worse than the gap.
    func testAnOrdinaryDeleteIsNeverRefused() async throws {
        let ratings = services().metadataStore
        func saved(_ a: URL) async throws {
            _ = try await ImageExporter(backupStore: store, metadataStore: nil).export(recipe: EditRecipe(operations: []), from: a, to: a, format: .jpeg, quality: 0.5, preserveEXIF: true, stripGPS: true)
        }
        let cases: [(String, @MainActor (URL, ViewerWindow) async throws -> Void)] = [
            ("nothing", { _, _ in }),
            ("rated", { a, _ in try await ratings.setRating(4, for: a) }),
            ("tagged", { a, _ in try (a as NSURL).setResourceValue(["Red"], forKey: .tagNamesKey) }),
            ("turned, and the turn waits", { _, viewer in viewer.dispatch(.rotateRight) }),
            ("turned", { _, viewer in viewer.dispatch(.rotateRight); await viewer.waitForOrientationWrites() }),
            ("turned, undone, again", { _, viewer in
                viewer.dispatch(.rotateRight); await viewer.waitForOrientationWrites()
                viewer.undoManagerForTesting.undo(); await viewer.waitForFileVersionSwap()
                viewer.undoManagerForTesting.redo(); await viewer.waitForFileVersionSwap()
            }),
            ("turned in another window", { a, _ in
                let other = await self.viewer(a)
                _ = await self.press(other)
                other.close()
            }),
            ("saved in this window", { a, viewer in
                viewer.alertResponderForTesting = { XCTFail($0); return 0 }
                viewer.contentRootForTesting.enterEditMode(image: SaveFlowTests.image(), url: a, landOn: .rotate)
                viewer.contentRootForTesting.editModeController.appendSnapped90(quarters: 1)
                let recipe = try XCTUnwrap(viewer.contentRootForTesting.editModeController.recipe)
                await self.wait { await !recipe.operations.isEmpty }
                let done = await viewer.saveEditedFile(asPanel: false)
                XCTAssertTrue(done)
            }),
            ("written by a Batch, which tells no window", { a, _ in try await saved(a) }),
            ("saved in another window", { a, _ in try await self.save(a) }),
            ("saved, then turned in another window", { a, _ in
                try await self.save(a)
                let other = await self.viewer(a)
                _ = await self.press(other)
                other.close()
            }),
            ("reverted in another window", { a, viewer in
                viewer.dispatch(.rotateRight); await viewer.waitForOrientationWrites()
                try await self.revert(a, inBrowser: true)
            }),
            ("put back from the Trash", { a, viewer in
                _ = await self.delete(viewer)
                viewer.undoManagerForTesting.undo(); await viewer.waitForPendingTrash()
                await self.isSeen(viewer, a)
            }),
            ("put back in the Finder", { a, viewer in
                let other = try await self.browser(2)
                other.trash(other.contentController.visibleItems.filter { $0.url.lastPathComponent == "a.jpg" })
                await other.waitForPendingTrash()
                other.close()
                let there = try XCTUnwrap(FileManager.default.contentsOfDirectory(atPath: self.trash.path).first { $0.hasSuffix("-a.jpg") })
                try FileManager.default.moveItem(at: self.trash.appendingPathComponent(there), to: a)
            }),
            ("moved away and back", { a, _ in
                let other = try await self.browser(2)
                other.transfer(.move, [ImageGroup(primary: a)], to: self.target)
                await other.waitForPendingFileWork()
                other.window?.undoManager?.undo()
                await other.waitForPendingFileWork()
                other.close()
            }),
            ("duplicated", { a, _ in try FileManager.default.copyItem(at: a, to: self.target.appendingPathComponent("copy.jpg")) }),
            ("broken", { a, viewer in
                try Data("no photo".utf8).write(to: a)
                await viewer.navigation.decodeQueue.evict(url: a)
                viewer.setGroups(viewer.groups, startIndex: 0)
                await self.wait { viewer.navCoalescer.isIdle && viewer.contentRootForTesting.isShowingDecodeError }
            }),
        ]
        for (what, step) in cases {
            let a = try photo("a.jpg"), b = try photo("b.jpg"), viewer = await seen(a, b)
            defer { viewer.close() }
            try await step(a, viewer)
            let toast = await delete(viewer)
            XCTAssertNil(content(a), "\(what): \(toast ?? "-")")
            XCTAssertEqual(toast, "Moved “a.jpg” to the Trash.", what)
            for folder in [dir!, target!, trash!] {
                for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
        }
    }

    func testDeleteOfAPairALinkAndARenamedPhoto() async throws {
        // A pair: both files go.
        let a = try photo("a.jpg"), b = try photo("b.jpg"), raw = dir.appendingPathComponent("a.ORF")
        try Data("raw".utf8).write(to: raw)
        let pair = ViewerWindow(groups: [ImageGroup(primary: a, companions: [.init(url: raw, kind: .raw)]), ImageGroup(primary: b)], startIndex: 0, services: services())
        pair.fileOps = ops()
        defer { pair.close() }
        await isSeen(pair, a)
        _ = await delete(pair)
        XCTAssertEqual(turns(dir), "b.jpg:1")
        // A link: only the link goes, also after a turn of the photo it leads to.
        let real = try photo("real.jpg", in: target)
        try FileManager.default.createSymbolicLink(at: a, withDestinationURL: real)
        let link = await seen(a, b)
        defer { link.close() }
        _ = await press(link)
        let toast = await delete(link)
        XCTAssertEqual(turns(dir), "b.jpg:1", toast ?? "-")
        XCTAssertEqual(turns(target), "real.jpg:6")
        // Renamed in another window, and the report has come.
        ViewerWindow.watchFoldersForTesting = true
        let renamed = await seen(b), x = dir.appendingPathComponent("x.jpg")
        defer { renamed.close() }
        try await rename(ImageGroup(primary: b), "x")
        renamed.handleFolderChange(FolderChange(renamed: [.init(from: b, to: x)]), in: dir)
        await wait { renamed.displayedItem?.group.primary.lastPathComponent == "x.jpg" }
        let last = await delete(renamed)
        XCTAssertEqual(turns(dir), "", last ?? "-")
    }

    /// ⌫ as fast as the window takes it.
    func testDeleteAfterDelete() async throws {
        let urls = try (0..<8).map { try photo("p\($0).jpg") }
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops()
        defer { viewer.close() }
        let deadline = TestWait.end
        while !viewer.groups.isEmpty, Date() < deadline {
            viewer.dispatch(.deleteToTrash)
            await Task.yield()
        }
        await viewer.waitForPendingTrash()
        XCTAssertEqual(turns(dir), "")
        XCTAssertTrue(viewer.groups.isEmpty)
    }

    /// Another app changed the date or wrote into the file, and nobody told the window: still the photo that is seen.
    func testDeleteAfterAnotherAppTouchedThePhoto() async throws {
        for kind in [Kind.viewer, .compare] {
            for what in ["date", "written into", "turned, then the date"] {
                let a = try photo("a.jpg"), b = try photo("b.jpg")
                func touch() throws {
                    if what != "written into" { return try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: a.path) }
                    let file = try FileHandle(forWritingTo: a)
                    try file.seekToEnd()
                    try file.write(contentsOf: Data(count: 12))
                    try file.close()
                }
                if kind == .viewer {
                    let viewer = await seen(a, b)
                    defer { viewer.close() }
                    if what.hasPrefix("turned") { _ = await press(viewer) }
                    try touch()
                    _ = await delete(viewer)
                } else {
                    let compare = await compare([a, b].map { ImageGroup(primary: $0) })
                    defer { compare.close(); CompareWindow.presentsWindows = true }
                    if what.hasPrefix("turned") {
                        compare.rotateFocused(.rotate(quarters: 1))
                        await compare.waitForOrientationWrites()
                        await compare.panes[0].loadTask?.value
                    }
                    try touch()
                    compare.trashFocused()
                    await compare.waitForPendingTrash()
                }
                XCTAssertNil(content(a), "\(kind) \(what): the first press")
                try? FileManager.default.removeItem(at: a)
            }
        }
    }

    /// Saved in edit mode in a window of its own.
    private func save(_ url: URL) async throws {
        let editor = await seen(url)
        defer { editor.close() }
        editor.alertResponderForTesting = { XCTFail($0); return 0 }
        editor.contentRootForTesting.enterEditMode(image: SaveFlowTests.image(), url: url, landOn: .rotate)
        editor.contentRootForTesting.editModeController.appendSnapped90(quarters: 1)
        let recipe = try XCTUnwrap(editor.contentRootForTesting.editModeController.recipe)
        await wait { await !recipe.operations.isEmpty }
        let done = await editor.saveEditedFile(asPanel: false)
        XCTAssertTrue(done)
    }

    private func revert(_ url: URL, inBrowser: Bool) async throws {
        let before = content(url)
        if inBrowser {
            let browser = try await browser(2)
            defer { browser.close() }
            browser.alertResponderForTesting = { _ in 1 }
            XCTAssertTrue(browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == url.lastPathComponent }))
            await wait { browser.canPerform(.revertToOriginal) }
            browser.perform(.revertToOriginal)
            await browser.revertTask?.value
        } else {
            let writer = await seen(url)
            defer { writer.close() }
            writer.alertResponderForTesting = { _ in 1 }
            writer.revertDisplayedToOriginal()
            await wait { self.content(url) != before && OrientationWrites.countForTesting == 0 }
        }
        XCTAssertNotEqual(content(url), before)
    }

    /// Another window saved or reverted the photo, which stayed where it is: Rotate and Delete work at the first press.
    func testAPhotoThatAnotherWindowWroteIsStillTheOneThatIsSeen() async throws {
        for kind in [Kind.viewer, .compare] {
            for what in ["saved", "saved twice", "reverted in the viewer", "reverted in the Browser"] {
                for deletes in [false, true] {
                    let a = try photo("a.jpg"), b = try photo("b.jpg"), isRevert = what.hasPrefix("reverted")
                    if isRevert { _ = try await LosslessRotator(backupStore: store).rotate(url: a, quarters: 1) }
                    let viewer = kind == .viewer ? await seen(a, b) : nil, compare = kind == .compare ? await compare([a, b].map { ImageGroup(primary: $0) }) : nil
                    defer { viewer?.close(); compare?.close(); CompareWindow.presentsWindows = true }
                    if isRevert { try await revert(a, inBrowser: what.hasSuffix("Browser")) } else { try await save(a) }
                    if what == "saved twice" { try await save(a) }
                    let now = content(a), told: String?
                    if let viewer {
                        told = deletes ? await delete(viewer) : await press(viewer)
                    } else {
                        let compare = try XCTUnwrap(compare)
                        if deletes { compare.trashFocused() } else { compare.rotateFocused(.rotate(quarters: 1)) }
                        await compare.waitForPendingTrash()
                        await compare.waitForOrientationWrites()
                        told = compare.toastsForTesting.last
                    }
                    let name = "\(kind) \(what) deletes \(deletes): \(told ?? "-")"
                    if deletes { XCTAssertNil(content(a), name) } else { XCTAssertNotEqual(content(a), now, name) }
                    try? FileManager.default.removeItem(at: a)
                }
            }
        }
    }
}

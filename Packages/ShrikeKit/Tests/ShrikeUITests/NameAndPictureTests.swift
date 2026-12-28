//
//  NameAndPictureTests.swift
//  ShrikeUITests
//
//  The name a window gives its photo is the name of the picture on the
//  screen, whatever happens to the folder. Everything the keys do goes to that
//  photo: turn, stars, Trash. No window is shown.
//

import XCTest
import AppKit
import ImageIO
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class NameAndPictureTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var trash: URL!
    private var store: BackupStore!
    /// One for every window and rating write of a test, as the app has one: two connections to one database can
    /// refuse each other's commit as "locked". The database is the test's own, so no earlier test is at it.
    private var shared: ShrikeServices!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("names-\(UUID().uuidString)", isDirectory: true)
        // Not under `root`: a closed window can still be reading when the test ends.
        let own = TestScratch.directory.appendingPathComponent("names-services-\(UUID().uuidString)", isDirectory: true)
        shared = .makeDefault(storagePaths: .init(applicationSupport: own, caches: own, fallbackDirectory: own))
        ViewerWindow.orientationWriteDelay = .seconds(120)   // only an early write turns a file
        CompareWindow.presentsWindows = false
        try newFolder()
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        CompareWindow.current?.close()
        CompareWindow.presentsWindows = true
        try? FileManager.default.removeItem(at: root)
        shared = nil
    }

    /// Fresh folders for each case.
    private func newFolder() throws {
        let each = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        dir = each.appendingPathComponent("Photos", isDirectory: true)
        trash = each.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: each.appendingPathComponent("Backups", isDirectory: true))
    }

    /// The width says which photo it is.
    @discardableResult
    private func photo(_ name: String, _ width: Int) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let to = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: width, height: 80), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return url
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
    }

    private func turned(_ folder: URL) -> [String] {
        names(in: folder).filter { name in
            let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            return (properties?[kCGImagePropertyOrientation] as? Int ?? 1) != 1
        }
    }

    private func wait(_ what: String = "", _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(8)
        while await !condition() {
            if Date() > deadline { return XCTFail("waited too long \(what)") }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    private func services() -> ShrikeServices {
        var services = shared!
        services.backupStore = store
        return services
    }

    private func ops(hasTrash: Bool = true) -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            guard hasTrash else { throw FileOpsError.noTrash(volumeName: "NAS", url: url) }
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
    }

    /// 1 to 4.jpg, 100 to 400 wide, with photo `start` decoded and painted.
    private func viewer(start: Int = 1, hasTrash: Bool = true) async throws -> ViewerWindow {
        let urls = try (1...4).map { try photo("\($0).jpg", $0 * 100) }
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: start, services: services())
        viewer.fileOps = ops(hasTrash: hasTrash)
        await wait("first photo") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == urls[start] && self.width(viewer) == (start + 1) * 100 }
        return viewer
    }

    private func width(_ viewer: ViewerWindow) -> Int { viewer.imageViewForTesting.image?.width ?? 0 }
    private func name(_ viewer: ViewerWindow) -> String { viewer.displayedItem?.group.primary.lastPathComponent ?? "-" }

    /// → is pressed and its work has begun; the old picture is still there.
    private func underWay(_ viewer: ViewerWindow) async {
        viewer.dispatch(.nextImage)
        for _ in 0..<200 where viewer.intent.currentIndex != 2 { await Task.yield() }
        XCTAssertEqual(viewer.intent.currentIndex, 2)
        XCTAssertEqual(width(viewer), 200, "too late for this test")
    }

    /// 2.jpg becomes x.jpg and 1.jpg goes, both in one report.
    private func renameAndDelete(_ viewer: ViewerWindow) throws {
        let old = dir.appendingPathComponent("2.jpg"), new = dir.appendingPathComponent("x.jpg"), first = dir.appendingPathComponent("1.jpg")
        try FileManager.default.moveItem(at: old, to: new)
        try FileManager.default.removeItem(at: first)
        viewer.handleFolderChange(FolderChange(removed: [first], renamed: [.init(from: old, to: new)]), in: dir)
    }

    // MARK: The viewer

    func testARenameAndADeleteInOneReport() async throws {
        for key in ["none", "rotate", "stars", "trash", "trash, no Trash on the disk"] {
            try newFolder()
            let viewer = try await viewer(hasTrash: !key.contains("no Trash"))
            defer { viewer.close() }
            var asked: [String] = []
            viewer.alertResponderForTesting = { asked.append($0); return 0 }
            try renameAndDelete(viewer)
            XCTAssertEqual(name(viewer), "x.jpg", key)
            XCTAssertEqual(viewer.title, "x.jpg", key)
            XCTAssertEqual(viewer.displayedItem?.listIndex, 0, key)
            switch key {
            case "rotate":
                viewer.dispatch(.rotateRight)
                await viewer.waitForOrientationWrites()
                XCTAssertEqual(turned(dir), ["x.jpg"])
            case "stars":
                viewer.rateDisplayed(5)
                let metadata = viewer.services.metadataStore, x = dir.appendingPathComponent("x.jpg"), next = dir.appendingPathComponent("3.jpg")
                await wait("stars") { await metadata.records(for: [x])[x]?.rating == 5 }
                let other = await metadata.records(for: [next])[next]?.rating ?? 0
                XCTAssertEqual(other, 0)
            case "none":
                await wait { viewer.navCoalescer.isIdle }
                XCTAssertEqual(width(viewer), 200, "the same picture")
            default:
                viewer.dispatch(.deleteToTrash)
                await viewer.waitForPendingTrash()
                XCTAssertEqual(names(in: dir), ["3.jpg", "4.jpg"], key)
                XCTAssertEqual(names(in: trash), key == "trash" ? ["x.jpg"] : [], key)
                if key != "trash" { XCTAssertEqual(asked.count, 1); XCTAssertTrue(asked[0].contains("x.jpg"), asked[0]) }
            }
        }
    }

    /// → is pressed, and before the next photo is there the shown one gets another name.
    func testARenameWhileTheNextPhotoLoads() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        await underWay(viewer)
        let old = dir.appendingPathComponent("2.jpg"), new = dir.appendingPathComponent("x.jpg")
        try FileManager.default.moveItem(at: old, to: new)
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: old, to: new)]), in: dir)
        XCTAssertEqual(width(viewer), 200)
        XCTAssertEqual(name(viewer), "x.jpg", "still the picture of before")
        await wait("next photo") { viewer.navCoalescer.isIdle && self.width(viewer) == 300 }
        XCTAssertEqual(name(viewer), "3.jpg")
    }

    /// Every name moves on by one, in one report; or two photos swap their names.
    func testRenamesOfOneReportHappenAtOnce() async throws {
        for (names, shown) in [(["2.jpg", "3.jpg", "9.jpg"], "2.jpg"), (["2.jpg", "1.jpg"], "2.jpg")] {
            try newFolder()
            let viewer = try await viewer(start: 0)
            defer { viewer.close() }
            let renames = names.enumerated().map { FolderChange.Rename(from: dir.appendingPathComponent("\($0 + 1).jpg"), to: dir.appendingPathComponent($1)) }
            for rename in renames { try FileManager.default.moveItem(at: rename.from, to: rename.from.appendingPathExtension("tmp")) }
            for rename in renames { try FileManager.default.moveItem(at: rename.from.appendingPathExtension("tmp"), to: rename.to) }
            viewer.handleFolderChange(FolderChange(renamed: renames), in: dir)
            XCTAssertEqual(name(viewer), shown)
            XCTAssertEqual(viewer.title, shown)
            XCTAssertEqual(viewer.displayedItem?.listIndex, 0)
            XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), names + (names.count..<4).map { "\($0 + 1).jpg" })
            viewer.dispatch(.rotateRight)
            await viewer.waitForOrientationWrites()
            XCTAssertEqual(turned(dir), [shown])
            // Each name leads to its own picture.
            await wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
            await viewer.navigate(to: 1)
            XCTAssertEqual(width(viewer), 200)
            await viewer.navigate(to: 0)
            XCTAssertEqual(max(width(viewer), viewer.imageViewForTesting.image?.height ?? 0), 100)
        }
    }

    /// → is not lost by reports that come while the next photo loads.
    func testTheNextPhotoStillComesAfterRenames() async throws {
        for target in [false, true] {
            try newFolder()
            let viewer = try await viewer()
            defer { viewer.close() }
            await underWay(viewer)
            var at = dir.appendingPathComponent(target ? "3.jpg" : "2.jpg")
            for name in target ? ["y.jpg"] : ["x.jpg", "y.jpg"] {
                let to = dir.appendingPathComponent(name)
                try FileManager.default.moveItem(at: at, to: to)
                viewer.handleFolderChange(FolderChange(renamed: [.init(from: at, to: to)]), in: dir)
                at = to
            }
            XCTAssertEqual(name(viewer), target ? "2.jpg" : "y.jpg")
            await wait("next photo") { viewer.navCoalescer.isIdle && self.width(viewer) != 200 }
            XCTAssertEqual(width(viewer), 300, "target renamed \(target)")
            XCTAssertEqual(name(viewer), target ? "y.jpg" : "3.jpg")
        }
    }

    /// The folder was read before a photo got another name: the old name does not come back.
    func testAnOldListingBringsNoOldNamesBack() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let new = try photo("5.jpg", 500), old = dir.appendingPathComponent("4.jpg"), renamed = dir.appendingPathComponent("6.jpg")
        viewer.afterScanForTesting = {
            viewer.afterScanForTesting = nil
            try? FileManager.default.moveItem(at: old, to: renamed)
            viewer.handleFolderChange(FolderChange(renamed: [.init(from: old, to: renamed)]), in: self.dir)
        }
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("5.jpg") { viewer.groups.contains { $0.primary.lastPathComponent == "5.jpg" } }
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent).sorted(), ["1.jpg", "2.jpg", "3.jpg", "5.jpg", "6.jpg"])
    }

    /// A share can list a name that is gone for a long time. The folder is not read for ever.
    func testAGoneNameThatIsStillListedEndsTheReading() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let new = try photo("5.jpg", 500), ghost = dir.appendingPathComponent("7.jpg")
        var scans = 0
        viewer.beforeScanForTesting = { try? Data("x".utf8).write(to: ghost) }
        viewer.afterScanForTesting = {
            scans += 1
            try? FileManager.default.removeItem(at: ghost)
            if scans > 20 { viewer.beforeScanForTesting = nil }
        }
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("5.jpg") { viewer.groups.contains { $0.primary.lastPathComponent == "5.jpg" } }
        await wait("the end") { viewer.scansForTesting == 0 }
        XCTAssertLessThan(scans, 3)
        XCTAssertFalse(viewer.groups.contains { $0.primary.lastPathComponent == "7.jpg" })
    }

    private func orientation(_ url: URL) -> Int {
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
        return properties?[kCGImagePropertyOrientation] as? Int ?? 1
    }

    /// A copy made in the Finder has the size and the date of its original. Each of the two is turned
    /// and turned back, whichever comes first.
    func testADuplicateOfATurnedPhotoCanBeTurned() async throws {
        for first in [0, 1] {
            try newFolder()
            let a = try photo("a.jpg", 300), b = dir.appendingPathComponent("b.jpg")
            try FileManager.default.copyItem(at: a, to: b)
            XCTAssertEqual(FileContentStamp.read(a), FileContentStamp.read(b), "or this test proves nothing")
            let viewers = [a, b].map { url in
                let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services())
                viewer.fileOps = ops()
                viewer.markDisplayedForTesting(0)
                viewer.imageViewForTesting.image = SaveFlowTests.image()
                return viewer
            }
            defer { for viewer in viewers { viewer.close() } }
            for (round, expected) in [(1, 6), (2, 3)] {
                for i in [first, 1 - first] {
                    viewers[i].dispatch(.rotateRight)
                    await viewers[i].waitForOrientationWrites()
                    XCTAssertEqual(orientation([a, b][i]), expected, "first \(first) round \(round) photo \(i): \(viewers[i].contentRootForTesting.toastHost.content?.message ?? "-")")
                }
            }
            for i in [first, 1 - first] {
                viewers[i].undoManagerForTesting.undo()
                await viewers[i].waitForFileVersionSwap()
                await viewers[i].redrawDisplayedKeepingViewNow()
                XCTAssertEqual(orientation([a, b][i]), 6)
                viewers[i].dispatch(.rotateRight)
                await viewers[i].waitForOrientationWrites()
                XCTAssertEqual(orientation([a, b][i]), 3, "after the undo")
            }
        }
    }

    func testCompareTurnsADuplicateOfATurnedPhoto() async throws {
        for first in [0, 1] {
            try newFolder()
            let a = try photo("a.jpg", 300), b = dir.appendingPathComponent("b.jpg")
            try FileManager.default.copyItem(at: a, to: b)
            XCTAssertEqual(FileContentStamp.read(a), FileContentStamp.read(b), "or this test proves nothing")
            let window = await compare([a, b])
            defer { window.close() }
            func loaded() async { await wait("panes") { window.panes.allSatisfy { $0.loadedURL != nil } } }
            await loaded()
            for expected in [6, 3] {
                for i in [first, 1 - first] {
                    window.focus(i)
                    window.rotateFocused(.rotate(quarters: 1))
                    await window.waitForOrientationWrites()
                    XCTAssertEqual(orientation([a, b][i]), expected, "first \(first) photo \(i): \(window.toastsForTesting.last ?? "-")")
                }
            }
            window.compareUndoManager.undo()
            await window.waitForOrientationWrites()
            XCTAssertEqual([a, b].map(orientation).sorted(), [3, 6])
        }
    }

    /// Another program has just written the photos to a share. The server gives each its date when it
    /// is opened for the first time: with the reading of the picture at the latest.
    func testAPhotoThatGetsItsDateWithTheFirstOpening() async throws {
        let opened = OSAllocatedUnfairLock<Set<String>>(initialState: [])
        let open: @Sendable (URL) -> Void = { url in
            // In the lock: whoever opens it second comes back when it has its date.
            opened.withLock {
                guard $0.insert(url.lastPathComponent).inserted else { return }
                try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: url.path)
            }
        }
        NetworkDate.settleForTesting = open
        defer { NetworkDate.settleForTesting = nil }
        for isTold in [false, true] {
            try newFolder()
            opened.withLock { $0 = [] }
            let viewer = try await viewer(), urls = (1...4).map { dir.appendingPathComponent("\($0).jpg") }
            defer { viewer.close() }
            viewer.folderWatcher?.stop()
            let redraws = viewer.redrawCount
            for url in urls { open(url) }                   // the picture has opened it now, whoever asked for the date
            if isTold {
                viewer.handleFolderChange(FolderChange(modified: urls), in: dir)
                await wait("the report") { viewer.navCoalescer.isIdle && !viewer.isSettling }
                XCTAssertLessThanOrEqual(viewer.redrawCount, redraws + 1, "no loop")
            }
            viewer.dispatch(.rotateRight)
            await viewer.waitForOrientationWrites()
            XCTAssertEqual(turned(dir), ["2.jpg"], "told \(isTold): \(viewer.contentRootForTesting.toastHost.content?.message ?? "-")")
        }

        try newFolder()
        opened.withLock { $0 = [] }
        let pair = try (5...6).map { try photo("\($0).jpg", $0 * 100) }, window = await compare(pair)
        await wait("panes") { window.panes.allSatisfy { $0.loadedURL != nil } }
        for url in pair { open(url) }
        window.focus(0)
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), ["5.jpg"], window.toastsForTesting.last ?? "-")
    }

    /// Two photos of one size and date (a burst on a camera card). One was turned here, and outside
    /// Shrike it took the other one's name: the window of the other one must not follow.
    func testATurnedPhotoUnderTheNameOfItsTwinIsNotThatTwin() async throws {
        let a = try photo("a.jpg", 300), b = dir.appendingPathComponent("b.jpg")
        try FileManager.default.copyItem(at: a, to: b)
        XCTAssertEqual(FileContentStamp.read(a), FileContentStamp.read(b), "or this test proves nothing")
        let viewers = [a, b].map { url in
            let viewer = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services())
            viewer.markDisplayedForTesting(0)
            viewer.imageViewForTesting.image = SaveFlowTests.image()
            viewer.folderWatcher?.stop()
            return viewer
        }
        defer { for viewer in viewers { viewer.close() } }
        viewers[0].dispatch(.rotateRight)
        await viewers[0].waitForOrientationWrites()
        XCTAssertEqual(orientation(a), 6)
        try FileManager.default.removeItem(at: b)
        try FileManager.default.copyItem(at: a, to: b)
        viewers[1].dispatch(.rotateRight)
        await viewers[1].waitForOrientationWrites()
        XCTAssertEqual(orientation(b), 6, "not turned: that photo is not on the screen")
        XCTAssertEqual(viewers[1].contentRootForTesting.toastHost.content?.message, "Couldn't rotate “b.jpg”. It was moved or changed meanwhile.")
    }

    /// Its own turn is on the screen already: a report about something else draws nothing again,
    /// and a second turn that waits stays there.
    func testItsOwnTurnIsNotDrawnAgain() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        viewer.folderWatcher?.stop()
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), ["2.jpg"])
        viewer.dispatch(.rotateRight)       // waits
        let redraws = viewer.redrawCount, turn = viewer.imageViewForTesting.rotationDegrees
        viewer.handleFolderChange(FolderChange(added: [try photo("5.jpg", 500)]), in: dir)
        await wait("the report") { viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.scansForTesting == 0 }
        XCTAssertEqual(viewer.redrawCount, redraws)
        XCTAssertEqual(viewer.imageViewForTesting.rotationDegrees, turn, "the waiting turn is still on the screen")
        await viewer.waitForOrientationWrites()
        let source = CGImageSourceCreateWithURL(dir.appendingPathComponent("2.jpg") as CFURL, nil)
        let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
        XCTAssertEqual(properties?[kCGImagePropertyOrientation] as? Int, 3, "both are written")
        // Another app changes it while a turn waits: refused, and the new picture comes as it is.
        viewer.dispatch(.rotateRight)
        _ = try FileManager.default.replaceItemAt(dir.appendingPathComponent("2.jpg"), withItemAt: try photo(".new.jpg", 700))
        viewer.handleFolderChange(FolderChange(modified: [dir.appendingPathComponent("2.jpg")]), in: dir)
        await wait("the new picture") { viewer.navCoalescer.isIdle && !viewer.isSettling && self.width(viewer) == 700 }
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), [])
        XCTAssertEqual(viewer.imageViewForTesting.rotationDegrees, 0)
    }

    /// The same rule in Compare: two photos swapped their names behind it.
    func testCompareRefusesATurnOfAPhotoItDoesNotShow() async throws {
        let urls = try (1...3).map { try photo("\($0).jpg", $0 * 100) }, window = await compare(urls)
        await wait("panes") { window.panes.allSatisfy { $0.loadedURL != nil } }
        window.focus(0)
        let a = try XCTUnwrap(window.focusedPane?.loadedURL), b = urls[2], aside = dir.appendingPathComponent(".aside")
        try FileManager.default.moveItem(at: a, to: aside)
        try FileManager.default.moveItem(at: b, to: a)
        try FileManager.default.moveItem(at: aside, to: b)
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), [])
        await wait("the new picture") { window.focusedPane?.view.imageView.image?.width == 300 }
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), [a.lastPathComponent], "and the next press is right")
    }

    /// Rotate is pressed, and before it is written two photos swap their names. Told or not.
    func testAWaitingTurnWhenTwoPhotosSwap() async throws {
        for told in [false, true] {
            try newFolder()
            let viewer = try await viewer()
            defer { viewer.close() }
            viewer.folderWatcher?.stop()
            viewer.dispatch(.rotateRight)
            let a = dir.appendingPathComponent("2.jpg"), b = dir.appendingPathComponent("3.jpg"), aside = dir.appendingPathComponent(".aside")
            try FileManager.default.moveItem(at: a, to: aside)
            try FileManager.default.moveItem(at: b, to: a)
            try FileManager.default.moveItem(at: aside, to: b)
            if told { viewer.handleFolderChange(FolderChange(modified: [a, b]), in: dir) }
            await viewer.waitForOrientationWrites()
            XCTAssertEqual(turned(dir), [], "told \(told)")
            XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, "Couldn't rotate “2.jpg”. It was moved or changed meanwhile.", "told \(told)")
            await wait("the picture") { viewer.navCoalescer.isIdle && !viewer.isSettling && self.width(viewer) == 300 }
            XCTAssertEqual(name(viewer), "2.jpg")
        }
    }

    /// The folder was read while a swap held the new photo under a hidden name, and then only "modified" came.
    func testAnAddedPhotoThatWasHiddenWhileTheFolderWasRead() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let new = try photo("5.jpg", 500), hidden = dir.appendingPathComponent(".5"), other = try photo("6.jpg", 600)
        try FileManager.default.moveItem(at: new, to: hidden)
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("the reading") { viewer.scansForTesting == 0 }
        XCTAssertFalse(viewer.groups.contains { $0.primary == new })
        try FileManager.default.moveItem(at: hidden, to: new)
        viewer.handleFolderChange(FolderChange(modified: [new]), in: dir)
        await wait("5.jpg") { viewer.groups.contains { $0.primary.lastPathComponent == "5.jpg" } }
        _ = other
    }

    /// A list can leave photos out on purpose (a filter of the grid): that one of them changed adds nothing.
    func testAPhotoThatWasNeverListedStaysOut() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let other = try photo("5.jpg", 500)
        viewer.handleFolderChange(FolderChange(modified: [other]), in: dir)
        await wait("the report") { viewer.scansForTesting == 0 && !viewer.isSettling }
        XCTAssertEqual(viewer.groups.count, 4)
    }

    /// → and ← in one go come back to the first photo; ← alone there is the end of the folder.
    func testNextAndBackAtOnce() async throws {
        let urls = try [photo("1.jpg", 100), photo("2.jpg", 200)]
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        defer { viewer.close() }
        for _ in 1...5 {
            await wait("first photo") { viewer.navCoalescer.isIdle && self.width(viewer) == 100 }
            viewer.dispatch(.nextImage)
            viewer.dispatch(.prevImage)
            await wait("the end") { viewer.navCoalescer.isIdle }
            XCTAssertEqual(name(viewer), "1.jpg")
            XCTAssertEqual(width(viewer), 100)
            XCTAssertNil(viewer.endOfFolderCue)
        }
        viewer.dispatch(.nextImage)
        viewer.dispatch(.nextImage)     // the second one is the end of the folder
        await wait("the end") { viewer.navCoalescer.isIdle }
        XCTAssertEqual(name(viewer), "2.jpg")
        XCTAssertNotNil(viewer.endOfFolderCue)
    }

    func testAPhotoThatCanNoLongerBeRead() async throws {
        let viewer = try await viewer(), url = dir.appendingPathComponent("2.jpg")
        defer { viewer.close() }
        viewer.folderWatcher?.stop()
        try Data("not a photo any more".utf8).write(to: url)
        viewer.handleFolderChange(FolderChange(modified: [url]), in: dir)
        await wait("the report") { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertTrue(viewer.contentRootForTesting.isShowingDecodeError)
        XCTAssertEqual(name(viewer), "2.jpg")
        try photo("2.jpg", 700)
        viewer.handleFolderChange(FolderChange(modified: [url]), in: dir)
        await wait("the new picture") { viewer.navCoalescer.isIdle && !viewer.isSettling && self.width(viewer) == 700 }
        XCTAssertFalse(viewer.contentRootForTesting.isShowingDecodeError)
    }

    /// ⌫ and ⌘Z in one go: the Trash is not undoable yet, so ⌘Z means the turn before. That must
    /// not write the photo again next to the one in the Trash.
    func testUndoOfATurnWhileThePhotoGoesToTheTrash() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        viewer.dispatch(.rotateRight)
        await viewer.waitForOrientationWrites()
        viewer.dispatch(.deleteToTrash)
        viewer.undoManagerForTesting.undo()
        await viewer.waitForPendingTrash()
        await viewer.waitForFileVersionSwap()
        XCTAssertEqual(names(in: dir), ["1.jpg", "3.jpg", "4.jpg"])
        XCTAssertEqual(viewer.contentRootForTesting.toastHost.content?.message, "Couldn't undo the change to “2.jpg”. It was moved to the Trash.")
        viewer.undoManagerForTesting.undo()
        await viewer.waitForPendingTrash()
        XCTAssertEqual(names(in: dir), ["1.jpg", "2.jpg", "3.jpg", "4.jpg"], "and the next one brings it back")
    }

    /// The folder was read, its files were looked at, and only then one gets another name.
    func testARenameInTheLastMomentOfAReading() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let new = try photo("5.jpg", 500), renamed = dir.appendingPathComponent("6.jpg")
        viewer.beforeInsertForTesting = {
            viewer.beforeInsertForTesting = nil
            try? FileManager.default.moveItem(at: new, to: renamed)
            viewer.handleFolderChange(FolderChange(renamed: [.init(from: new, to: renamed)]), in: self.dir)
        }
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("the end") { viewer.scansForTesting == 0 }
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent).sorted(), ["1.jpg", "2.jpg", "3.jpg", "4.jpg", "6.jpg"])
    }

    /// The reading was faster than the report of a rename: the photo is there once.
    func testAPhotoIsNotListedTwice() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let old = dir.appendingPathComponent("2.jpg"), renamed = dir.appendingPathComponent("6.jpg"), new = try photo("5.jpg", 500)
        try FileManager.default.moveItem(at: old, to: renamed)
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("the reading") { viewer.scansForTesting == 0 && viewer.groups.contains { $0.primary.lastPathComponent == "6.jpg" } }
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: old, to: renamed)]), in: dir)
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent).sorted(), ["1.jpg", "3.jpg", "4.jpg", "5.jpg", "6.jpg"])
        XCTAssertEqual(name(viewer), "6.jpg")
        XCTAssertEqual(viewer.displayedItem.flatMap { viewer.groups[$0.listIndex].primary.lastPathComponent }, "6.jpg")
        await wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertEqual(width(viewer), 200)
    }

    /// Added, and renamed before the folder was read: it is listed with its new name.
    func testAnAddedPhotoThatIsRenamedAtOnceIsListed() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let new = try photo("5.jpg", 500), renamed = dir.appendingPathComponent("6.jpg")
        viewer.afterScanForTesting = {
            viewer.afterScanForTesting = nil
            try? FileManager.default.moveItem(at: new, to: renamed)
            viewer.handleFolderChange(FolderChange(renamed: [.init(from: new, to: renamed)]), in: self.dir)
        }
        viewer.handleFolderChange(FolderChange(added: [new]), in: dir)
        await wait("6.jpg") { viewer.groups.contains { $0.primary.lastPathComponent == "6.jpg" } }
        XCTAssertFalse(viewer.groups.contains { $0.primary.lastPathComponent == "5.jpg" })
    }

    /// The RAW on the screen gets another content: that one is drawn, and it is no broken photo.
    func testTheRAWOnTheScreenIsChanged() async throws {
        for named in [true, false] {
            try newFolder()
            let jpeg = try photo("p.jpg", 200), raw = dir.appendingPathComponent("p.ORF"), other = try photo("q.jpg", 300)
            try FileManager.default.moveItem(at: try photo("raw.jpg", 400), to: raw)
            let viewer = ViewerWindow(groups: [ImageGroup(primary: jpeg, companions: [.init(url: raw, kind: .raw)]), ImageGroup(primary: other)],
                                      startIndex: 0, services: services())
            defer { viewer.close() }
            await wait("first photo") { viewer.navCoalescer.isIdle && self.width(viewer) == 200 }
            viewer.folderWatcher?.stop()
            viewer.toggleRAWFile()
            await wait("RAW") { viewer.navCoalescer.isIdle && self.width(viewer) == 400 }
            _ = try FileManager.default.replaceItemAt(raw, withItemAt: try photo(".new.jpg", 700))
            viewer.handleFolderChange(FolderChange(modified: [named ? raw : other]), in: dir)
            await wait("the report") { viewer.navCoalescer.isIdle && !viewer.isSettling }
            XCTAssertFalse(viewer.contentRootForTesting.isShowingDecodeError, "named \(named)")
            XCTAssertEqual(width(viewer), 700, "named \(named)")
            XCTAssertEqual(viewer.title, "p.ORF")
        }
    }

    /// The RAW on the screen is deleted: the JPEG of the pair comes.
    func testTheRAWOnTheScreenIsDeleted() async throws {
        let jpeg = try photo("p.jpg", 200), raw = dir.appendingPathComponent("p.ORF"), other = try photo("q.jpg", 300)
        try FileManager.default.moveItem(at: try photo("raw.jpg", 400), to: raw)
        let viewer = ViewerWindow(groups: [ImageGroup(primary: jpeg, companions: [.init(url: raw, kind: .raw)]), ImageGroup(primary: other)],
                                  startIndex: 0, services: services())
        defer { viewer.close() }
        await wait("first photo") { viewer.navCoalescer.isIdle && self.width(viewer) == 200 }
        viewer.toggleRAWFile()
        await wait("RAW") { viewer.navCoalescer.isIdle && self.width(viewer) == 400 }
        try FileManager.default.removeItem(at: raw)
        viewer.handleFolderChange(FolderChange(removed: [raw]), in: dir)
        XCTAssertEqual(viewer.displayedItem?.shownURL, raw, "still the picture of the RAW")
        await wait("JPEG") { viewer.navCoalescer.isIdle && self.width(viewer) == 200 }
        XCTAssertEqual(viewer.title, "p.jpg")
        XCTAssertFalse(viewer.contentRootForTesting.editBlockedByRAW)
        XCTAssertFalse(viewer.hasRAWCompanionShown)
    }

    /// The list came without the shown photo: its name stays until another
    /// picture is there, and that one gets the window's place.
    func testAPhotoThatIsNotInTheListKeepsItsNameUntilTheNextPicture() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        var changed = false
        _ = viewer.applyRemovals([dir.appendingPathComponent("2.jpg")], changed: &changed)
        viewer.syncListKeepingDisplayed()
        XCTAssertTrue(changed)
        XCTAssertEqual(name(viewer), "2.jpg", "no other name on this picture")
        XCTAssertEqual(width(viewer), 200)
        await wait("another picture") { viewer.navCoalescer.isIdle && self.width(viewer) != 200 }
        XCTAssertEqual(name(viewer), "\(width(viewer) / 100).jpg")
        XCTAssertNotEqual(name(viewer), "2.jpg")
    }

    /// → is pressed, and the photo it goes to is deleted before it is there.
    func testTheNextPhotoIsDeletedWhileItLoads() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        await underWay(viewer)
        let next = dir.appendingPathComponent("3.jpg")
        try FileManager.default.removeItem(at: next)
        viewer.handleFolderChange(FolderChange(removed: [next]), in: dir)
        XCTAssertEqual(name(viewer), "\(width(viewer) / 100).jpg")
        await wait { viewer.navCoalescer.isIdle }
        XCTAssertEqual(name(viewer), "\(width(viewer) / 100).jpg")
        XCTAssertNotEqual(name(viewer), "3.jpg")
        XCTAssertFalse(viewer.contentRootForTesting.isShowingDecodeError)
    }

    /// ⌥R, then something else in the folder changes: it is still the RAW.
    func testTheRAWStaysTheRAW() async throws {
        let jpeg = try photo("p.jpg", 200), raw = dir.appendingPathComponent("p.ORF"), other = try photo("q.jpg", 300)
        try FileManager.default.moveItem(at: try photo("raw.jpg", 400), to: raw)
        let viewer = ViewerWindow(groups: [ImageGroup(primary: jpeg, companions: [.init(url: raw, kind: .raw)]), ImageGroup(primary: other)],
                                  startIndex: 0, services: services())
        defer { viewer.close() }
        await wait("first photo") { viewer.navCoalescer.isIdle && self.width(viewer) == 200 }
        viewer.toggleRAWFile()
        await wait("RAW") { viewer.navCoalescer.isIdle && viewer.displayedItem?.isRAWShown == true }
        try FileManager.default.removeItem(at: other)
        viewer.handleFolderChange(FolderChange(removed: [other]), in: dir)
        XCTAssertEqual(viewer.displayedItem?.shownURL, raw)
        XCTAssertEqual(viewer.title, "p.ORF")
        XCTAssertTrue(viewer.positionMarks(for: 0).rawShown)
        // Its new name goes along, too.
        let renamed = dir.appendingPathComponent("r.ORF")
        try FileManager.default.moveItem(at: raw, to: renamed)
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: raw, to: renamed)]), in: dir)
        XCTAssertEqual(viewer.displayedItem?.shownURL, renamed)
        await wait { viewer.navCoalescer.isIdle }
        viewer.toggleRAWFile()   // once is enough to get back
        await wait("JPEG") { viewer.navCoalescer.isIdle && viewer.displayedItem?.isRAWShown == false }
        XCTAssertEqual(width(viewer), 200)
    }

    /// The large picture at a zoom has its own time, and only while it is there.
    func testTheLargePictureKnowsWhenItWasRead() async throws {
        let viewer = try await viewer()
        defer { viewer.close() }
        let content = viewer.contentRootForTesting, view = viewer.imageViewForTesting, own = content.pictureReadAt
        content.largeReadAt = .now
        XCTAssertEqual(content.pictureReadAt, own)
        view.zoom = 4
        view.swapInFullResolution(SaveFlowTests.image(width: 800, height: 320), prepared: nil, resourceLease: nil, imageIsLazy: false, sourceID: view.sourceID)
        XCTAssertTrue(view.isShowingFullResolution)
        XCTAssertEqual(content.pictureReadAt, content.largeReadAt)
        view.dropFullResolution()
        XCTAssertEqual(content.pictureReadAt, own)
    }

    /// Read at the zoom, so later than the picture it covers. In both windows.
    func testTheLargePictureBringsItsTime() async throws {
        let urls = try [photo("a.jpg", 7000), photo("b.jpg", 7000)]
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        defer { viewer.close() }
        await wait("first photo") { viewer.navCoalescer.isIdle && viewer.imageViewForTesting.image != nil && viewer.imageViewForTesting.sourcePixelSize != nil }
        let own = viewer.contentRootForTesting.pictureReadAt
        viewer.contentRootForTesting.largeReadAt = own
        viewer.imageViewForTesting.zoomToActual()
        await wait("large picture") { viewer.requestFullResolutionIfNeeded(); return viewer.imageViewForTesting.isShowingFullResolution }
        XCTAssertTrue(viewer.contentRootForTesting.pictureReadAt.moment > own.moment)

        let window = await compare(urls), pane = window.panes[0]
        await wait("pane") { pane.loadedURL == urls[0] && pane.view.imageView.sourcePixelSize != nil }
        let before = pane.readAt
        pane.view.imageView.zoomToActual()
        await wait("large picture") { window.requestFullResolutionIfNeeded(pane); return pane.view.imageView.isShowingFullResolution }
        XCTAssertTrue(pane.readAt.moment > before.moment)
    }

    // MARK: Compare

    private func compare(_ urls: [URL]) async -> CompareWindow {
        let window = CompareWindow.open(CompareRequest(list: urls.map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                        services: services(), origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        window.fileOps = ops()
        await wait("panes") { window.panes[1].view.imageView.image != nil }
        return window
    }

    /// The keys of a pane are about its picture, not about the one that loads.
    func testCompareActsOnThePaintedPhoto() async throws {
        let urls = try (1...4).map { try photo("\($0).jpg", $0 * 100) }, window = await compare(urls)
        await wait("first pane") { window.panes[0].loadedURL == urls[0] }
        window.trashFocused()
        window.trashFocused()   // the next photo is not there yet
        await window.waitForPendingTrash()
        XCTAssertEqual(names(in: trash), ["1.jpg"])
    }

    func testCompareTurnsThePaintedPhoto() async throws {
        let urls = try (1...4).map { try photo("\($0).jpg", $0 * 100) }, window = await compare(urls)
        await wait("pane") { window.panes.allSatisfy { pane in pane.loadedURL == window.list[pane.index].primary } }
        window.focus(try XCTUnwrap(window.panes.firstIndex { $0 !== window.referencePane }))   // the other one is kept
        let shown = try XCTUnwrap(window.focusedPane?.loadedURL?.lastPathComponent)
        window.step(1, allPanes: false)
        XCTAssertNotEqual(window.focusedPane.map { window.list[$0.index].primary.lastPathComponent }, shown)
        XCTAssertEqual(window.focusedPane?.loadedURL?.lastPathComponent, shown, "still the old picture")
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), [], "nothing that is not on the screen")
        await wait("pane") { window.panes.allSatisfy { pane in pane.loadedURL == window.list[pane.index].primary } }
        window.rotateFocused(.rotate(quarters: 1))
        await window.waitForOrientationWrites()
        XCTAssertEqual(turned(dir), [try XCTUnwrap(window.focusedPane?.loadedURL?.lastPathComponent)])
    }

    /// A photo that can't be read has no picture, and can go all the same.
    func testCompareTrashesAPhotoThatCannotBeRead() async throws {
        let broken = dir.appendingPathComponent("0.jpg")
        try Data("not a photo".utf8).write(to: broken)
        let window = await compare([broken] + (try (1...3).map { try photo("\($0).jpg", $0 * 100) }))
        await wait("error") { window.panes[0].view.isShowingError }
        window.trashFocused()
        await window.waitForPendingTrash()
        XCTAssertEqual(names(in: trash), ["0.jpg"])
    }

    /// Just opened, or after a photo that can't be read: nothing of the next one is on the screen yet.
    func testCompareTouchesNothingBeforeItIsSeen() async throws {
        let broken = dir.appendingPathComponent("0.jpg")
        try Data("not a photo".utf8).write(to: broken)
        let urls = try [broken] + (1...3).map { try photo("\($0).jpg", $0 * 100) }
        func keys(_ window: CompareWindow) async -> [Int] {
            window.trashFocused()
            window.rate(5, allPanes: false)
            window.toggleFlag(allPanes: false)
            await window.waitForPendingTrash()
            await window.waitForCullingWrites()
            let records = await window.services.metadataStore.records(for: urls)
            return urls.map { (records[$0]?.rating ?? 0) + (records[$0]?.flagged == true ? 10 : 0) }
        }
        let fresh = CompareWindow.open(CompareRequest(list: urls.dropFirst().map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                       services: services(), origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        fresh.fileOps = ops()
        var marks = await keys(fresh)
        XCTAssertEqual(marks, [0, 0, 0, 0], "just opened")
        XCTAssertEqual(names(in: trash), [], "just opened")
        fresh.close()

        let window = await compare(urls)
        await wait("error") { window.panes[0].view.isShowingError }
        window.focus(0)
        window.rate(3, allPanes: false)     // the pane names it: that is seen
        await window.waitForCullingWrites()
        window.trashFocused()
        marks = await keys(window)          // the next one loads
        XCTAssertEqual(marks, [3, 0, 0, 0], "after the unreadable one")
        XCTAssertEqual(names(in: trash), ["0.jpg"])
        await wait("next photo") { window.focusedPane.map { $0.loadedURL == window.list[$0.index].primary } == true }
        window.rate(4, allPanes: false)
        await window.waitForCullingWrites()
        let shown = try XCTUnwrap(window.focusedPane?.loadedURL)
        let rating = await window.services.metadataStore.records(for: [shown])[shown]?.rating
        XCTAssertEqual(rating, 4)
    }
}

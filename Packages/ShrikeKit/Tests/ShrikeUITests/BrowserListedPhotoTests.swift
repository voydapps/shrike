//
//  BrowserListedPhotoTests.swift
//  ShrikeUITests
//
//  Rotate, Flip and Delete in the Browser are about the photo that is listed.
//  Another photo that got its name meanwhile stays as it is, and an ordinary
//  turn or Delete is never refused. No window is shown.
//

import XCTest
import AppKit
import ImageIO
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class BrowserListedPhotoTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var trash: URL!
    private var store: BackupStore!
    /// One for every window and rating write of a test, as the app has one: two connections to one database can
    /// refuse each other's commit as "locked". The database is the test's own, so no earlier test is at it.
    private var services: ShrikeServices!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("listed-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        target = root.appendingPathComponent("Selects", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, target!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        // Not under `root`: a closed window can still be reading when the test ends.
        let own = TestScratch.directory.appendingPathComponent("listed-services-\(UUID().uuidString)", isDirectory: true)
        services = .makeDefault(storagePaths: .init(applicationSupport: own, caches: own, fallbackDirectory: own))
        services.backupStore = store
        ViewerWindow.orientationWriteDelay = .seconds(120)   // only an early write turns a file
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        try? FileManager.default.removeItem(at: root)
        services = nil
    }

    private func ops() -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
    }

    /// A Browser that hears nothing of its folder, as on a network share without reports.
    private func opened(_ folder: URL? = nil, count: Int) async -> BrowserWindowController {
        let browser = BrowserWindowController(services: services, initialFolder: folder ?? dir)
        browser.fileOps = ops()
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        await wait { browser.contentController.visibleItems.count == count }
        browser.stopWatching()
        return browser
    }

    private func wait(_ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while await !condition() {
            if Date() > deadline { return XCTFail("waited too long") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @discardableResult
    private func photo(_ name: String, in folder: URL? = nil, _ width: Int = 64, _ height: Int = 48) throws -> URL {
        let url = (folder ?? dir).appendingPathComponent(name)
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: width, height: height), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return url
    }

    /// "a.jpg:1 b.jpg:6": every photo of a folder with its orientation.
    private func turns(_ folder: URL? = nil) -> String {
        let folder = folder ?? dir!
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        return names.map { name in
            let source = CGImageSourceCreateWithURL(folder.appendingPathComponent(name) as CFURL, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) } as? [CFString: Any]
            return "\(name):\(properties?[kCGImagePropertyOrientation] as? Int ?? 1)"
        }.joined(separator: " ")
    }

    private func content(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    private func clear() throws {
        for folder in [dir!, target!, trash!] {
            for name in try FileManager.default.contentsOfDirectory(atPath: folder.path) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
        }
    }

    private func select(_ browser: BrowserWindowController, _ names: String...) {
        let urls = browser.contentController.visibleItems.map(\.url).filter { names.contains($0.lastPathComponent) }
        XCTAssertEqual(urls.count, names.count)
        XCTAssertTrue(browser.contentController.select(urls: urls))
    }

    /// Rotate Right or Delete on the selection. Returns what the window says.
    private func press(_ browser: BrowserWindowController, deletes: Bool) async -> String? {
        browser.toastHost.dismiss()
        if deletes { browser.trash(browser.contentController.selectedItems) } else { browser.perform(.rotateRight) }
        await browser.waitForOrientationWrites()
        await browser.waitForPendingTrash()
        return browser.toastHost.content?.message
    }

    private static func refused(_ name: String, deletes: Bool) -> String {
        deletes ? "Couldn't move “\(name)” to the Trash — it was moved or changed meanwhile." : "Couldn't rotate “\(name)”. It was moved or changed meanwhile."
    }

    /// Another program puts another photo at the name.
    private func swap(_ url: URL) throws {
        try FileManager.default.removeItem(at: url)
        try photo(url.lastPathComponent, in: url.deletingLastPathComponent(), 90, 30)
    }

    private func trashed() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: trash.path).map { String($0.dropFirst(37)) }.sorted() }

    // MARK: Another photo has the name

    /// No report of the folder comes. The press is refused, the folder is listed again, and the next press is right.
    func testAPhotoThatAnotherProgramPutThereStays() async throws {
        for deletes in [false, true] {
            let b = try photo("b.jpg"), browser = await opened(count: 1)
            defer { browser.close() }
            select(browser, "b.jpg")
            try swap(b)
            let other = content(b), listedAt = browser.listedAt
            let toast = await press(browser, deletes: deletes)
            XCTAssertEqual(content(b), other, "deletes \(deletes)")
            XCTAssertEqual(toast, Self.refused("b.jpg", deletes: deletes))
            await wait { browser.listedAt > listedAt }
            XCTAssertEqual(browser.contentController.selectedItems.map(\.url.lastPathComponent), ["b.jpg"], "the selection stays")
            let next = await press(browser, deletes: deletes)
            XCTAssertEqual(turns(), deletes ? "" : "b.jpg:6", next ?? "-")
            try clear()
        }
    }

    /// The others of the selection are turned or go, in one step.
    func testOfASelectionOnlyTheOtherPhotoStays() async throws {
        for deletes in [false, true] {
            for name in ["a.jpg", "b.jpg", "c.jpg", "d.jpg"] { try photo(name) }
            let browser = await opened(count: 4), b = dir.appendingPathComponent("b.jpg"), d = dir.appendingPathComponent("d.jpg")
            defer { browser.close() }
            select(browser, "a.jpg", "b.jpg", "c.jpg")
            try swap(b)
            let other = content(b)
            let toast = await press(browser, deletes: deletes)
            XCTAssertEqual(content(b), other)
            XCTAssertEqual(turns(), deletes ? "b.jpg:1 d.jpg:1" : "a.jpg:6 b.jpg:1 c.jpg:6 d.jpg:1")
            XCTAssertEqual(toast, deletes ? "Moved 2 items to the Trash. " + Self.refused("b.jpg", deletes: true) : Self.refused("b.jpg", deletes: false))
            browser.window?.undoManager?.undo()
            await browser.waitForOrientationWrites()
            await browser.waitForPendingTrash()
            XCTAssertEqual(turns(), "a.jpg:1 b.jpg:1 c.jpg:1 d.jpg:1", "one undo step")
            XCTAssertEqual(content(b), other)
            // Two, and then all of them.
            let listedAt = browser.listedAt
            browser.reloadCurrentFolder()
            await wait { browser.listedAt > listedAt && browser.contentController.visibleItems.count == 4 }
            browser.stopWatching()
            browser.contentController.selectAll()
            for url in [b, d] { try swap(url) }
            let two = await press(browser, deletes: deletes)
            XCTAssertEqual(turns(), deletes ? "b.jpg:1 d.jpg:1" : "a.jpg:6 b.jpg:1 c.jpg:6 d.jpg:1")
            XCTAssertEqual(two, deletes ? "Moved 2 items to the Trash. Couldn't move “b.jpg” and “d.jpg” to the Trash — it was moved or changed meanwhile."
                           : "2 of 4 photos weren't rotated. " + Self.refused("b.jpg", deletes: false))
            try clear()
        }
    }

    func testWhenAllAreOtherPhotosNothingMoves() async throws {
        let urls = try ["a.jpg", "b.jpg"].map { try photo($0) }, browser = await opened(count: 2)
        defer { browser.close() }
        browser.contentController.selectAll()
        for url in urls { try swap(url) }
        let toast = await press(browser, deletes: true)
        XCTAssertEqual(turns(), "a.jpg:1 b.jpg:1")
        XCTAssertEqual(toast, "Couldn't move “a.jpg” and “b.jpg” to the Trash — it was moved or changed meanwhile.")
        XCTAssertNotEqual(browser.window?.undoManager?.canUndo, true)
    }

    /// Photos that are gone: as always.
    func testAPhotoThatIsGoneIsSaidToBeGone() async throws {
        let a = try photo("a.jpg"), browser = await opened(count: 1)
        defer { browser.close() }
        select(browser, "a.jpg")
        try FileManager.default.removeItem(at: a)
        let toast = await press(browser, deletes: true)
        XCTAssertEqual(toast, FileActionCopy.trashFailed(ImageGroup(primary: a), error: FileOpsError.notFound(a)))
    }

    /// A Replace by another window: a Copy, in the moment before anybody hears of it (it holds nobody up) and
    /// after it, and a Move, which the press waits for. The new photo was edited before, and with a Move its
    /// backups come with it: that a photo has backups says nothing.
    func testAPhotoThatShrikeReplacedStays() async throws {
        defer { OrientationWrites.noteDelayForTesting = nil }
        for (verb, isNoted) in [(FileVerb.copy, false), (.copy, true), (.move, true)] {
            for deletes in [false, true] {
                let what = "\(verb) noted \(isNoted) deletes \(deletes)", new = try photo("b.jpg", 80, 20), there = try photo("b.jpg", in: target)
                _ = try await LosslessRotator(backupStore: store).rotate(url: new, quarters: 1)
                let stale = await opened(target, count: 1), mover = await opened(count: 1)
                defer { stale.close(); mover.close() }
                select(stale, "b.jpg")
                mover.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
                OrientationWrites.noteDelayForTesting = isNoted ? nil : .seconds(1)
                let edited = content(new), started = ReadMoment.now
                mover.transfer(verb, [ImageGroup(primary: new)], to: target)
                if isNoted { await mover.waitForPendingFileWork() } else {
                    await wait { self.content(there) == edited }
                    XCTAssertFalse(OrientationWrites.hasLeft(there, since: started), "nobody has heard of it")
                }
                let toast = await press(stale, deletes: deletes)
                XCTAssertEqual(content(there), edited, what)
                XCTAssertEqual(toast, Self.refused("b.jpg", deletes: deletes), what)
                await mover.waitForPendingFileWork()
                try clear()
            }
        }
    }

    /// The same in the Finder: the photo with the backups comes back to its own name, over the listed one.
    func testAnEditedPhotoThatComesBackOverTheListedOneStays() async throws {
        for deletes in [false, true] {
            let b = try photo("b.jpg"), away = target.appendingPathComponent("b.jpg")
            _ = try await LosslessRotator(backupStore: store).rotate(url: b, quarters: 1)
            try FileManager.default.moveItem(at: b, to: away)
            try photo("b.jpg", 80, 20)
            let browser = await opened(count: 1)
            defer { browser.close() }
            select(browser, "b.jpg")
            try FileManager.default.removeItem(at: b)
            try FileManager.default.moveItem(at: away, to: b)
            let other = content(b), hasBackup = await store.availability(for: b).latestDate != nil
            XCTAssertTrue(hasBackup)
            let toast = await press(browser, deletes: deletes)
            XCTAssertEqual(content(b), other, "deletes \(deletes)")
            XCTAssertEqual(toast, Self.refused("b.jpg", deletes: deletes))
            try clear()
        }
    }

    /// The check is passed, and then the work waits while a Replace is at the files.
    func testAPhotoThatIsReplacedWhileTheWorkWaitsForItsTurnStays() async throws {
        for deletes in [false, true] {
            let b = try photo("b.jpg"), browser = await opened(count: 1)
            defer { browser.close() }
            select(browser, "b.jpg")
            await FileWorkGate.shared.enter(.copy)
            let pressed = Task { await self.press(browser, deletes: deletes) }
            if !deletes { await wait { browser.pendingOrientation != nil || FileWorkGate.shared.waitingCount > 0 } }
            await wait { FileWorkGate.shared.waitingCount > 0 }
            try swap(b)
            let other = content(b)
            FileWorkGate.shared.leave()
            let toast = await pressed.value
            XCTAssertEqual(content(b), other, "deletes \(deletes)")
            XCTAssertTrue(toast?.hasPrefix(deletes ? "Couldn't move “b.jpg”" : "Couldn't rotate “b.jpg”.") == true, toast ?? "silence")
            try clear()
        }
    }

    /// Between the look at the file and the write.
    func testAPhotoThatIsReplacedRightBeforeTheWriteStays() async throws {
        let b = try photo("b.jpg"), store = store!
        let seen = OrientationWrites.Seen(at: .now, isPicture: false, stamp: FileContentStamp.read(b))
        var other: Data?, said: OrientationWrites.Turned?
        await OrientationWrites.rotate([b], owner: nil) { entry in
            said = await OrientationWrites.turn(b, [.rotate(quarters: 1)], seen: seen, with: LosslessRotator(backupStore: store), in: entry) {
                try? self.swap($0)
                other = self.content($0)
            }
        }.value
        XCTAssertNotNil(other)
        XCTAssertEqual(content(b), other)
        guard case .failed(let error)? = said else { return XCTFail("turned") }
        XCTAssertEqual(error as? LosslessRotateError, .changedMeanwhile)
    }

    /// A disk without a Trash: the question is not about a photo that is not listed, and that one is never deleted.
    func testTheQuestionToDeleteForGoodIsNotAboutAnotherPhoto() async throws {
        for swapsAtTheTrash in [false, true] {
            let a = try photo("a.jpg"), b = try photo("b.jpg"), browser = await opened(count: 2)
            defer { browser.close() }
            browser.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
                // The last moment: the disk has said that it has no Trash.
                if swapsAtTheTrash, url.lastPathComponent == "b.jpg" { try FileManager.default.removeItem(at: url); try Data("another one".utf8).write(to: url) }
                throw FileOpsError.noTrash(volumeName: "NAS", url: url)
            })
            browser.contentController.selectAll()
            if !swapsAtTheTrash { try swap(b) }
            var asked: [String] = []
            browser.alertResponderForTesting = { asked.append($0); return 0 }
            let toast = await press(browser, deletes: true)
            XCTAssertNil(content(a), "it was listed, and the answer was Delete")
            XCTAssertNotNil(content(b))
            XCTAssertEqual(asked.count, 1)
            if !swapsAtTheTrash {
                XCTAssertEqual(asked.first, FileActionCopy.noTrashDelete([ImageGroup(primary: a)]).message)
                XCTAssertEqual(toast, Self.refused("b.jpg", deletes: true))
            }
            try clear()
        }
    }

    /// The JPEG says which photo it is, as in the viewer: with another RAW beside it both go, and come back.
    func testOfAPairTheJPEGCounts() async throws {
        let raw = dir.appendingPathComponent("a.ORF")
        for swapsRAW in [true, false] {
            let a = try photo("a.jpg")
            try Data("raw".utf8).write(to: raw)
            let browser = await opened(count: 1)
            defer { browser.close() }
            select(browser, "a.jpg")
            if swapsRAW { try Data("another raw".utf8).write(to: raw) } else { try swap(a) }
            _ = await press(browser, deletes: true)
            XCTAssertEqual(try trashed(), swapsRAW ? ["a.ORF", "a.jpg"] : [])
            try clear()
        }
    }

    // MARK: Never refused

    /// Each of these leaves the photo the photo that is listed, and no report has come.
    func testAnOrdinaryTurnOrDeleteIsNeverRefused() async throws {
        let store = store!, rotator = LosslessRotator(backupStore: store), ratings = services.metadataStore
        func batch(_ a: URL, undoes: Bool = false) async throws {
            let runner = BatchRunner(fileOps: ops(), backups: store)
            var result: BatchResult?
            for plan in [BatchPlan(items: [ImageGroup(primary: a)], rotate: 1, output: .inPlace),
                         BatchPlan(items: [ImageGroup(primary: a)], recipe: [.rotate90(quarters: 1)], output: .inPlace)] {
                for try await progress in runner.run(plan) { result = progress.result ?? result }
                XCTAssertEqual(result?.items.first?.isDone, true)
            }
            if undoes { _ = try await runner.undo(try XCTUnwrap(result)) }
        }
        func inAnotherBrowser(_ step: @MainActor (BrowserWindowController) async throws -> Void) async throws {
            let other = await opened(count: 1)
            defer { other.close() }
            select(other, "a.jpg")
            try await step(other)
        }
        func turn(_ other: BrowserWindowController) async { _ = await press(other, deletes: false) }
        let cases: [(String, @MainActor (URL, BrowserWindowController) async throws -> Void)] = [
            ("nothing", { _, _ in }),
            ("rated and flagged", { a, _ in try await ratings.setRating(4, for: a); try await ratings.setFlag(true, for: a) }),
            ("tagged", { a, _ in try (a as NSURL).setResourceValue(["Red"], forKey: .tagNamesKey) }),
            ("turned in another Browser", { _, _ in try await inAnotherBrowser { await turn($0) } }),
            ("turned, undone, again, turned", { _, _ in
                try await inAnotherBrowser {
                    await turn($0)
                    $0.window?.undoManager?.undo()
                    await $0.waitForOrientationWrites()
                    $0.window?.undoManager?.redo()
                    await $0.waitForOrientationWrites()
                    await turn($0)
                }
            }),
            ("turned and undone", { _, _ in
                try await inAnotherBrowser {
                    await turn($0)
                    $0.window?.undoManager?.undo()
                    await $0.waitForOrientationWrites()
                }
            }),
            ("reverted", { a, _ in
                try await inAnotherBrowser {
                    await turn($0)
                    $0.alertResponderForTesting = { _ in 1 }
                    let other = $0
                    await self.wait { other.canPerform(.revertToOriginal) }
                    $0.perform(.revertToOriginal)
                    await $0.revertTask?.value
                }
            }),
            ("saved in a viewer", { a, _ in try await self.save(a) }),
            ("saved, then turned", { a, _ in try await self.save(a); try await inAnotherBrowser { await turn($0) } }),
            ("written twice by a Batch", { a, _ in try await batch(a) }),
            ("written by a Batch and undone", { a, _ in try await batch(a, undoes: true) }),
            ("written by a Batch, then turned", { a, _ in try await batch(a); try await inAnotherBrowser { await turn($0) } }),
            ("turned, then written by a Batch", { a, _ in try await inAnotherBrowser { await turn($0) }; try await batch(a) }),
            ("turned here just before", { _, browser in browser.perform(.rotateRight); browser.flushPendingOrientation() }),
            ("turned here, and the turn waits", { _, browser in browser.perform(.rotateRight) }),
            ("to the Trash and back", { _, _ in
                try await inAnotherBrowser {
                    _ = await self.press($0, deletes: true)
                    $0.window?.undoManager?.undo()
                    await $0.waitForPendingTrash()
                }
            }),
            ("renamed and back", { a, _ in
                try await inAnotherBrowser {
                    $0.rename(ImageGroup(primary: a), to: "x", registerUndo: true)
                    await $0.waitForPendingFileWork()
                    $0.window?.undoManager?.undo()
                    await $0.waitForPendingFileWork()
                }
            }),
            ("moved in a turn of the real file", { a, _ in _ = try await rotator.rotate(url: a, quarters: 1) }),
        ]
        let linked = root.appendingPathComponent("Link"), link = linked.appendingPathComponent("Photos", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: root)
        for (what, step) in cases {
            for (deletes, folder) in [(false, dir!), (true, dir!), (false, link), (true, link)] {
                let a = try photo("a.jpg"), browser = await opened(folder, count: 1), name = "\(what), deletes \(deletes), linked \(folder == link)"
                defer { browser.close() }
                select(browser, "a.jpg")
                do { try await step(a, browser) } catch { XCTFail("\(name): \(String(reflecting: error)) \(type(of: error))"); continue }
                await browser.waitForPendingTrash()
                let before = content(a), toast = await press(browser, deletes: deletes)
                XCTAssertNotNil(before, name)
                if deletes { XCTAssertNil(content(a), "\(name): \(toast ?? "-")") } else {
                    XCTAssertNotEqual(content(a), before, "\(name): \(toast ?? "-")")
                    // (The sidebar can say meanwhile that it can't read the link.)
                    XCTAssertNotEqual(toast?.hasPrefix("Couldn't rotate"), true, name)
                }
                try clear()
            }
        }
    }

    /// Saved in edit mode in a viewer.
    private func save(_ url: URL) async throws {
        let editor = ViewerWindow(groups: [ImageGroup(primary: url)], startIndex: 0, services: services)
        defer { editor.close() }
        await wait { editor.navCoalescer.isIdle && editor.displayedItem?.group.primary == url && editor.imageViewForTesting.showsPhotoNotStandIn }
        editor.alertResponderForTesting = { XCTFail($0); return 0 }
        editor.contentRootForTesting.enterEditMode(image: SaveFlowTests.image(), url: url, landOn: .rotate)
        editor.contentRootForTesting.editModeController.appendSnapped90(quarters: 1)
        let recipe = try XCTUnwrap(editor.contentRootForTesting.editModeController.recipe)
        await wait { await !recipe.operations.isEmpty }
        let done = await editor.saveEditedFile(asPanel: false)
        XCTAssertTrue(done)
    }

    /// More photos than were remembered once, turned again at once and in a Browser that heard of nothing.
    func testSixHundredPhotosTurnedAgain() async throws {
        let first = try Data(contentsOf: photo("p0.jpg"))
        for i in 1..<600 { try first.write(to: dir.appendingPathComponent("p\(i).jpg")) }
        let browser = await opened(count: 600), other = await opened(count: 600)
        defer { browser.close(); other.close() }
        for one in [browser, other] { one.contentController.selectAll() }
        for _ in 0..<2 { browser.perform(.rotateRight); browser.flushPendingOrientation() }
        await browser.waitForOrientationWrites()
        XCTAssertNil(browser.toastHost.content?.message)
        let toast = await press(other, deletes: false)
        XCTAssertNil(toast)
        XCTAssertEqual(Set(turns().split(separator: " ").map { $0.suffix(2) }), [":8"])
    }

    /// Presses within half a second are still one write.
    func testPressesJoin() async throws {
        let a = try photo("a.jpg"), browser = await opened(count: 1)
        defer { browser.close() }
        select(browser, "a.jpg")
        for _ in 0..<3 { browser.perform(.rotateRight) }
        XCTAssertEqual(browser.pendingOrientation?.ops.count, 3)
        await browser.waitForOrientationWrites()
        XCTAssertEqual(turns(), "a.jpg:8")
        let records = await store.records(for: a)
        XCTAssertEqual(records.count, 1)
    }

    /// Moved or renamed by Shrike, turned through its old name. Also on a disk that keeps dates to 2 s, whatever
    /// the difference: Shrike knows the file before and after its own move.
    func testAMovedPhotoIsStillFollowed() async throws {
        let a = try photo("a.jpg"), stale = await opened(count: 1), mover = await opened(count: 1)
        defer { stale.close(); mover.close() }
        select(stale, "a.jpg")
        mover.rename(ImageGroup(primary: a), to: "x", registerUndo: true)
        mover.transfer(.move, [ImageGroup(primary: dir.appendingPathComponent("x.jpg"))], to: target)
        await mover.waitForPendingFileWork()
        let toast = await press(stale, deletes: false)
        XCTAssertEqual(turns(target), "x.jpg:6", toast ?? "-")
        try clear()
        for undoes in [false, true] {
            // Renamed first: the old Browser is two names behind.
            let b = try photo("b.jpg"), browser = await opened(count: 1), mover = await opened(count: 1)
            defer { browser.close(); mover.close() }
            mover.fileOps = toAnotherDisk()
            select(browser, "b.jpg")
            mover.rename(ImageGroup(primary: b), to: "y", registerUndo: false)
            mover.transfer(.move, [ImageGroup(primary: dir.appendingPathComponent("y.jpg"))], to: target)
            await mover.waitForPendingFileWork()
            let date = try XCTUnwrap(FileStamp(of: target.appendingPathComponent("y.jpg")))
            XCTAssertEqual([date.modifiedSeconds % 2, date.modifiedNanoseconds], [0, 0], "the date is rounded")
            if undoes {
                // Back with the rounded date.
                let old = await opened(target, count: 1), y = dir.appendingPathComponent("y.jpg")
                defer { old.close() }
                select(old, "y.jpg")
                mover.window?.undoManager?.undo()
                await mover.waitForPendingFileWork()
                XCTAssertNotNil(content(y))
                let toast = await press(old, deletes: false)
                XCTAssertEqual(turns(), "y.jpg:6", toast ?? "-")
            } else {
                let toast = await press(browser, deletes: false)
                XCTAssertEqual(turns(target), "y.jpg:6", toast ?? "-")
            }
            try clear()
        }
    }

    /// The next photo of a burst (same size, one second later) got the name, and Shrike took that one to such a disk.
    func testTheNextPhotoOfABurstIsNotFollowedToADiskThatRoundsDates() async throws {
        let a = try photo("a.jpg"), there = target.appendingPathComponent("a.jpg")
        var one = try XCTUnwrap(content(a)), two = one
        one.append(1); two.append(2)
        try write(one, to: a, second: 1_700_000_000)
        let stale = await opened(count: 1)
        defer { stale.close() }
        select(stale, "a.jpg")
        try write(two, to: a, second: 1_700_000_001)
        let mover = await opened(count: 1)
        defer { mover.close() }
        mover.fileOps = toAnotherDisk()
        mover.transfer(.move, [ImageGroup(primary: a)], to: target)
        await mover.waitForPendingFileWork()
        let toast = await press(stale, deletes: false)
        XCTAssertEqual(content(there), two, "another photo was turned: \(toast ?? "-")")
    }

    private func write(_ data: Data, to url: URL, second: Int) throws {
        try? FileManager.default.removeItem(at: url)
        try data.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(second))], ofItemAtPath: url.path)
    }

    /// A move is a copy and a delete, and the new disk keeps dates to 2 s.
    private func toAnotherDisk() -> FileOps {
        FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "FAT", url: $0) }, copyFile: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            let date = Int(FileStamp(of: from)?.modifiedSeconds ?? 0), even = timespec(tv_sec: date + date % 2, tv_nsec: 0)
            var both = [even, even]
            utimensat(AT_FDCWD, to.path, &both, 0)
        }, sameVolume: { _, _ in false })
    }

    /// Capitals and accents written in another way lead to the same photo.
    func testOtherSpellings() async throws {
        let a = try photo("Café.jpg")
        for spelled in ["CAFÉ.JPG", "Cafe\u{301}.jpg"] {
            let browser = await opened(count: 1)
            defer { browser.close() }
            browser.contentController.selectAll()
            _ = try await LosslessRotator(backupStore: store).rotate(url: a, quarters: 1)
            await OrientationWrites.rotate([dir.appendingPathComponent(spelled)], owner: nil) { [store, dir] entry in
                _ = await OrientationWrites.turn(dir!.appendingPathComponent(spelled), [.rotate(quarters: 1)], seen: .init(at: .now, isPicture: true),
                                                 with: LosslessRotator(backupStore: store!), in: entry) { _ in }
            }.value
            let before = content(a), toast = await press(browser, deletes: false)
            XCTAssertNil(toast, spelled)
            XCTAssertNotEqual(content(a), before, spelled)
        }
    }

    // MARK: What the list says of a file

    /// The size and date of the list are those of the file, by every way a photo gets into it.
    func testTheListAgreesWithTheFile() async throws {
        var times: [(Int, Int)] = [(0, 0), (0, 1), (-1, 999_999_999), (-2_000_000_000, 123_456_789), (978_307_199, 999_999_500), (978_307_200, 0), (978_307_200, 499),
                                   (4_102_444_800, 1), (32_503_680_000, 987_654_321), (1_700_000_000, 0), (1_700_000_000, 500), (1_700_000_000, 1500)]
        for i in 0..<3000 { times.append((-1_000_000_000 + i * 1_286_413, (i * 7_919_477 + 500) % 1_000_000_000)) }
        for (i, time) in times.enumerated() {
            let url = dir.appendingPathComponent("p\(i).jpg")
            try Data(count: i % 7).write(to: url)
            var both = [timespec(tv_sec: time.0, tv_nsec: time.1), timespec(tv_sec: time.0, tv_nsec: time.1)]
            XCTAssertEqual(utimensat(AT_FDCWD, url.path, &both, 0), 0)
        }
        let browser = await opened(count: times.count)
        defer { browser.close() }
        func check(_ items: [BrowserItem], _ way: String) throws {
            for (item, seen) in zip(items, browser.seen(items)) {
                let file = try XCTUnwrap(FileStamp(of: item.url))
                XCTAssertEqual(seen.stamp, OrientationWrites.content(file), "\(way) \(file)")
                XCTAssertEqual(seen.stamp, FileContentStamp.read(item.url), "\(way) \(file)")
            }
        }
        let items = browser.contentController.visibleItems
        try check(items, "listed")
        try check(items.map { try BrowserItem.make(from: $0.url) }, "made")
        browser.rename(items[5].group, to: "renamed", registerUndo: false)
        await browser.waitForPendingFileWork()
        let renamed = browser.contentController.allItems.filter { $0.url.lastPathComponent == "renamed.jpg" }
        XCTAssertEqual(renamed.count, 1)
        try check(renamed, "renamed")
        let link = dir.appendingPathComponent("link.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: items[7].url)
        try check([BrowserItem.make(from: link)], "a link")
    }

    // MARK: Time

    /// The check of the whole selection is one trip to the disk.
    func testDeleteOfAThousandPhotosTakesNoLonger() async throws {
        for i in 0..<1000 { try Data([0xFF, 0xD8, 0xFF, UInt8(i % 251)]).write(to: dir.appendingPathComponent("p\(i).jpg")) }
        let browser = await opened(count: 1000)
        defer { browser.close() }
        let clock = ContinuousClock()
        var times: [Duration] = []
        for _ in 0..<5 {
            let start = clock.now
            browser.trash(browser.contentController.visibleItems)
            await browser.waitForPendingTrash()
            times.append(clock.now - start)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), [])
            browser.window?.undoManager?.undo()
            await browser.waitForPendingTrash()
            await wait { browser.contentController.visibleItems.count == 1000 }
            browser.stopWatching()
        }
        print("DELETE-1000 \(times.sorted())")
        perfAssertLessThan(times.min()!, .seconds(2), "1000 photos to the Trash")
    }
}

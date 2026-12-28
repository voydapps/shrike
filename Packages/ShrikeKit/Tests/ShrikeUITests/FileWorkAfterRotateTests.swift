//
//  FileWorkAfterRotateTests.swift
//  ShrikeUITests
//
//  Copy, Move, Trash and Rename straight after Rotate must take the turned
//  photo, in the Browser, the viewer and Compare; two windows turning one
//  photo must not lose a turn. No window is shown; a fake Trash folder
//  stands in for the user's.
//

import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
import os
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeEdit
@testable import ShrikeIO

@MainActor
final class FileWorkAfterRotateTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var trash: URL!
    private var store: BackupStore!

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("rotate-then-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        target = root.appendingPathComponent("Selects", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, target!, trash!] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        store = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        // Far longer than any test: only an early write can turn the files.
        ViewerWindow.orientationWriteDelay = .seconds(120)
        CompareWindow.presentsWindows = false
    }

    override func tearDown() async throws {
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        CompareWindow.current?.close()
        CompareWindow.presentsWindows = true
        try? FileManager.default.removeItem(at: root)
    }

    private func photos(_ names: String...) throws -> [URL] {
        try names.map { name in
            let url = dir.appendingPathComponent(name)
            _ = try SaveFlowTests.writeImage(url, type: .jpeg)
            return url
        }
    }

    private func orientation(_ url: URL) -> Int {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return -1 }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        return (props?[kCGImagePropertyOrientation] as? Int) ?? 1
    }

    /// For a failure message: which file is at `url`, its size, and when it was made, written and changed.
    private func facts(_ url: URL) -> String {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return "\(url.lastPathComponent): not there (\(errno))" }
        func date(_ time: timespec) -> String { String(format: "%ld.%09ld", time.tv_sec, time.tv_nsec) }
        return "\(url.lastPathComponent): inode \(info.st_ino), \(info.st_size) bytes, made \(date(info.st_birthtimespec)), "
            + "written \(date(info.st_mtimespec)), changed \(date(info.st_ctimespec))"
    }

    /// For a failure message: what the window says.
    private func toast(_ viewer: ViewerWindow) -> String {
        viewer.contentRootForTesting.toastHost.content.map { "toast \($0.kind): \($0.message)" } ?? "no toast"
    }

    private func names(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func ops() -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            let dest = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        })
    }

    private func services() -> ShrikeServices {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        return services
    }

    private func viewer(_ urls: [URL], start: Int = 0) -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: start, services: services())
        viewer.fileOps = ops()
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.markDisplayedForTesting(start)
        viewer.imageViewForTesting.image = SaveFlowTests.image()
        return viewer
    }

    private func browser(_ count: Int) async throws -> BrowserWindowController {
        let browser = BrowserWindowController(services: services(), initialFolder: dir)
        browser.fileOps = ops()
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        let loaded = await waitUntil { browser.contentController.visibleItems.count == count }
        XCTAssertTrue(loaded)
        browser.contentController.selectAll()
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

    /// Fails instead of hanging when the queues wait for each other.
    private func ends(_ what: String, _ work: @escaping @MainActor () async -> Void) async {
        let done = expectation(description: what)
        Task { @MainActor in await work(); done.fulfill() }
        await fulfillment(of: [done], timeout: TestWait.limit)
    }

    // MARK: Browser

    func testBrowserCopyTakesTheTurnedPhotos() async throws {
        let urls = try photos("a.jpg", "b.jpg", "c.jpg")
        let browser = try await browser(3)
        defer { browser.close() }
        browser.perform(.rotateRight)
        browser.transfer(.copy, urls.map { ImageGroup(primary: $0) }, to: target)
        await ends("copy") { await browser.waitForPendingFileWork() }
        XCTAssertEqual(names(in: target).map { orientation(target.appendingPathComponent($0)) }, [6, 6, 6])
        XCTAssertEqual(urls.map(orientation), [6, 6, 6])
    }

    func testBrowserMoveTrashAndRenameTakeTheTurnedPhoto() async throws {
        let urls = try photos("a.jpg", "b.jpg", "c.jpg")
        let browser = try await browser(3)
        defer { browser.close() }
        browser.perform(.rotateRight)
        browser.transfer(.move, [ImageGroup(primary: urls[0])], to: target)
        browser.trash(browser.contentController.visibleItems.filter { $0.url == urls[1] })
        browser.rename(ImageGroup(primary: urls[2]), to: "renamed", registerUndo: true)
        await ends("file work") { await browser.waitForPendingFileWork() }
        XCTAssertEqual(orientation(target.appendingPathComponent("a.jpg")), 6)
        XCTAssertEqual(orientation(trash.appendingPathComponent("b.jpg")), 6)
        XCTAssertEqual(orientation(dir.appendingPathComponent("renamed.jpg")), 6)
        XCTAssertEqual(names(in: dir), ["renamed.jpg"], "nothing is left at, or comes back to, the old names")
    }

    // MARK: Viewer

    func testViewerCopyMoveTrashAndRenameTakeTheTurnedPhoto() async throws {
        let urls = try photos("a.jpg", "b.jpg", "c.jpg", "d.jpg")
        for (index, url) in urls.enumerated() {
            let viewer = viewer([url])
            let group = ImageGroup(primary: url)
            viewer.dispatch(.rotateRight)
            let landed: URL
            switch index {
            case 0:
                viewer.transfer(.copy, group, to: target)
                landed = target.appendingPathComponent("a.jpg")
            case 1:
                viewer.transfer(.move, group, to: target)
                landed = target.appendingPathComponent("b.jpg")
            case 2:
                viewer.dispatch(.deleteToTrash)
                landed = trash.appendingPathComponent("c.jpg")
            default:
                viewer.rename(group, to: "new", registerUndo: true)
                landed = dir.appendingPathComponent("new.jpg")
            }
            await ends(url.lastPathComponent) { await viewer.waitForPendingFileWork() }
            XCTAssertEqual(orientation(landed), 6, url.lastPathComponent)
            XCTAssertNotEqual(viewer.contentRootForTesting.toastHost.content?.kind, .error, toast(viewer))
            viewer.close()
        }
        XCTAssertEqual(names(in: dir), ["a.jpg", "new.jpg"])
    }

    // MARK: Two windows

    /// Each window has its own queue; both used to read the same old turn.
    func testTwoWindowsTurningOnePhotoKeepBothTurns() async throws {
        let url = try photos("a.jpg")[0]
        let first = viewer([url]), second = viewer([url])
        defer { first.close(); second.close() }
        first.dispatch(.rotateRight)
        second.dispatch(.rotateRight)
        first.flushPendingOrientation()
        second.flushPendingOrientation()
        await ends("both writes") {
            await first.waitForOrientationWrites()
            await second.waitForOrientationWrites()
        }
        XCTAssertEqual(orientation(url), 3, "two quarter turns are 180°")
        let idle = await waitUntil { OrientationWrites.countForTesting == 0 }
        XCTAssertTrue(idle, "nothing stays registered")
    }

    func testAMoveWaitsForATurnMadeInAnotherWindow() async throws {
        let url = try photos("a.jpg")[0]
        let turning = viewer([url]), moving = viewer([url])
        defer { turning.close(); moving.close() }
        turning.dispatch(.rotateRight)
        turning.flushPendingOrientation()
        moving.transfer(.move, ImageGroup(primary: url), to: target)
        await ends("move") { await moving.waitForPendingFileWork() }
        XCTAssertEqual(orientation(target.appendingPathComponent("a.jpg")), 6)
        XCTAssertEqual(names(in: dir), [])
    }

    // MARK: Deadlocks and quit

    /// Rotates and file work queued across each other, then everything is
    /// waited for from both ends.
    func testInterleavedQueuesEnd() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        let viewer = viewer(urls), browser = try await browser(2)
        defer { viewer.close(); browser.close() }
        viewer.dispatch(.rotateRight)
        browser.perform(.rotateRight)
        viewer.transfer(.copy, ImageGroup(primary: urls[0]), to: target)
        browser.transfer(.copy, [ImageGroup(primary: urls[1])], to: target)
        viewer.dispatch(.rotateRight)
        browser.perform(.rotateRight)
        browser.flushPendingOrientation()   // the shared coordinator does this for windows it opened
        viewer.rename(ImageGroup(primary: urls[0]), to: "a2", registerUndo: true)
        await ends("all queues") {
            await browser.waitForOrientationWrites()
            await viewer.waitForPendingFileWork()
            await browser.waitForPendingFileWork()
            await viewer.waitForOrientationWrites()
        }
        XCTAssertEqual(names(in: target), ["a.jpg", "b.jpg"])
        XCTAssertEqual(names(in: dir), ["a2.jpg", "b.jpg"])
        XCTAssertEqual(orientation(dir.appendingPathComponent("a2.jpg")), 1, "four quarter turns in all")
    }

    /// ⌘Q right after Rotate + Trash: the photo has already left the list,
    /// so the quit must wait for the Trash, and must end.
    func testQuitWaitsForATrashThatWaitsForARotate() async throws {
        let url = try photos("a.jpg")[0]
        let viewer = viewer([url])
        defer { viewer.close() }
        viewer.dispatch(.rotateRight)
        viewer.dispatch(.deleteToTrash)
        XCTAssertTrue(WindowCoordinator.hasShortWork(ActiveWork.shared.snapshot()), "counted from the key press")
        let coordinator = WindowCoordinator()
        coordinator.quitAlertResponder = { _, _ in XCTFail("no question is needed"); return 1 }
        coordinator.writeTimeoutResponder = { XCTFail("the quit must not time out"); return 0 }
        await ends("quit") {
            let quits = await coordinator.prepareToQuit()
            XCTAssertTrue(quits)
        }
        XCTAssertEqual(orientation(trash.appendingPathComponent("a.jpg")), 6)
        await viewer.waitForPendingFileWork()
        let open = ActiveWork.shared.snapshot()
        XCTAssertFalse(WindowCoordinator.hasShortWork(open), "the hold is given back: \(open)")
    }

    /// Quit Anyway while a move still waits for its rotate: the move is
    /// dropped, the rotate is written, and both queues end.
    func testQuitAnywayDuringAMoveThatWaitsForARotate() async throws {
        let url = try photos("a.jpg")[0]
        let viewer = viewer([url])
        defer { viewer.close() }
        viewer.dispatch(.rotateRight)
        viewer.transfer(.move, ImageGroup(primary: url), to: target)
        let coordinator = WindowCoordinator()
        coordinator.quitAlertResponder = { _, _ in 0 }
        coordinator.writeTimeoutResponder = { XCTFail("the quit must not time out"); return 0 }
        await ends("quit") {
            let quits = await coordinator.prepareToQuit()
            XCTAssertTrue(quits)
        }
        await ends("queue") { await viewer.waitForPendingFileWork() }
        XCTAssertEqual(names(in: dir), ["a.jpg"], "stopped before it started")
        XCTAssertEqual(orientation(url), 6)
    }

    // MARK: A rotate after the file work began

    /// Lets a Move or Trash start and holds it until `open()`.
    private final class Hold: @unchecked Sendable {
        let gate = DispatchSemaphore(value: 0)
        private let began = OSAllocatedUnfairLock(initialState: false)
        var hasBegun: Bool { began.withLock { $0 } }
        func enter() { began.withLock { $0 = true }; gate.wait() }
        func open() { gate.signal() }
    }

    func testARotatePressedDuringAMoveTurnsThePhotoAtItsNewPlace() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        try Data([1]).write(to: target.appendingPathComponent("a.jpg"))   // the question holds the Move
        let moving = viewer([urls[0]]), turning = viewer([urls[0]])
        defer { moving.close(); turning.close() }
        var answer: CheckedContinuation<ConflictAnswer, Never>?
        moving.transfers.conflictResponder = { _ in await withCheckedContinuation { answer = $0 } }
        moving.transfer(.move, ImageGroup(primary: urls[0]), to: target)
        let asked = await waitUntil { answer != nil }
        XCTAssertTrue(asked)
        let place = target.appendingPathComponent("a 2.jpg"), pressed = facts(urls[0])
        var moved = ""
        turning.dispatch(.rotateRight)
        turning.flushPendingOrientation()
        XCTAssertEqual(orientation(urls[0]), 1)
        answer?.resume(returning: ConflictAnswer(.keepBoth))   // the photo gets a name nobody planned
        await ends("both") {
            await moving.waitForPendingFileWork()
            moved = self.facts(place)           // the turn can be written already
            await turning.waitForOrientationWrites()
        }
        XCTAssertEqual(names(in: dir), ["b.jpg"], "one photo, not two")
        XCTAssertEqual(names(in: target), ["a 2.jpg", "a.jpg"])
        let what = "\(toast(turning)); before the press \(pressed); after the move \(moved); at the end \(facts(place))"
        XCTAssertEqual(orientation(place), 6, what)
        XCTAssertNotEqual(turning.contentRootForTesting.toastHost.content?.kind, .error, what)
        turning.performUndo()
        await ends("undo") { await turning.waitForFileVersionSwap() }
        XCTAssertEqual(orientation(target.appendingPathComponent("a 2.jpg")), 1, "its undo knows the new place")
        XCTAssertEqual(names(in: dir), ["b.jpg"])
    }

    /// The window did not hear of the move or rename yet.
    func testARotatePressedAfterAMoveOrRenameFollowsThePhoto() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        let first = viewer([urls[0]]), late = viewer([urls[0]])
        let renaming = viewer([urls[1]]), late2 = viewer([urls[1]])
        defer { [first, late, renaming, late2].forEach { $0.close() } }
        first.transfer(.move, ImageGroup(primary: urls[0]), to: target)
        renaming.rename(ImageGroup(primary: urls[1]), to: "new", registerUndo: true)
        await ends("file work") { await first.waitForPendingFileWork(); await renaming.waitForPendingFileWork() }
        for viewer in [late, late2] { viewer.dispatch(.rotateRight) }
        await ends("turns") { await late.waitForOrientationWrites(); await late2.waitForOrientationWrites() }
        XCTAssertEqual(orientation(target.appendingPathComponent("a.jpg")), 6)
        XCTAssertEqual(orientation(dir.appendingPathComponent("new.jpg")), 6)
        XCTAssertEqual(names(in: dir), ["new.jpg"])
    }

    func testARotateOfAPhotoThatWentToTheTrashSaysSo() async throws {
        let url = try photos("a.jpg")[0]
        let trashing = viewer([url]), late = viewer([url])
        defer { trashing.close(); late.close() }
        trashing.dispatch(.deleteToTrash)
        late.dispatch(.rotateRight)
        await ends("turn") { await late.waitForOrientationWrites(); await trashing.waitForPendingFileWork() }
        XCTAssertEqual(late.contentRootForTesting.toastHost.content?.message, RotateCopy.inTrash("a.jpg"))
        XCTAssertEqual(orientation(trash.appendingPathComponent("a.jpg")), 1)
        XCTAssertEqual(names(in: dir), [], "it does not come back")
    }

    /// Move, turn at the new place, Undo Move at once: the photo goes back turned.
    func testUndoOfAMoveWaitsForATurnAtTheNewPlace() async throws {
        let url = try photos("a.jpg")[0]
        let mover = viewer([url])
        defer { mover.close() }
        mover.transfer(.move, ImageGroup(primary: url), to: target)
        await ends("move") { await mover.waitForPendingFileWork() }
        let turning = viewer([target.appendingPathComponent("a.jpg")])
        defer { turning.close() }
        turning.dispatch(.rotateRight)
        turning.flushPendingOrientation()   // the shared coordinator does this for windows it opened
        mover.performUndo()
        await ends("undo") { await mover.waitForPendingFileWork(); await turning.waitForOrientationWrites() }
        XCTAssertEqual(orientation(url), 6)
        XCTAssertEqual(names(in: target), [])
        XCTAssertNotEqual(turning.contentRootForTesting.toastHost.content?.kind, .error, toast(turning))
    }

    /// In the Browser: photos on their way to the Trash are left out with one
    /// line, the others turn; a photo being moved is turned at its new place.
    func testBrowserRotatesDuringItsOwnFileWork() async throws {
        let urls = try photos("a.jpg", "b.jpg", "c.jpg")
        let browser = try await browser(3)
        defer { browser.close() }
        let hold = Hold(), trash = trash!
        browser.fileOps = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            hold.enter()
            let dest = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: dest)
            return dest
        })
        browser.trash(browser.contentController.visibleItems.filter { $0.url == urls[0] })
        browser.transfer(.move, [ImageGroup(primary: urls[1])], to: target)   // waits behind the Trash
        let started = await waitUntil { hold.hasBegun }
        XCTAssertTrue(started)
        browser.contentController.selectAll()
        browser.perform(.rotateRight)
        XCTAssertEqual(browser.toastHost.content?.message, RotateCopy.goingToTrash(["a.jpg"]))
        browser.flushPendingOrientation()
        hold.open()
        await ends("all") { await browser.waitForPendingFileWork(); await browser.waitForOrientationWrites() }
        XCTAssertEqual(orientation(trash.appendingPathComponent("a.jpg")), 1)
        XCTAssertEqual(orientation(target.appendingPathComponent("b.jpg")), 6)
        XCTAssertEqual(orientation(urls[2]), 6)
        XCTAssertEqual(names(in: dir), ["c.jpg"])
    }

    /// A long Move of one photo does not hold up the turn of another.
    func testATurnBehindAMoveDoesNotHoldUpTheNext() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        try Data([1]).write(to: target.appendingPathComponent("a.jpg"))
        let mover = viewer([urls[0]]), turning = viewer(urls)
        defer { mover.close(); turning.close() }
        var answer: CheckedContinuation<ConflictAnswer, Never>?
        mover.transfers.conflictResponder = { _ in await withCheckedContinuation { answer = $0 } }
        mover.transfer(.move, ImageGroup(primary: urls[0]), to: target)
        let asked = await waitUntil { answer != nil }
        XCTAssertTrue(asked)
        turning.dispatch(.rotateRight)
        turning.flushPendingOrientation()
        turning.markDisplayedForTesting(1)
        turning.imageViewForTesting.image = SaveFlowTests.image()
        turning.dispatch(.rotateRight)
        turning.flushPendingOrientation()
        let second = await waitUntil { self.orientation(urls[1]) == 6 }
        XCTAssertTrue(second, "written while the Move still asks")
        XCTAssertEqual(orientation(urls[0]), 1)
        answer?.resume(returning: ConflictAnswer(.skip))
        await ends("rest") { await mover.waitForPendingFileWork(); await turning.waitForOrientationWrites() }
        XCTAssertEqual(orientation(urls[0]), 6, "skipped: turned where it stayed")
    }

    // MARK: One real file

    func testLinksCapitalsAndAccentsAreOneFile() async throws {
        let url = try photos("Caf\u{E9}.jpg")[0]
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        let fileLink = root.appendingPathComponent("direct.jpg")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: url)
        let spellings = [url, link.appendingPathComponent("Caf\u{E9}.jpg"), dir.appendingPathComponent("CAF\u{C9}.JPG"),
                         dir.appendingPathComponent("Cafe\u{301}.jpg"), fileLink]
        let keys = await RealFile.keys(spellings)
        XCTAssertEqual(Set(keys.values).count, 1, "\(keys)")
        // Gone: the folder's real place and the name still say which it was.
        try FileManager.default.moveItem(at: url, to: target.appendingPathComponent("x.jpg"))
        let after = await RealFile.keys(Array(spellings.prefix(4)))
        XCTAssertEqual(Set(after.values), Set(keys.values))
    }

    func testTwoTurnsThroughALinkBothCount() async throws {
        let url = try photos("a.jpg")[0]
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        for round in 1...3 {
            let direct = viewer([url]), linked = viewer([link.appendingPathComponent("A.JPG")])
            defer { direct.close(); linked.close() }
            for viewer in [direct, linked] { viewer.dispatch(.rotateRight) }
            for viewer in [direct, linked] { viewer.flushPendingOrientation() }
            await ends("turns") { await direct.waitForOrientationWrites(); await linked.waitForOrientationWrites() }
            XCTAssertEqual(orientation(url), round % 2 == 1 ? 3 : 1, "round \(round): 180° each")
        }
        let direct = viewer([url]), linked = viewer([link.appendingPathComponent("a.jpg")])
        defer { direct.close(); linked.close() }
        direct.dispatch(.rotateRight)
        direct.flushPendingOrientation()
        linked.transfer(.copy, ImageGroup(primary: link.appendingPathComponent("a.jpg")), to: target)
        await ends("copy") { await linked.waitForPendingFileWork() }
        XCTAssertEqual(orientation(target.appendingPathComponent("a.jpg")), 8, "the turned photo, 180° + 90°")
    }

    /// A share that does not answer: nothing touches it on the main thread,
    /// other photos are not held up, and it is not asked again and again.
    func testASilentDiskHoldsUpNobody() async throws {
        let url = try photos("a.jpg")[0]
        let answers = DispatchSemaphore(value: 0)
        let asked = OSAllocatedUnfairLock(initialState: 0)
        RealFile.patience = 0.3
        RealFile.resolve = { path in
            XCTAssertFalse(Thread.isMainThread, "no disk on the main thread")
            if path.hasPrefix("/Volumes/Lost") { asked.withLock { $0 += 1 }; answers.wait(); answers.signal(); return nil }
            return RealFile.realPath(path)
        }
        defer { RealFile.patience = 2; RealFile.resolve = RealFile.realPath; answers.signal() }
        let lost = URL(fileURLWithPath: "/Volumes/Lost/x.jpg")
        var order: [String] = []
        let start = Date()
        let first = OrientationWrites.rotate([lost], owner: nil) { _ in order.append("lost") }
        let other = OrientationWrites.rotate([url], owner: nil) { _ in order.append("other") }
        let again = OrientationWrites.rotate([lost], owner: nil) { _ in order.append("again") }
        await ends("line") { await first.value; await other.value; await again.value }
        perfAssertLessThan(Date().timeIntervalSince(start), 2)
        XCTAssertEqual(Set(order), ["lost", "other", "again"])
        XCTAssertLessThan(try XCTUnwrap(order.firstIndex(of: "lost")), try XCTUnwrap(order.firstIndex(of: "again")), "still in order, by the plain path")
        let before = asked.withLock { $0 }
        await OrientationWrites.rotate([lost], owner: nil) { _ in }.value
        XCTAssertEqual(asked.withLock { $0 }, before, "not asked while it is silent")
    }

    // MARK: Any order

    /// Random work on a few photos through plain, linked and differently
    /// spelled paths, from three windows, for about 20 s. Whatever happens:
    /// it all ends, every photo exists once, and every turn reported as
    /// written is in the file.
    func testRandomInterleavings() async throws {
        struct Dice { var state: UInt64
            mutating func roll(_ n: Int) -> Int { state = state &* 6364136223846793005 &+ 1442695040888963407; return Int((state >> 33) % UInt64(n)) } }
        final class Owner {}
        let link = root.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: dir)
        let rotator = LosslessRotator(backupStore: store)
        let start = Date()
        var rounds = 0, turnsWritten = 0, refused = 0, moves = 0
        // Someone else's work holds the app's gate now and then, too.
        let others = Task.detached {
            var dice = Dice(state: 7)
            while !Task.isCancelled {
                await FileWorkGate.shared.enter(.backups)
                try? await Task.sleep(for: .milliseconds(dice.roll(6)))   // on purpose: how long it holds it
                FileWorkGate.shared.leave()
                try? await Task.sleep(for: .milliseconds(dice.roll(10)))
            }
        }
        defer { others.cancel() }
        while Date().timeIntervalSince(start) < 20 {
            rounds += 1
            var dice = Dice(state: UInt64(20_261_223 + rounds))
            let count = 3
            for folder in [dir!, target!, trash!] { for name in names(in: folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) } }
            // The photo's number is its height, so it is known under any name.
            for index in 0..<count {
                let ctx = CGContext(data: nil, width: 40, height: 16 + index, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
                let dest = CGImageDestinationCreateWithURL(dir.appendingPathComponent("p\(index).jpg") as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
                CGImageDestinationAddImage(dest, ctx.makeImage()!, nil); XCTAssertTrue(CGImageDestinationFinalize(dest))
            }
            let roundStart = ReadMoment.now
            let files = ops(), owners = (0..<3).map { _ in Owner() }
            var chains = [Task<Void, Never>?](repeating: nil, count: 3), all: [Task<Void, Never>] = []
            var turns: [Int: Int] = [:], receipts: [FileOpReceipt] = []
            for _ in 0..<14 {
                let photo = dice.roll(count), window = dice.roll(3), name = "p\(photo).jpg"
                let old = [dir.appendingPathComponent(name), link.appendingPathComponent(name), dir.appendingPathComponent(name.uppercased())][dice.roll(3)]
                let at = dice.roll(4) == 0 ? target.appendingPathComponent(name) : old
                switch dice.roll(10) {
                case 0...5:
                    // A window that read the photo just now, or before all of this.
                    let seen = OrientationWrites.Seen(at: dice.roll(2) == 0 ? roundStart : .now, isPicture: true)
                    all.append(OrientationWrites.rotate([at], owner: owners[window]) { entry in
                        if case .written = await OrientationWrites.turn(at, [.rotate(quarters: 1)], seen: seen, with: rotator, in: entry, willWrite: { _ in }) {
                            turns[photo, default: 0] += 1; turnsWritten += 1
                        } else { refused += 1 }
                    })
                case 6, 7:
                    let to = target!
                    let work = OrientationWrites.fileWork(.move, [at], planned: [(at, to.appendingPathComponent(at.lastPathComponent))], after: chains[window]) { entry in
                        guard let last = try? await self.last(files.move([ImageGroup(primary: at)], to: to, conflicts: .ask { _ in ConflictAnswer(.skip) })) else { return }
                        moves += last.receipt.items.count
                        await entry.went(last.receipt.items.map { ($0.source.primary, $0.result.primary) })
                        if !last.receipt.isEmpty { receipts.append(last.receipt) }
                    }
                    chains[window] = work; all.append(work)
                case 8:
                    guard let receipt = receipts.popLast() else { continue }
                    let work = OrientationWrites.undoTransfer(receipt, after: chains[window]) { entry in
                        let (_, done) = await TransferPlaces.watching(files) { try await files.undo(receipt) }
                        await OrientationWrites.undone(receipt, done, entry)
                    }
                    chains[window] = work; all.append(work)
                default:
                    let work = OrientationWrites.fileWork(.trash, [at], after: chains[window]) { entry in
                        if let receipt = try? await files.trash([ImageGroup(primary: at)]) {
                            await entry.trashed(receipt)
                        }
                    }
                    chains[window] = work; all.append(work)
                }
                // On purpose: the presses fall at different moments of the work before them.
                if dice.roll(3) == 0 { try? await Task.sleep(for: .milliseconds(dice.roll(12))) }
            }
            let waiting = all
            await ends("round \(rounds)") { for task in waiting { await task.value } }
            XCTAssertEqual(OrientationWrites.countForTesting, 0, "round \(rounds): the line is empty")
            var seen: [Int: Int] = [:]
            for folder in [dir!, target!, trash!] { for name in names(in: folder) {
                let url = folder.appendingPathComponent(name)
                guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                      let height = props[kCGImagePropertyPixelHeight] as? Int else { XCTFail("round \(rounds): \(name)"); continue }
                let photo = height - 16
                seen[photo, default: 0] += 1
                XCTAssertEqual(orientation(url), [1, 6, 3, 8][turns[photo, default: 0] % 4], "round \(rounds): p\(photo), \(turns[photo, default: 0]) turns")
            } }
            XCTAssertEqual(seen, Dictionary(uniqueKeysWithValues: (0..<count).map { ($0, 1) }), "round \(rounds): every photo once")
            if testRun?.failureCount ?? 0 > 0 { break }
        }
        print("PROBE random: \(rounds) rounds, \(turnsWritten) turns written, \(refused) refused, \(moves) moves")
        XCTAssertGreaterThan(rounds, 20)
        XCTAssertGreaterThan(turnsWritten, 100)
    }

    private func last(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress? {
        var last: FileOpProgress?
        for try await step in stream { last = step }
        return last
    }

    // MARK: Compare

    func testCompareTrashTakesTheTurnedPhoto() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        let window = try await compare(urls)
        window.rotateFocused(.rotate(quarters: 1))
        window.trashFocused()
        await ends("trash") { await window.waitForPendingTrash() }
        XCTAssertEqual(orientation(trash.appendingPathComponent("a.jpg")), 6)
    }

    /// The viewer says so when a rotate can't be undone; Compare said nothing.
    func testCompareTellsWhenARotateCannotBeUndone() async throws {
        let urls = try photos("a.jpg", "b.jpg")
        let window = try await compare(urls)
        window.rotateFocused(.rotate(quarters: 1))
        await ends("rotate") { await window.waitForOrientationWrites() }
        XCTAssertEqual(orientation(urls[0]), 6)
        try FileManager.default.removeItem(at: root.appendingPathComponent("Backups"))
        window.compareUndoManager.undo()
        await ends("undo") { await window.waitForOrientationWrites() }
        XCTAssertEqual(window.toastsForTesting.last, SaveCopy.undoFailed("a.jpg"))
        XCTAssertEqual(orientation(urls[0]), 6, "the photo stays as it is")
    }

    private func compare(_ urls: [URL]) async throws -> CompareWindow {
        let window = CompareWindow.open(
            CompareRequest(list: urls.map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
            services: services(), origin: nil, frame: NSRect(x: 0, y: 0, width: 1000, height: 650))
        window.fileOps = ops()
        let loaded = await waitUntil { window.panes.allSatisfy { $0.view.imageView.image != nil } }
        XCTAssertTrue(loaded)
        return window
    }
}

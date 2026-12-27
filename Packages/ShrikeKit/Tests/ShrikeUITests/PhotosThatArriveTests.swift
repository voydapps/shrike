//
//  PhotosThatArriveTests.swift
//  ShrikeUITests
//
//  Another photo gets the name of one that is listed or shown, at a bad moment: before, during
//  or between the writes, behind a Delete, after an Undo. It stays as it is, and the
//  ordinary presses around it are not refused. No window is shown.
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
final class PhotosThatArriveTests: XCTestCase {

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var trash: URL!
    private var store: BackupStore!

    override func setUp() async throws {
        CompareWindow.presentsWindows = false
        try use(TestScratch.directory)
        ViewerWindow.orientationWriteDelay = .seconds(120)
    }

    private func use(_ base: URL) throws {
        root = base.appendingPathComponent("arrive-\(UUID().uuidString.prefix(8))", isDirectory: true)
        dir = root.appendingPathComponent("Photos", isDirectory: true)
        target = root.appendingPathComponent("Selects", isDirectory: true)
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, target!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        store = BackupStore(root: TestScratch.directory.appendingPathComponent("Backups-\(UUID().uuidString)", isDirectory: true))
    }

    override func tearDown() async throws {
        NetworkDate.settleForTesting = nil
        CompareWindow.current?.close()
        CompareWindow.presentsWindows = true
        ViewerWindow.orientationWriteDelay = .milliseconds(500)
        try? FileManager.default.removeItem(at: root)
    }

    private func ops(hasTrash: Bool = true) -> FileOps {
        let trash = trash!
        return FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { url in
            guard hasTrash else { throw FileOpsError.noTrash(volumeName: "NAS", url: url) }
            let to = trash.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
    }

    private func services() -> ShrikeServices {
        var services = ShrikeServices.makeDefault()
        services.backupStore = store
        return services
    }

    private func opened(_ folder: URL? = nil, count: Int, watches: Bool = false) async -> BrowserWindowController {
        let browser = BrowserWindowController(services: services(), initialFolder: folder ?? dir)
        browser.fileOps = ops()
        browser.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        await wait("listing") { browser.contentController.visibleItems.count == count }
        if !watches { browser.stopWatching() }
        return browser
    }

    private func wait(_ what: String = "", _ condition: () async -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while await !condition() {
            if Date() > deadline { return XCTFail("waited too long \(what)") }
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @discardableResult
    private func photo(_ name: String, in folder: URL? = nil, _ width: Int = 64, _ height: Int = 48, type: String = "public.jpeg") throws -> URL {
        let url = (folder ?? dir).appendingPathComponent(name)
        let to = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, type as CFString, 1, nil))
        CGImageDestinationAddImage(to, SaveFlowTests.image(width: width, height: height), nil)
        XCTAssertTrue(CGImageDestinationFinalize(to))
        return url
    }

    private func width(_ url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int
    }

    private func turn(_ url: URL) -> Int? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return (CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] as? Int ?? 1
    }

    private func content(_ url: URL) -> Data? { try? Data(contentsOf: url) }

    private func press(_ browser: BrowserWindowController, deletes: Bool) async -> String? {
        browser.toastHost.dismiss()
        if deletes { browser.trash(browser.contentController.selectedItems) } else { browser.perform(.rotateRight) }
        await browser.waitForOrientationWrites()
        await browser.waitForPendingTrash()
        return browser.toastHost.content?.message
    }

    private func viewer(_ urls: [URL], hasTrash: Bool = true) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: urls.map { ImageGroup(primary: $0) }, startIndex: 0, services: services())
        viewer.fileOps = ops(hasTrash: hasTrash)
        await wait("first photo") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == urls[0] && viewer.imageViewForTesting.showsPhotoNotStandIn }
        return viewer
    }

    private func setDate(_ url: URL, _ seconds: Int, _ nanoseconds: Int = 0) {
        var both = [timespec(tv_sec: seconds, tv_nsec: nanoseconds), timespec(tv_sec: seconds, tv_nsec: nanoseconds)]
        XCTAssertEqual(utimensat(AT_FDCWD, url.path, &both, 0), 0)
    }

    // MARK: A disk without a Trash

    /// ⌫ on a disk without a Trash. While it waits for its turn, a Move from another window puts another photo
    /// at the name. The question is about the photo that was shown: the other one may not be deleted for good.
    func testTheQuestionIsNotAnsweredForAPhotoAMoveBrought() async throws {
        for place in ["browser", "viewer", "compare"] {
            try use(TestScratch.directory)
            let shown = try photo("b.jpg", in: target, 100), second = try photo("c.jpg", in: target, 120), new = try photo("b.jpg", 300, 200)
            let mover = await opened(count: 1)
            defer { mover.close() }
            mover.fileOps = ops(hasTrash: false)
            mover.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
            var asked: [String] = [], wait: () async -> Void = {}
            var closes: () -> Void = {}
            await FileWorkGate.shared.enter(.copy)      // something long is at the files
            switch place {
            case "browser":
                let browser = await opened(target, count: 2)
                browser.fileOps = ops(hasTrash: false)
                browser.alertResponderForTesting = { asked.append($0); return 0 }
                browser.trash(browser.contentController.visibleItems.filter { $0.url.lastPathComponent == "b.jpg" })
                wait = { await browser.waitForPendingTrash() }; closes = { browser.close() }
            case "viewer":
                let viewer = await viewer([shown, second], hasTrash: false)
                viewer.alertResponderForTesting = { asked.append($0); return 0 }
                viewer.dispatch(.deleteToTrash)
                wait = { await viewer.waitForPendingTrash() }; closes = { viewer.close() }
            default:
                let window = CompareWindow.open(CompareRequest(list: [shown, second].map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                                services: services(), origin: nil, frame: NSRect(x: 40, y: 60, width: 800, height: 500))
                window.fileOps = ops(hasTrash: false)
                window.alertResponderForTesting = { asked.append($0); return 0 }
                await self.wait("panes") { window.panes.allSatisfy { $0.loadedURL != nil } }
                window.trash(listIndex: 0)
                wait = { await window.waitForPendingTrash() }; closes = { window.close() }
            }
            await self.wait("⌫ waits") { FileWorkGate.shared.waitingCount > 0 }
            mover.transfer(.move, [ImageGroup(primary: new)], to: target)
            FileWorkGate.shared.leave()
            await wait()
            await mover.waitForPendingFileWork()
            XCTAssertEqual(width(shown), 300, "\(place): the photo that was moved there is deleted for good (asked \(asked))")
            closes()
        }
    }

    /// Of a RAW + JPEG pair the JPEG is gone already, ⌫ is pressed on a disk without a Trash, and another JPEG of that
    /// name arrives: never, before the question (by a Move that waits behind the Delete), or while the question is open.
    func testOfAPairOnlyTheRAWIsLeftAndAnotherJPEGArrives() async throws {
        for place in ["browser", "viewer", "compare"] {
            for arrives in ["never", "before", "while asked"] {
                try use(TestScratch.directory)
                let a = try photo("a.jpg", in: target, 100), raw = target.appendingPathComponent("a.ORF"), b = try photo("b.jpg", in: target, 120), new = try photo("a.jpg", 300)
                try Data("raw".utf8).write(to: raw)
                let what = "\(place), arrives \(arrives)", pair = try XCTUnwrap(ImageGrouping.group([a, raw]).first), mover = await opened(count: 1)
                XCTAssertEqual(pair.allURLs.count, 2)
                mover.fileOps = ops(hasTrash: false)
                mover.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
                var asked: [String] = [], press: () -> Void = {}, wait: () async -> Void = {}, close: () -> Void = {}, said: () -> String? = { nil }
                let answer: (String) -> Int? = {
                    asked.append($0)
                    if arrives == "while asked" { XCTAssertEqual(rename(new.path, a.path), 0) }
                    return 0
                }
                switch place {
                case "browser":
                    let browser = await opened(target, count: 2)
                    browser.fileOps = ops(hasTrash: false); browser.alertResponderForTesting = answer
                    _ = browser.contentController.select(urls: [a])
                    press = { browser.trash(browser.contentController.selectedItems) }
                    wait = { await browser.waitForPendingTrash() }; close = { browser.close() }; said = { browser.toastHost.content?.message }
                case "viewer":
                    let viewer = ViewerWindow(groups: [pair, ImageGroup(primary: b)], startIndex: 0, services: services())
                    viewer.fileOps = ops(hasTrash: false); viewer.alertResponderForTesting = answer
                    await self.wait("first") { viewer.navCoalescer.isIdle && viewer.displayedItem?.group.primary == a && viewer.imageViewForTesting.showsPhotoNotStandIn }
                    press = { viewer.dispatch(.deleteToTrash) }
                    wait = { await viewer.waitForPendingTrash() }; close = { viewer.close() }; said = { viewer.contentRootForTesting.toastHost.content?.message }
                default:
                    let window = CompareWindow.open(CompareRequest(list: [pair, ImageGroup(primary: b)], shown: [0, 1], truncated: false),
                                                    services: services(), origin: nil, frame: NSRect(x: 40, y: 60, width: 800, height: 500))
                    window.fileOps = ops(hasTrash: false); window.alertResponderForTesting = answer
                    await self.wait("panes") { window.panes.allSatisfy { $0.loadedURL != nil } }
                    press = { window.trash(listIndex: 0) }
                    wait = { await window.waitForPendingTrash() }; close = { window.close() }; said = { window.toastsForTesting.last }
                }
                await FileWorkGate.shared.enter(.copy)
                try FileManager.default.removeItem(at: a)
                press()
                await self.wait("⌫ waits") { FileWorkGate.shared.waitingCount > 0 }
                if arrives == "before" { mover.transfer(.move, [ImageGroup(primary: new)], to: target) }
                FileWorkGate.shared.leave()
                await wait(); await mover.waitForPendingFileWork()
                // Only the RAW that was seen goes, and only while nobody else's JPEG belongs to it.
                XCTAssertEqual(content(raw) == nil, arrives == "never", "\(what): \(said() ?? "-")")
                if arrives != "never" { XCTAssertEqual(width(a), 300, "\(what): the new photo is deleted for good, asked \(asked)") }
                XCTAssertEqual(asked.count, arrives == "before" ? 0 : 1, "\(what): \(asked)")
                if arrives != "never" { XCTAssertNotNil(said(), what) }
                close(); mover.close()
            }
        }
    }

    // MARK: A network disk that moves the date when a photo is first opened

    /// `NetworkDate`: another program has just written the photos. The Browser lists them, then reads their
    /// thumbnails, and that moves the date. Nobody changed anything.
    func testAFreshPhotoOnANetworkDiskIsNotRefused() async throws {
        for deletes in [false, true] {
            let a = try photo("a.jpg"), fresh = OSAllocatedUnfairLock<Set<String>>(initialState: ["a.jpg"])
            setDate(a, 1_700_000_000)
            NetworkDate.settleForTesting = { url in
                guard fresh.withLock({ $0.remove(url.lastPathComponent) }) != nil else { return }
                try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_002)], ofItemAtPath: url.path)
            }
            let browser = await opened(count: 1)
            defer { browser.close() }
            browser.contentController.selectAll()
            NetworkDate.settle(a)                           // the grid reads the thumbnail
            let listedAt = browser.listedAt, before = content(a), toast = await press(browser, deletes: deletes)
            XCTAssertNotEqual(content(a), before, "deletes \(deletes) was refused: \(toast ?? "-")")
            if content(a) == before {
                await wait("listed again") { browser.listedAt > listedAt }
                let next = await press(browser, deletes: deletes)
                XCTAssertNotEqual(content(a), before, "deletes \(deletes), the next press: \(next ?? "-")")
            }
            NetworkDate.settleForTesting = nil
            try? FileManager.default.removeItem(at: a)
        }
    }

    /// The numbers of a network disk can belong to the names, so another photo of the same size (the RAWs of one
    /// camera) can have the number of the first. The date moved with the first opening, but this is not that date.
    func testOnANetworkDiskAnotherPhotoOfTheSameSizeStays() async throws {
        defer { NetworkDate.settleForTesting = nil }
        NetworkDate.settleForTesting = { _ in }
        for place in ["browser", "viewer"] {
            for (deletes, opensBefore) in [(false, false), (true, false), (false, true), (true, true)] {
                try use(TestScratch.directory)
                let a = try photo("a.jpg"), b = try photo("b.jpg"), what = "\(place) deletes \(deletes) opens before \(opensBefore)"
                var one = try XCTUnwrap(content(a)), two = one
                one.append(1); two.append(2)
                try one.write(to: a); setDate(a, 1_700_000_000)
                let number = FileStamp(of: a)?.inode, browser = await opened(count: 2), viewer = place == "viewer" ? await viewer([a, b]) : nil
                defer { browser.close(); viewer?.close() }
                _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "a.jpg" })
                if opensBefore {
                    NetworkDate.settleForTesting = { _ in Self.setDateNow(a, 1_700_000_001) }
                    NetworkDate.settle(a)
                    NetworkDate.settleForTesting = { _ in }
                }
                // Into the same file: the new photo has the old number.
                let file = try FileHandle(forWritingTo: a)
                try file.write(contentsOf: two); try file.close()
                setDate(a, 1_700_000_002)
                XCTAssertEqual(FileStamp(of: a)?.inode, number)
                var said: String?
                if let viewer {
                    viewer.dispatch(deletes ? .deleteToTrash : .rotateRight)
                    await viewer.waitForOrientationWrites(); await viewer.waitForPendingTrash()
                    said = viewer.contentRootForTesting.toastHost.content?.message
                } else { said = await press(browser, deletes: deletes) }
                XCTAssertEqual(content(a), two, "\(what): \(said ?? "-")")
            }
        }
    }

    /// The date moves with the first opening, and then the viewer turns the photo. The Browser that listed it
    /// before both still means this photo.
    func testAFreshPhotoThatAnotherWindowTurnedIsNotRefused() async throws {
        defer { NetworkDate.settleForTesting = nil }
        for deletes in [false, true] {
            try use(TestScratch.directory)
            let a = try photo("a.jpg"), b = try photo("b.jpg"), fresh = OSAllocatedUnfairLock(initialState: true)
            setDate(a, 1_700_000_000)
            // The grid does not ask yet.
            let browser = await opened(count: 2)
            NetworkDate.settleForTesting = { if $0.lastPathComponent == "a.jpg", fresh.withLock({ let was = $0; $0 = false; return was }) { Self.setDateNow(a, 1_700_000_002) } }
            defer { browser.close() }
            _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "a.jpg" })
            let viewer = await viewer([a, b])
            defer { viewer.close() }
            viewer.dispatch(.rotateRight)
            await viewer.waitForOrientationWrites()
            XCTAssertEqual(turn(a), 6)
            XCTAssertFalse(fresh.withLock { $0 })
            let said = await press(browser, deletes: deletes)
            if deletes { XCTAssertNil(content(a), said ?? "-") } else { XCTAssertEqual(turn(a), 3, said ?? "-") }
        }
    }

    private nonisolated static func setDateNow(_ url: URL, _ second: Int) {
        try? FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: TimeInterval(second))], ofItemAtPath: url.path)
    }

    // MARK: Revert while another photo has the name

    /// The question is open; another program puts another photo at the name; the answer is Revert.
    func testRevert_AnotherPhotoIsNotLost() async throws {
        for whileAsked in [true, false] {
            try use(TestScratch.directory)
            let a = try photo("a.jpg", 100)
            _ = try await LosslessRotator(backupStore: store).rotate(url: a, quarters: 1)
            let browser = await opened(count: 1)
            defer { browser.close() }
            browser.contentController.selectAll()
            await wait { browser.canPerform(.revertToOriginal) }
            var other: Data?
            func swap() { try? FileManager.default.removeItem(at: a); _ = try? photo("a.jpg", 300); other = content(a) }
            if !whileAsked { swap() }
            browser.alertResponderForTesting = { _ in if whileAsked { swap() }; return 1 }
            browser.perform(.revertToOriginal)
            await browser.revertTask?.value
            let backups = await store.records(for: a).compactMap { content($0.backupURL) }
            let was = try XCTUnwrap(other)
            XCTAssertTrue(content(a) == was || backups.contains(was), "the other photo is lost")
            XCTAssertEqual(content(a), other, "whileAsked \(whileAsked): the other photo was replaced")
        }
    }

    // MARK: Photos that come back

    func testAfterTheUndoOfAReplaceTheOldPhotoIsNotRefused() async throws {
        for (deletes, hears) in [(false, true), (true, true), (false, false), (true, false)] {
            try use(TestScratch.directory)
            let old = try photo("b.jpg", in: target, 100), new = try photo("b.jpg", 300), what = "deletes \(deletes) hears \(hears)"
            let stale = await opened(target, count: 1, watches: hears), mover = await opened(count: 1)
            defer { stale.close(); mover.close() }
            if hears { try await Task.sleep(for: .milliseconds(500)) }   // on purpose: the watcher starts
            stale.contentController.selectAll()
            mover.transfers.conflictResponder = { _ in ConflictAnswer(.replace) }
            mover.transfer(.copy, [ImageGroup(primary: new)], to: target)
            await mover.waitForPendingFileWork()
            XCTAssertEqual(width(old), 300)
            mover.window?.undoManager?.undo()
            await mover.waitForPendingFileWork()
            await wait("put back") { self.width(old) == 100 }
            let done = ReadMoment.now
            if hears { await wait("listed again") { stale.listedAt > done } }
            let before = content(old), listedAt = stale.listedAt, toast = await press(stale, deletes: deletes)
            XCTAssertNotEqual(content(old), before, "\(what): \(toast ?? "-")")
            guard content(old) == before else { continue }
            await wait("listed again") { stale.listedAt > listedAt }
            let next = await press(stale, deletes: deletes)
            XCTAssertNotEqual(content(old), before, "\(what), the next press: \(next ?? "-")")
        }
    }

    /// b.jpg goes to the Trash, another photo gets its name and is opened, and ⌘Z brings the first one back as
    /// "b 2.jpg". The one on the screen has not moved.
    func testWhenAPhotoComesBackAsB2TheShownOneIsNotRefused() async throws {
        for (place, deletes) in [("viewer", false), ("viewer", true), ("browser", false), ("browser", true)] {
            try use(TestScratch.directory)
            let b = try photo("b.jpg", 100), other = try photo("c.jpg", 120), what = "\(place) deletes \(deletes)"
            let browser = await opened(count: 2)
            _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "b.jpg" })
            _ = await press(browser, deletes: true)
            try photo("b.jpg", 300)
            let viewer = place == "viewer" ? await viewer([b, other]) : nil, second = place == "browser" ? await opened(count: 2) : nil
            browser.window?.undoManager?.undo()
            await browser.waitForPendingTrash()
            XCTAssertEqual(width(dir.appendingPathComponent("b 2.jpg")), 100)
            let before = content(b)
            var said: String?
            if let viewer {
                func press() async -> String? {
                    viewer.contentRootForTesting.toastHost.dismiss()
                    viewer.dispatch(deletes ? .deleteToTrash : .rotateRight)
                    await viewer.waitForOrientationWrites(); await viewer.waitForPendingTrash()
                    return viewer.contentRootForTesting.toastHost.content?.message
                }
                said = await press()
                XCTAssertNotEqual(content(b), before, "\(what): \(said ?? "-")")
                if content(b) == before {
                    try await Task.sleep(for: .milliseconds(500))    // on purpose: it reads its photo again
                    said = await press()
                    XCTAssertNotEqual(content(b), before, "\(what), the next press: \(said ?? "-")")
                }
            }
            if let second {
                _ = second.contentController.select(urls: second.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "b.jpg" })
                said = await press(second, deletes: deletes)
                XCTAssertNotEqual(content(b), before, "\(what): \(said ?? "-")")
            }
            viewer?.close(); second?.close(); browser.close()
        }
    }

    // MARK: Another program comes while a turn is written

    /// a.jpg was renamed to x.jpg; a Browser still lists it as a.jpg. x.jpg is turned together with y.jpg, and while
    /// y.jpg is written another program puts another photo at x.jpg. The old Browser must not turn that one.
    func testAPhotoThatArrivesDuringATurnIsNotFollowed() async throws {
        let a = try photo("a.jpg", 100), x = dir.appendingPathComponent("x.jpg"), y = try photo("y.jpg", 120)
        let stale = await opened(count: 2), browser = await opened(count: 2)
        defer { stale.close(); browser.close() }
        _ = stale.contentController.select(urls: stale.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "a.jpg" })
        browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false)
        await browser.waitForPendingFileWork()
        _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "x.jpg" })
        let listed = browser.contentController.visibleItems.map(\.url)
        // Both, x.jpg first; the gate is taken right behind its write.
        _ = browser.contentController.select(urls: listed)
        await FileWorkGate.shared.enter(.copy)
        browser.perform(.rotateRight); browser.flushPendingOrientation()
        await wait("the turn waits") { FileWorkGate.shared.waitingCount == 1 }
        let next = Task { await FileWorkGate.shared.enter(.copy) }
        await wait("so do we") { FileWorkGate.shared.waitingCount == 2 }
        FileWorkGate.shared.leave()
        await next.value
        let first = turn(x) == 6 ? x : y
        await wait("the second turn waits") { FileWorkGate.shared.waitingCount == 1 }
        XCTAssertEqual(first, x, "x.jpg is written first")
        try FileManager.default.removeItem(at: x); try photo("x.jpg", 300)
        let other = content(x)
        FileWorkGate.shared.leave()
        await browser.waitForOrientationWrites()
        XCTAssertEqual(content(x), other)
        let said = await press(stale, deletes: false)
        XCTAssertEqual(content(x), other, "another photo was turned: \(said ?? "-")")
        _ = y
    }

    /// The same, but the other photo comes before the write. That turn is refused, and still the old place then
    /// leads to the other photo.
    func testAPhotoThatArrivesBeforeATurnIsNotFollowed() async throws {
        for place in ["browser", "viewer"] {
            try use(TestScratch.directory)
            let a = try photo("a.jpg", 100), c = try photo("c.jpg", 120), x = dir.appendingPathComponent("x.jpg")
            let browser = await opened(count: 2), stale = await opened(count: 2)
            let viewer = place == "viewer" ? await viewer([a, c]) : nil
            _ = stale.contentController.select(urls: stale.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "a.jpg" })
            browser.rename(ImageGroup(primary: a), to: "x", registerUndo: false)
            await browser.waitForPendingFileWork()
            _ = browser.contentController.select(urls: browser.contentController.visibleItems.map(\.url).filter { $0.lastPathComponent == "x.jpg" })
            await FileWorkGate.shared.enter(.copy)
            browser.perform(.rotateRight); browser.flushPendingOrientation()
            await wait("the turn waits") { FileWorkGate.shared.waitingCount == 1 }
            try FileManager.default.removeItem(at: x); try photo("x.jpg", 300)
            let other = content(x)
            FileWorkGate.shared.leave()
            await browser.waitForOrientationWrites()
            XCTAssertEqual(content(x), other, "refused, and rightly so")
            var said: String?
            if let viewer {
                viewer.dispatch(.rotateRight)
                await viewer.waitForOrientationWrites()
                said = "\(viewer.displayedItem?.group.primary.lastPathComponent ?? "-") \(viewer.contentRootForTesting.toastHost.content?.message ?? "-")"
            } else { said = await press(stale, deletes: false) }
            XCTAssertEqual(content(x), other, "\(place): another photo was turned, \(said ?? "-")")
            viewer?.close(); stale.close(); browser.close()
        }
    }

    /// Rotate and Flip together can need two writes. Between them another program puts another photo there.
    func testAPhotoThatArrivesBetweenTwoWritesStays() async throws {
        let a = try photo("a.jpg", 100), browser = await opened(count: 1)
        defer { browser.close() }
        browser.contentController.selectAll()
        await FileWorkGate.shared.enter(.copy)
        browser.perform(.rotateRight); browser.perform(.flipHorizontal); browser.flushPendingOrientation()
        await wait("the turn waits") { FileWorkGate.shared.waitingCount == 1 }
        let next = Task { await FileWorkGate.shared.enter(.copy) }
        await wait("so do we") { FileWorkGate.shared.waitingCount == 2 }
        FileWorkGate.shared.leave()
        await next.value
        await wait("the second write waits") { FileWorkGate.shared.waitingCount == 1 }
        try FileManager.default.removeItem(at: a); try photo("a.jpg", 300)
        let other = try XCTUnwrap(content(a))
        FileWorkGate.shared.leave()
        await browser.waitForOrientationWrites()
        // Anywhere in the store, under whatever name.
        let root = store.root
        let backups = (try FileManager.default.subpathsOfDirectory(atPath: root.path)).compactMap { content(root.appendingPathComponent($0)) }
        XCTAssertEqual(content(a), other, "it was replaced by \(width(a) ?? -1), in the backups \(backups.contains(other)), Undo \(browser.window?.undoManager?.canUndo == true), \(browser.toastHost.content?.message ?? "-")")
    }

    /// The second of two writes fails, and the first can't be taken back: the disk is full. Nobody changed the photo,
    /// so that is not said.
    func testAFirstWriteThatCanNotBeTakenBackIsNotCalledAChange() async throws {
        let a = try photo("a.jpg", 100), original = content(a), writes = OSAllocatedUnfairLock(initialState: 0), isFull = OSAllocatedUnfairLock(initialState: false)
        let store = BackupStore(root: root.appendingPathComponent("Backups"), retentionDays: { -1 }, maxBytes: { 0 }, now: { Date() }, copier: { from, to in
            if isFull.withLock({ $0 }) { throw CocoaError(.fileWriteOutOfSpace) }
            try FileManager.default.copyItem(at: from, to: to)
        })
        let rotator = LosslessRotator(backupStore: store, beforeBackup: nil, beforeCommit: { _ in
            if writes.withLock({ $0 += 1; return $0 }) == 2 { isFull.withLock { $0 = true }; throw LosslessRotateError.diskFull }
        })
        var turned: OrientationWrites.Turned?
        await OrientationWrites.rotate([a], owner: nil) { entry in
            turned = await OrientationWrites.turn(a, [.rotate(quarters: 1), .flipHorizontal], seen: .init(FileRead(a)), with: rotator, in: entry) { _ in }
        }.value
        guard case .failed(let error)? = turned else { return XCTFail("it was turned") }
        guard case .diskFull? = error as? LosslessRotateError else { return XCTFail("\(error): \(RotateCopy.failed("a.jpg", error: error))") }
        isFull.withLock { $0 = false }
        _ = try await store.revertToOriginal(a)
        XCTAssertEqual(content(a), original)
    }

    /// Another program puts another photo at the new name right after a Move, before Shrike has filed the history and
    /// the stars. A window that knows the old name must not turn that one.
    func testAPhotoThatArrivesRightAfterAMoveIsNotFollowed() async throws {
        let a = try photo("a.jpg", 100), there = target.appendingPathComponent("a.jpg"), other = root.appendingPathComponent("other.jpg"), store = store!, trash = trash!
        try FileManager.default.moveItem(at: photo("z.jpg", 300), to: other)
        let bytes = content(other), seen = OrientationWrites.Seen(FileRead(a))
        // The old file is removed last, when the new one has its place.
        let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { _ in trash }, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) },
                          sameVolume: { _, _ in false }, removeFile: { try FileManager.default.removeItem(at: $0); if rename(other.path, there.path) != 0 { throw CocoaError(.fileWriteUnknown) } })
        await OrientationWrites.fileWork(.move, [a], planned: [(a, there)], after: nil) { [target] entry in
            var receipt: FileOpReceipt?
            do { for try await progress in ops.move([ImageGroup(primary: a)], to: target!, conflicts: .always(.replace)) { receipt = progress.receipt ?? receipt } } catch { XCTFail("\(error)") }
            XCTAssertEqual(receipt?.items.count, 1)
            entry.moved(receipt?.items ?? [])
        }.value
        XCTAssertEqual(content(there), bytes)
        await OrientationWrites.rotate([a], owner: nil) { entry in
            _ = await OrientationWrites.turn(a, [.rotate(quarters: 1)], seen: seen, with: LosslessRotator(backupStore: store), in: entry) { _ in }
        }.value
        XCTAssertEqual(content(there), bytes, "another photo was turned")
    }

    /// The same after a Copy, on a disk without a Trash: its Undo must not delete the other photo for good. The clock
    /// of the backup store is asked when the copy has its place, before the receipt is written.
    func testAPhotoThatArrivesRightAfterACopyIsNotRemovedByItsUndo() async throws {
        let a = try photo("a.jpg", 100), there = try photo("a.jpg", in: target, 200), other = root.appendingPathComponent("other.jpg"), copied = content(a), swaps = OSAllocatedUnfairLock(initialState: false)
        try FileManager.default.moveItem(at: photo("z.jpg", 300), to: other)
        let bytes = content(other)
        let store = BackupStore(root: root.appendingPathComponent("Backups"), retentionDays: { -1 }, now: {
            if (try? Data(contentsOf: there)) == copied, rename(other.path, there.path) == 0 { swaps.withLock { $0 = true } }
            return Date()
        })
        let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) })
        var receipt: FileOpReceipt?
        for try await progress in ops.copy([ImageGroup(primary: a)], to: target, conflicts: .always(.replace)) { receipt = progress.receipt ?? receipt }
        XCTAssertTrue(swaps.withLock { $0 })
        XCTAssertEqual(content(there), bytes)
        _ = try? await ops.undo(XCTUnwrap(receipt))
        let left = try FileManager.default.contentsOfDirectory(at: target, includingPropertiesForKeys: nil).map { content($0) }
        XCTAssertTrue(left.contains(bytes), "the other photo is gone")
    }

    /// The stars and the lock come after the place, and the file is still the one that is remembered.
    func testTheReceiptKnowsTheFileAsItIsInTheEnd() async throws {
        for (moves, sameDisk) in [(false, false), (true, false), (true, true)] {
            try use(TestScratch.directory)
            let a = try photo("a.jpg"), there = target.appendingPathComponent("a.jpg")
            let metadata = try MetadataStore(databaseURL: root.appendingPathComponent("stars.sqlite"), writeFileAttributes: { true })
            try await metadata.setRating(4, for: a)
            try FinderTags.write(a, tags: ["Red"])
            if !moves { XCTAssertEqual(chflags(a.path, UInt32(UF_IMMUTABLE)), 0) }
            defer { chflags(a.path, 0); chflags(there.path, 0) }
            let ops = FileOps(metadata: metadata, backups: store, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) }, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in sameDisk })
            var receipt: FileOpReceipt?
            for try await progress in moves ? ops.move([ImageGroup(primary: a)], to: target, conflicts: .always(.replace)) : ops.copy([ImageGroup(primary: a)], to: target, conflicts: .always(.replace)) { receipt = progress.receipt ?? receipt }
            let stars = await metadata.records(for: [there])[there]?.rating
            XCTAssertEqual(stars, 4)
            XCTAssertNotNil(FileStamp(of: there))
            XCTAssertEqual(receipt?.items.first?.stamps[there], FileStamp(of: there), "moves \(moves), same disk \(sameDisk)")
            if !moves {
                var info = stat()
                XCTAssertEqual(lstat(there.path, &info), 0)
                XCTAssertNotEqual(info.st_flags & UInt32(UF_IMMUTABLE), 0, "the lock came along")
                _ = try await ops.undo(XCTUnwrap(receipt))
                XCTAssertNil(content(there), "Undo takes its own copy away, locked or not")
            }
        }
    }

    // MARK: The same size and date

    /// `cp -p` copies: both are turned as one selection, and a Browser that heard nothing presses again.
    func testOrdinaryTurnsOfDuplicatesAreNotRefused() async throws {
        for deletes in [false, true] {
            try use(TestScratch.directory)
            let a = try photo("a.jpg"), names = ["b.jpg", "c.jpg", "d.jpg"]
            setDate(a, 1_700_000_000)
            for name in names { try FileManager.default.copyItem(at: a, to: dir.appendingPathComponent(name)) }
            let browser = await opened(count: 4), stale = await opened(count: 4)
            defer { browser.close(); stale.close() }
            for one in [browser, stale] { one.contentController.selectAll() }
            for _ in 0..<3 { browser.perform(.rotateRight); browser.flushPendingOrientation() }
            await browser.waitForOrientationWrites()
            let toast = await press(stale, deletes: deletes)
            let turns = (["a.jpg"] + names).map { turn(dir.appendingPathComponent($0)) }
            XCTAssertEqual(turns, deletes ? [nil, nil, nil, nil] : [1, 1, 1, 1], toast ?? "-")
        }
    }

    // MARK: The next photo of a burst

    /// Another program puts the next photo of a burst at a listed name: the same size, one second later. Shrike then
    /// moves that one to another folder of the same disk. The old Browser lists the first photo, not this one.
    func testTheNextPhotoOfABurstIsNotFollowed() async throws {
        let a = try photo("a.jpg")
        var one = try XCTUnwrap(content(a)), two = one
        one.append(1); two.append(2)
        try one.write(to: a); setDate(a, 1_700_000_000)
        let stale = await opened(count: 1)
        defer { stale.close() }
        stale.contentController.selectAll()
        try FileManager.default.removeItem(at: a); try two.write(to: a); setDate(a, 1_700_000_001)
        let mover = await opened(count: 1), there = target.appendingPathComponent("a.jpg")
        defer { mover.close() }
        mover.transfer(.move, [ImageGroup(primary: a)], to: target)
        await mover.waitForPendingFileWork()
        XCTAssertEqual(content(there), two)
        let said = await press(stale, deletes: false)
        XCTAssertEqual(content(there), two, "another photo was turned: \(said ?? "-")")
    }

    /// The same for a picture that was read (the viewer, Compare).
    func testTheNextPhotoOfABurstIsNotFollowedFromAPicture() async throws {
        let a = try photo("a.jpg"), there = target.appendingPathComponent("a.jpg"), store = store!
        var one = try XCTUnwrap(content(a)), two = one
        one.append(1); two.append(2)
        try one.write(to: a); setDate(a, 1_700_000_000)
        let seen = OrientationWrites.Seen(FileRead(a))
        try FileManager.default.removeItem(at: a); try two.write(to: a); setDate(a, 1_700_000_001)
        let mover = await opened(count: 1)
        defer { mover.close() }
        mover.transfer(.move, [ImageGroup(primary: a)], to: target)
        await mover.waitForPendingFileWork()
        await OrientationWrites.rotate([a], owner: nil) { entry in
            _ = await OrientationWrites.turn(a, [.rotate(quarters: 1)], seen: seen, with: LosslessRotator(backupStore: store), in: entry) { _ in }
        }.value
        XCTAssertEqual(content(there), two, "another photo was turned")
    }
}

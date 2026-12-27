//
//  ShownPhotoReviewTests.swift
//  ShrikeUITests
//
//  More ways in which the list, the cursor or a swipe can change while a picture
//  is on its way. Each photo has its own width: which one is drawn is seen by it.
//  No window is shown.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeRendering

/// Photos known by their width, in a folder of their own, and a viewer for them.
@MainActor
final class WidthPhotos {
    let root: URL, dir: URL, trash: URL
    let services: ShrikeServices
    var names: [Int: String] = [:]

    init() throws {
        root = TestScratch.directory.appendingPathComponent("width-photos-\(UUID().uuidString)", isDirectory: true)
        dir = root.appendingPathComponent("Alone/Photos", isDirectory: true)   // no folder beside it for a second → at the end
        trash = root.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir, trash] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        var services = ShrikeServices(thumbnailCache: try ThumbnailCache(diskURL: root.appendingPathComponent("thumbs", isDirectory: true)),
                                      metadataStore: MetadataStore.openWithFallback(primary: root.appendingPathComponent("meta.sqlite"), fallback: nil))
        services.backupStore = BackupStore(root: root.appendingPathComponent("Backups", isDirectory: true))
        self.services = services
    }

    func end() { try? FileManager.default.removeItem(at: root) }

    @discardableResult func photo(_ name: String, width: Int, type: UTType = .png) throws -> URL {
        let url = dir.appendingPathComponent(name)
        let context = CGContext(data: nil, width: width, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 48))
        let file = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        names[width] = name
        return url
    }

    @discardableResult func broken(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent(name)
        try Data("not a photo".utf8).write(to: url)
        return url
    }

    func open(_ files: [URL], at index: Int = 0) async -> ViewerWindow {
        let viewer = ViewerWindow(groups: files.map { ImageGroup(primary: $0) }, startIndex: index, services: services), trash = trash
        viewer.fileOps = FileOps(metadata: services.metadataStore, backups: services.backupStore, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        let isShown = await Self.wait { viewer.navCoalescer.isIdle && viewer.displayedItem != nil }
        XCTAssertTrue(isShown)
        return viewer
    }

    static func wait(_ timeout: TimeInterval = 15, _ condition: @MainActor () async -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return true }
            try? await Task.sleep(for: .milliseconds(3))
        }
        return await condition()
    }

    /// Slow to read, so that stand-ins are used; or quick again.
    static func pngsTake(_ time: TimeInterval) async {
        for _ in 0..<DecodeStatsStore.sampleWindow { await DecodeStatsStore.shared.record(format: .png, duration: time) }
    }

    func drawn(_ viewer: ViewerWindow) -> String {
        guard let width = viewer.imageViewForTesting.currentDisplayForTesting?.texture.width else { return "nothing" }
        return names[width] ?? "\(width)"
    }
    func named(_ viewer: ViewerWindow) -> String { viewer.displayedItem?.shownURL.lastPathComponent ?? "nothing" }
}

@MainActor
final class ShownPhotoReviewTests: XCTestCase {

    /// Holds what waits for it until it is opened.
    @MainActor final class Gate {
        private var waiting: [CheckedContinuation<Void, Never>] = []
        private(set) var isOpen = false
        var isReached: Bool { !waiting.isEmpty }
        func wait() async { if !isOpen { await withCheckedContinuation { waiting.append($0) } } }
        func open() { isOpen = true; let all = waiting; waiting = []; all.forEach { $0.resume() } }
    }

    private var photos: WidthPhotos!

    override func setUp() async throws {
        ViewerWindow.watchFoldersForTesting = false
        MetalImageView.reduceMotionOverrideForTesting = false
        photos = try WidthPhotos()
    }
    override func tearDown() async throws {
        ViewerWindow.watchFoldersForTesting = true
        MetalImageView.reduceMotionOverrideForTesting = nil
        await WidthPhotos.pngsTake(0.005)
        photos.end()
    }

    /// Known and not mended yet. When it is, the test fails here, and the line goes.
    private func open(_ what: String) { XCTExpectFailure("open: " + what) }

    private func five() throws -> [URL] {
        try ["a", "c", "e", "g", "i"].enumerated().map { try photos.photo($1 + ".png", width: 64 + 32 * $0) }
    }

    private func swipeOn(_ view: MetalImageView, forward: Bool = true) {
        view.beginSwipe(isDirectionInverted: true, hasNext: true, hasPrevious: !forward)
        view.handleSwipe(amount: forward ? -0.2 : 0.2, phase: .changed, isComplete: false)
    }
    private func endSwipe(_ view: MetalImageView, forward: Bool = true) {
        view.handleSwipe(amount: forward ? -0.6 : 0.6, phase: .ended, isComplete: false)
        view.handleSwipe(amount: forward ? -1 : 1, phase: [], isComplete: true)
    }
    private func idle(_ viewer: ViewerWindow) async { let isIdle = await WidthPhotos.wait { viewer.navCoalescer.isIdle }; XCTAssertTrue(isIdle) }

    private func insert(_ url: URL, at index: Int, _ viewer: ViewerWindow) {
        viewer.list.insert([RemovedGroup(index: index, group: ImageGroup(primary: url))])
        viewer.syncListKeepingDisplayed()
    }

    // MARK: Swipe

    /// The fingers are up and the photo still slides in; a click in the strip goes elsewhere.
    func testAClickInTheStripWhileThePhotoStillSlides() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
        viewer.contentRootForTesting.filmstripForTesting.onSelectGlobal?(3)
        let gone = await WidthPhotos.wait { self.photos.named(viewer) == "g.png" }
        XCTAssertTrue(gone)
        view.handleSwipe(amount: -1, phase: [], isComplete: true)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer), "right after the slide")
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        XCTAssertEqual(photos.drawn(viewer), "g.png", "the last thing asked for")
    }

    /// The click is there, its photo is not yet.
    func testAClickInTheStripAndThenTheEndOfTheSlide() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting, gate = Gate()
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
        viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
        viewer.contentRootForTesting.filmstripForTesting.onSelectGlobal?(3)
        let asked = await WidthPhotos.wait { gate.isReached }
        XCTAssertTrue(asked)
        view.handleSwipe(amount: -1, phase: [], isComplete: true)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer), "right after the slide")
        gate.open()
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
    }

    /// The wheel over the strip is one step from the photo one sees: it ends the slide first.
    func testTheWheelOverTheStripWhileThePhotoSlides() async throws {
        for (isLetGo, names) in [(true, ["c.png", "e.png"]), (false, ["a.png", "c.png"])] {
            let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
            defer { viewer.close() }
            swipeOn(view)
            let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
            XCTAssertTrue(arrived)
            if isLetGo { view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false) }
            viewer.contentRootForTesting.filmstripForTesting.onScrollScrub?(1)
            XCTAssertFalse(view.isSwipeActiveForTesting)
            XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], [names[0], names[0]])
            view.handleSwipe(amount: -1, phase: [], isComplete: true)
            await idle(viewer)
            XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], [names[1], names[1]])
        }
    }

    /// The card of a broken photo comes up while the next one but one slides in.
    func testTheCardOfABrokenPhotoIsNotThatOfTheOneThatSlidesIn() async throws {
        let a = try photos.photo("a.png", width: 64), b = try photos.broken("b.png"), c = try photos.photo("c.png", width: 128)
        let viewer = await photos.open([a, b, c]), view = viewer.imageViewForTesting, gate = Gate()
        defer { viewer.close() }
        viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
        viewer.dispatch(.nextImage)                 // b.png is on its way, a.png on the screen
        let reached = await WidthPhotos.wait { gate.isReached }
        XCTAssertTrue(reached)
        swipeOn(view)                               // to c.png
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        gate.open()
        let card = await WidthPhotos.wait { viewer.contentRootForTesting.isShowingDecodeError }
        XCTAssertTrue(card)
        XCTAssertEqual(photos.named(viewer), "b.png")
        endSwipe(view)
        // Of b.png, or no card at all, and so until the next photo is read.
        XCTAssertEqual(viewer.contentRootForTesting.isShowingDecodeError, photos.named(viewer) == "b.png", photos.named(viewer))
        await idle(viewer)
        XCTAssertEqual(viewer.contentRootForTesting.isShowingDecodeError, photos.named(viewer) == "b.png", photos.named(viewer))
    }

    /// A change of the folder far from the photo leaves the swipe alone, one beside it ends it where it began.
    func testOnlyAChangeBesideThePhotoEndsTheSwipe() async throws {
        let files = try five(), viewer = await photos.open(files, at: 1), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        insert(try photos.photo("z.png", width: 320), at: 5, viewer)     // at the end
        XCTAssertTrue(view.isSwipeActiveForTesting)
        insert(try photos.photo("0.png", width: 352), at: 0, viewer)     // before the one before
        XCTAssertTrue(view.isSwipeActiveForTesting)
        await idle(viewer)
        XCTAssertTrue(view.isSwipeActiveForTesting)
        endSwipe(view)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])

        swipeOn(view)
        let again = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(again)
        let index = try XCTUnwrap(viewer.displayedItem?.listIndex)
        insert(try photos.photo("f.png", width: 384), at: index + 1, viewer)
        XCTAssertFalse(view.isSwipeActiveForTesting)
        XCTAssertNil(view.swipeDrawnRectsForTesting.neighbour)
        XCTAssertEqual(view.swipeDrawnRectsForTesting.current.midX, view.bounds.midX, accuracy: 1, "back in its place")
        endSwipe(view)
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
    }

    /// The list changes in the turn in which the photo has slid in.
    func testAChangeRightAfterTheSlide() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        insert(try photos.photo("z.png", width: 320), at: 5, viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        XCTAssertEqual(photos.drawn(viewer), "c.png", "the photo that slid in stays")
    }

    /// A photo is listed before it in that turn: the cursor stays with it, also for a moment.
    func testThePlaceOfThePhotoThatHasSlidInMoves() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        insert(try photos.photo("0.png", width: 320), at: 0, viewer)
        var places: Set<Int> = []
        let deadline = Date().addingTimeInterval(15)
        repeat { places.insert(viewer.intent.currentIndex); await Task.yield() } while !viewer.navCoalescer.isIdle && Date() < deadline
        XCTAssertEqual(places, [2])
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["c.png", "c.png"])
    }

    /// A swipe is a step as → is: the move that waits after a rating is off, and so is the second → that opens the next folder.
    func testASwipeCountsAsAStep() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        let serial = viewer.reviewDecisionSerial
        viewer.endOfFolderCue = EndOfFolderCue(direction: .previous, deadline: .distantFuture, folder: nil)
        endSwipe(view)
        XCTAssertNotEqual(viewer.reviewDecisionSerial, serial)
        XCTAssertNil(viewer.endOfFolderCue)
        await idle(viewer)
    }

    /// The same with a key: it is not lost.
    func testAChangeRightAfterAKey() async throws {
        let files = try five(), viewer = await photos.open(files)
        defer { viewer.close() }
        for (step, (key, name)) in [(ViewerAction.nextImage, "c.png"), (.lastImage, "i.png"), (.prevImage, "g.png"), (.firstImage, "a.png")].enumerated() {
            viewer.dispatch(key)
            insert(try photos.photo("0\(step).png", width: 320 + step), at: 0, viewer)
            await idle(viewer)
            XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], [name, name], "the key counts")
            viewer.list.remove(primaries: [viewer.groups[0].primary])
            viewer.syncListKeepingDisplayed()
            await idle(viewer)
        }
        // Two in one turn are two steps.
        viewer.dispatch(.nextImage); viewer.dispatch(.nextImage)
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
    }

    /// Swipes in one turn, to the end of the list and back.
    func testManySwipesInARow() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        for (step, forward) in [true, true, true, true, false, false, true].enumerated() {
            view.beginSwipe(isDirectionInverted: true, hasNext: viewer.contentRootForTesting.canNavigate?(true) ?? false,
                            hasPrevious: viewer.contentRootForTesting.canNavigate?(false) ?? false)
            view.handleSwipe(amount: forward ? -0.2 : 0.2, phase: .changed, isComplete: false)
            let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
            XCTAssertTrue(arrived, "\(step): a black page slides in")
            endSwipe(view, forward: forward)
            XCTAssertEqual(photos.named(viewer), photos.drawn(viewer), "\(step)")
        }
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["g.png", "g.png"])
        XCTAssertEqual(viewer.intent.currentIndex, 3)
    }

    /// The next swipe begins in the turn in which the last one ends (as `trackSwipe` does it); the fingers move a moment later.
    func testASwipeThatFinishesTheLastOne() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        for (step, name) in ["c.png", "e.png", "g.png"].enumerated() {
            swipeOn(view)
            let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
            XCTAssertTrue(arrived, "\(step)")
            view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
            view.finishActiveSwipe()
            XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], [name, name])
            view.beginSwipe(isDirectionInverted: true, hasNext: true, hasPrevious: true)
            for _ in 0..<30 { await Task.yield() }
        }
        view.cancelActiveSwipe()
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["g.png", "g.png"])
    }

    /// → goes to the last photo, which is slow; a swipe on the one still seen goes past the end.
    func testASwipePastTheEndWhileTheLastPhotoIsRead() async throws {
        let files = try five(), viewer = await photos.open(Array(files.prefix(2))), view = viewer.imageViewForTesting, gate = Gate()
        defer { viewer.close() }
        viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
        viewer.dispatch(.nextImage)
        let reached = await WidthPhotos.wait { gate.isReached }
        XCTAssertTrue(reached)
        XCTAssertEqual(viewer.contentRootForTesting.canNavigate?(true), true)
        swipeOn(view)
        endSwipe(view)
        gate.open()
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["c.png", "c.png"])
    }

    /// ⌫ in the very turn in which the photo has slid in.
    func testDeleteRightAfterASwipe() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), ["c.png"])
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
    }

    /// A new list (another folder, a Rename, an Undo) while a photo slides in.
    func testANewListDuringASwipe() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        viewer.setGroups([files[0], files[3], files[4]].map { ImageGroup(primary: $0) }, startIndex: 0)
        endSwipe(view)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["a.png", "a.png"])
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["a.png", "a.png"])
    }

    /// The decode queue still has the list from before: what it has at that place is not the photo that slides in.
    func testANeighbourFromTheListBefore() async throws {
        for isRead in [true, false] {
            let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
            defer { viewer.close() }
            let other = [files[0], files[3], files[4]].map { FileImageSource(url: $0) }
            await viewer.navigation.setNavigation(list: other, currentIndex: 0)
            if isRead {
                let isThere = await WidthPhotos.wait { await viewer.navigation.cachedEntry(at: 1) != nil }
                XCTAssertTrue(isThere)
            } else { await viewer.navigation.decodeQueue.evict(url: files[3]) }
            swipeOn(view)
            // Both answers (the photo, then its stand-in) have had their turn when the stand-in is there.
            let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
            XCTAssertTrue(arrived)
            _ = await viewer.navigation.prioritizeNeighbour(at: 1)
            for _ in 0..<100 { await Task.yield() }
            XCTAssertEqual(view.swipeNeighbourForTesting?.texture.width, 96, "c.png, not g.png")
            view.cancelActiveSwipe()
        }
    }

    /// The window has nothing on the screen yet and the queue has another list.
    func testTheFirstPhotoFromTheListBefore() async throws {
        let files = try five(), viewer = await photos.open(files)
        defer { viewer.close() }
        await viewer.navigation.setNavigation(list: [FileImageSource(url: files[3])], currentIndex: 0)
        let isThere = await WidthPhotos.wait { await viewer.navigation.cachedEntry(at: 0) != nil }
        XCTAssertTrue(isThere)
        viewer.displayedItem = nil
        let isPainted = await viewer.paintReadyFirstPhoto()
        XCTAssertFalse(isPainted)
        XCTAssertEqual(photos.drawn(viewer), "a.png")
    }

    /// Nothing had arrived: the canvas is empty and has the name of the new photo.
    func testAnEmptyCanvasAndDelete() async throws {
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
        view.handleSwipe(amount: -1, phase: [], isComplete: true)
        XCTAssertEqual(view.lastSwipeHandOverForTesting, .nothing)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["c.png", "nothing"])
        viewer.dispatch(.rotateRight)      // of a picture nobody sees
        await viewer.waitForOrientationWrites()
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        // The title says c.png, and nothing else is to be seen: never the photo before.
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), ["c.png"])
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
    }

    /// A turn waits to be written when the next photo slides in.
    func testATurnThatWaitsBelongsToThePhotoBefore() async throws {
        ViewerWindow.orientationWriteDelay = .seconds(120)
        defer { ViewerWindow.orientationWriteDelay = .milliseconds(500) }
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 128, type: .jpeg)
        let viewer = await photos.open([a, b]), view = viewer.imageViewForTesting
        defer { viewer.close() }
        let first = try Data(contentsOf: a), second = try Data(contentsOf: b)
        viewer.dispatch(.rotateRight)
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        XCTAssertNil(viewer.pendingOrientation, "written, not kept for the photo that slid in")
        await viewer.waitForOrientationWrites()
        XCTAssertNotEqual(try Data(contentsOf: a), first)
        XCTAssertEqual(try Data(contentsOf: b), second)
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["b.jpg", "b.jpg"])
    }

    // MARK: No end

    /// The decode queue has another list for good, and nothing else will change it.
    func testAListTheQueueDoesNotHaveIsMendedOnce() async throws {
        let files = try five(), viewer = await photos.open(files)
        defer { viewer.close() }
        await viewer.navigation.setNavigation(list: files.reversed().map { FileImageSource(url: $0) }, currentIndex: 4)
        var asked = 0
        viewer.beforePaintForTesting = { if $0 == .decode { asked += 1 } }
        viewer.dispatch(.nextImage)
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["c.png", "c.png"])
        XCTAssertEqual(asked, 2, "asked for once more, and that is all")
        XCTAssertTrue(viewer.contentRootForTesting.emptyStateChromeHiddenForTesting.badge)
    }

    /// Names that are the same for the disk and not for a program; a name twice; a folder through a link.
    func testOddNamesEnd() async throws {
        let e = try photos.photo("\u{00e9}.png", width: 96), a = try photos.photo("a.png", width: 64), b = try photos.photo("b.png", width: 128)
        let link = photos.root.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: photos.dir)
        let other = photos.dir.appendingPathComponent("e\u{0301}.png")
        for list in [[a, other, b], [a, e, other, b], [a, photos.dir.appendingPathComponent("B.PNG"), b], [a, a, b], [a, link.appendingPathComponent("b.png"), b]] {
            let viewer = await photos.open(list)
            var asked = 0
            viewer.beforePaintForTesting = { if $0 == .decode { asked += 1 } }
            for step in 1..<list.count {
                viewer.dispatch(.nextImage)
                await idle(viewer)
                XCTAssertEqual(viewer.imageViewForTesting.sourceID, viewer.displayedItem?.group.primary.absoluteString)
                XCTAssertEqual(asked, step)
                viewer.syncListKeepingDisplayed()
                await idle(viewer)
                XCTAssertEqual(asked, step, "a look at the list asks for nothing")
            }
            viewer.close()
        }
    }

    // MARK: Keys

    /// ⌫ and stars right after a Rename, before the photo is drawn again.
    func testKeysRightAfterARename() async throws {
        let files = try five(), viewer = await photos.open(files), gate = Gate()
        defer { viewer.close() }
        viewer.renameResponderForTesting = { _ in "new" }
        viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
        viewer.dispatch(.rename)
        let renamed = await WidthPhotos.wait { viewer.groups[0].primary.lastPathComponent == "new.png" }
        XCTAssertTrue(renamed)
        photos.names[64] = "new.png"
        XCTAssertEqual(photos.named(viewer), "new.png", "the name of the photo one sees")
        viewer.dispatch(.rate(4))
        await CullingUndo.waitForPendingWrites()
        let new = photos.dir.appendingPathComponent("new.png")
        let stars = await photos.services.metadataStore.records(for: [new])[new]?.rating
        XCTAssertEqual(stars, 4, "the stars are for the photo one sees")
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), ["new.png"], "Delete is not ignored")
        gate.open()
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
    }

    /// Edit and the Live Photo go on with the new name; Undo has the old ones back.
    func testEditAndTheMovieAfterARename() async throws {
        let files = try five(), movie = photos.dir.appendingPathComponent("a.mov")
        try Data("movie".utf8).write(to: movie)
        let viewer = await photos.open([files[1]])
        defer { viewer.close() }
        viewer.setGroups([ImageGroup(primary: files[0], companions: [.init(url: movie, kind: .livePhotoMovie)])] + files.dropFirst().map { ImageGroup(primary: $0) }, startIndex: 0)
        await idle(viewer)
        XCTAssertEqual(viewer.contentRootForTesting.livePhotoMovie, movie)
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        await viewer.waitForPendingFileWork()
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), "new.png")
        XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto)
        XCTAssertEqual(viewer.contentRootForTesting.livePhotoMovie?.lastPathComponent, "new.mov")
        viewer.performUndo()
        await viewer.waitForPendingFileWork()
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["a.png", "a.png"])
        XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto)
        XCTAssertEqual(viewer.contentRootForTesting.livePhotoMovie, movie)
    }

    /// The photo one sees is gone, nobody has told the window, and another photo gets its name.
    func testARenameToTheNameOfTheGonePhotoOneSees() async throws {
        for index in [0, 4] {
            let files = try five(), viewer = await photos.open(files, at: index)
            defer { viewer.close() }
            try FileManager.default.removeItem(at: files[index])
            viewer.rename(viewer.groups[2], to: files[index].deletingPathExtension().lastPathComponent, registerUndo: true)
            await viewer.waitForPendingFileWork()
            let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
            XCTAssertTrue(ended)
            XCTAssertEqual(viewer.groups.count, 4)
            let name = try XCTUnwrap(viewer.displayedItem?.shownURL)
            let source = try XCTUnwrap(CGImageSourceCreateWithURL(name as CFURL, nil)), all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
            XCTAssertEqual(viewer.imageViewForTesting.currentDisplayForTesting?.texture.width, all?[kCGImagePropertyPixelWidth] as? Int, name.lastPathComponent)
        }
    }

    /// A turn pressed while the Rename waits goes to the same photo, and Undo has the old name back.
    func testATurnThatWaitsAndARename() async throws {
        ViewerWindow.orientationWriteDelay = .seconds(120)
        defer { ViewerWindow.orientationWriteDelay = .milliseconds(500) }
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 128, type: .jpeg)
        let viewer = await photos.open([a, b]), gate = Gate(), other = try Data(contentsOf: b)
        defer { viewer.close() }
        func orientation(_ url: URL) -> Int? {
            CGImageSourceCreateWithURL(url as CFURL, nil).flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }.map { $0[kCGImagePropertyOrientation] as? Int ?? 1 }
        }
        viewer.trashChain = Task { await gate.wait() }
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        viewer.dispatch(.rotateRight)
        XCTAssertEqual(viewer.pendingOrientation?.url, a)
        gate.open()
        await viewer.waitForPendingFileWork()
        let new = photos.dir.appendingPathComponent("new.jpg")
        XCTAssertEqual(viewer.pendingOrientation?.url.lastPathComponent, "new.jpg")
        viewer.flushPendingOrientation()
        await viewer.waitForOrientationWrites()
        XCTAssertEqual(orientation(new), 6)
        let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertTrue(ended)
        XCTAssertEqual(photos.named(viewer), "new.jpg")
        viewer.performUndo()                    // of the turn
        await viewer.waitForOrientationWrites()
        viewer.performUndo()                    // of the Rename
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(photos.named(viewer), "a.jpg")
        XCTAssertEqual(orientation(a), 1)
        XCTAssertEqual(try Data(contentsOf: b), other)
        await idle(viewer)
        XCTAssertFalse(viewer.contentRootForTesting.isShowingDecodeError)
    }

    /// The file gets another name while it is read: the reading fails, and the card comes up before the
    /// window hears of the name. Then the photo is read again. One that is broken keeps its card.
    func testARenameWhileThePhotoIsRead() async throws {
        for (isBroken, isThereAndBack) in [(false, false), (false, true), (true, false)] {
            await WidthPhotos.pngsTake(1)
            photos.end()
            photos = try WidthPhotos()
            let files = try five(), old = files[4], new = photos.dir.appendingPathComponent("new.png")
            if isBroken { try Data("not a photo".utf8).write(to: old) }
            let viewer = await photos.open(files)
            defer { viewer.close() }
            viewer.watchedFolderPath = photos.dir.standardizedFileURL.path
            var isMoved = false
            viewer.beforePaintForTesting = { [weak viewer] in
                guard $0 == .decode, !isMoved else { return }
                isMoved = true
                if !isBroken {
                    // Its stand-in is on the screen: the window knows the file.
                    let isStandIn = await WidthPhotos.wait { viewer?.displayedItem?.shownURL == old }
                    XCTAssertTrue(isStandIn)
                }
                await viewer?.navigation.decodeQueue.evict(url: old)
                try? FileManager.default.moveItem(at: old, to: new)
            }
            viewer.dispatch(.lastImage)
            let hasFailed = await WidthPhotos.wait { viewer.navCoalescer.isIdle && viewer.contentRootForTesting.isShowingDecodeError }
            XCTAssertTrue(hasFailed)
            viewer.handleFolderChange(FolderChange(renamed: [.init(from: old, to: new)]), in: photos.dir)
            if isThereAndBack {
                try FileManager.default.moveItem(at: new, to: old)
                viewer.handleFolderChange(FolderChange(renamed: [.init(from: new, to: old)]), in: photos.dir)
            }
            let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
            XCTAssertTrue(ended)
            let note = "broken \(isBroken), there and back \(isThereAndBack)"
            XCTAssertEqual(photos.named(viewer), isThereAndBack ? old.lastPathComponent : "new.png", note)
            XCTAssertEqual(viewer.contentRootForTesting.isShowingDecodeError, isBroken, note)
            if !isBroken {
                XCTAssertEqual(viewer.imageViewForTesting.currentDisplayForTesting?.texture.width, photos.names.first { $0.value == old.lastPathComponent }?.key, note)
                XCTAssertTrue(viewer.imageViewForTesting.showsPhotoNotStandIn, note)
                XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto, note)
            }
        }
    }

    /// Another photo has taken the file's place, nobody has told the window, and that one is renamed: it is shown.
    func testARenameOfAFileThatIsAnother() async throws {
        let files = try five(), viewer = await photos.open(files)
        defer { viewer.close() }
        try FileManager.default.removeItem(at: files[0])
        try photos.photo("a.png", width: 500)
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        await viewer.waitForPendingFileWork()
        let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertTrue(ended)
        XCTAssertEqual(photos.named(viewer), "new.png")
        XCTAssertEqual(viewer.imageViewForTesting.currentDisplayForTesting?.texture.width, 500)
        XCTAssertFalse(viewer.contentRootForTesting.isShowingDecodeError)
    }

    /// The photo waits for the Trash behind other work, and another program adds a photo meanwhile.
    func testAPhotoOnItsWayToTheTrashIsNotListedAgain() async throws {
        let files = try five(), viewer = await photos.open(files), gate = Gate()
        defer { viewer.close() }
        viewer.trashChain = Task { await gate.wait() }
        viewer.dispatch(.deleteToTrash)
        XCTAssertEqual(viewer.groups.count, 4)
        try photos.photo("z.png", width: 320)
        viewer.insertAddedFiles(in: photos.dir)
        let listed = await WidthPhotos.wait { viewer.scansForTesting == 0 && viewer.groups.contains { $0.primary.lastPathComponent == "z.png" } }
        XCTAssertTrue(listed)
        gate.open()
        await viewer.waitForPendingTrash()
        await idle(viewer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), ["a.png"])
        XCTAssertFalse(viewer.groups.contains { $0.primary == files[0] }, "a.png is in the Trash and still listed")
    }

    /// A stand-in is on the screen, and another photo takes its file's place.
    func testDeleteOfAStandInWhoseFileIsAnother() async throws {
        open("nothing is known of the file of a stand-in")
        await WidthPhotos.pngsTake(1)
        let files = try five(), viewer = await photos.open(files), gate = Gate()
        defer { viewer.close() }
        viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
        await viewer.navigation.decodeQueue.setBackground(true)     // it reads nothing ahead
        viewer.dispatch(.nextImage)
        let standIn = await WidthPhotos.wait { self.photos.drawn(viewer) == "c.png" }
        XCTAssertTrue(standIn)
        XCTAssertFalse(viewer.imageViewForTesting.showsPhotoNotStandIn)
        try FileManager.default.moveItem(at: files[1], to: photos.root.appendingPathComponent("away.png"))
        try photos.photo("c.png", width: 500)
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), [], "nobody has seen that photo")
        gate.open()
        await idle(viewer)
    }

    /// Another program renames the photo one sees: Edit is still there.
    func testEditAfterAnotherProgramRenamedThePhoto() async throws {
        ViewerWindow.watchFoldersForTesting = true
        let files = try five(), viewer = await photos.open(files)
        defer { viewer.close() }
        viewer.folderWatcher?.stop()
        XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto)
        let new = photos.dir.appendingPathComponent("b.png")
        try FileManager.default.moveItem(at: files[0], to: new)
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: files[0], to: new)]), in: photos.dir)
        let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertTrue(ended)
        photos.names[64] = "b.png"
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["b.png", "b.png"])
        XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto, "Edit stays grey: the photo is still loading")
    }

    /// The photo has just slid in, and what the view knows is still the one before: that does not get the new name.
    func testARenameRightAfterASwipe() async throws {
        ViewerWindow.watchFoldersForTesting = true
        let files = try five(), viewer = await photos.open(files), view = viewer.imageViewForTesting
        defer { viewer.close() }
        viewer.folderWatcher?.stop()
        swipeOn(view)
        let arrived = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        let new = photos.dir.appendingPathComponent("d.png")
        try FileManager.default.moveItem(at: files[1], to: new)
        endSwipe(view)
        viewer.handleFolderChange(FolderChange(renamed: [.init(from: files[1], to: new)]), in: photos.dir)
        XCTAssertEqual(view.sourceID, files[0].absoluteString)
        let ended = await WidthPhotos.wait { viewer.navCoalescer.isIdle && !viewer.isSettling }
        XCTAssertTrue(ended)
        photos.names[96] = "d.png"
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["d.png", "d.png"])
        XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto)
    }

    // MARK: Strip

    /// The strip still has the cells of the list before.
    func testAClickInTheStripWhenTheListHasChanged() async throws {
        let files = try five(), viewer = await photos.open(files), strip = viewer.contentRootForTesting.filmstripForTesting
        defer { viewer.close() }
        let built = await WidthPhotos.wait { strip.cellFileNamesForTesting.count == 5 }
        XCTAssertTrue(built)
        insert(try photos.photo("b.png", width: 320), at: 1, viewer)
        XCTAssertEqual(strip.cellFileNamesForTesting[2], "e.png")
        strip.onSelectGlobal?(2)
        await idle(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        XCTAssertEqual(photos.drawn(viewer), "e.png", "the photo of the cell that was clicked")
        // Its photo is not listed any more: another one is not what was clicked.
        let isNew = await WidthPhotos.wait { strip.cellFileNamesForTesting[4] == "g.png" }
        XCTAssertTrue(isNew)
        viewer.list.remove(primaries: [files[3]])
        viewer.syncListKeepingDisplayed()
        strip.onSelectGlobal?(4)
        await idle(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
    }

    /// A cell of a pair is dragged out as the pair, whichever file it shows.
    func testADragOfAPair() async throws {
        var files = try five()
        let raw = photos.dir.appendingPathComponent("a.dng")
        try FileManager.default.copyItem(at: files[0], to: raw)
        let pair = ImageGroup(primary: files.removeFirst(), companions: [.init(url: raw, kind: .raw)])
        let viewer = await photos.open([files[0]]), strip = viewer.contentRootForTesting.filmstripForTesting
        defer { viewer.close() }
        viewer.setGroups([pair] + files.map { ImageGroup(primary: $0) }, startIndex: 0)
        let paired = await WidthPhotos.wait { viewer.navCoalescer.isIdle && strip.cellFileNamesForTesting[0] == "a.png" }
        XCTAssertTrue(paired)
        XCTAssertNotNil(strip.dragItem(for: 0))
        viewer.swapShownSource(at: 0, to: raw, group: pair)
        XCTAssertNotNil(strip.dragItem(for: 0))
        let isRAW = await WidthPhotos.wait { viewer.navCoalescer.isIdle && strip.cellFileNamesForTesting[0] == "a.dng" }
        XCTAssertTrue(isRAW)
        XCTAssertNotNil(strip.dragItem(for: 0))
        XCTAssertNil(strip.dragItem(for: 99))
        // The strip builds its cells a moment later: no cell, no reason to refuse.
        viewer.setGroups([ImageGroup(primary: files[2])], startIndex: 0)
        XCTAssertNil(strip.dragItem(for: 0))
        await idle(viewer)
        let ends = await WidthPhotos.wait { strip.dragItem(for: 0) != nil }
        XCTAssertTrue(ends)
    }

    // MARK: Compare

    /// At 100 % a pane goes to another photo, and the large picture of that one is there before its small one.
    func testAKeyInCompareBeforeThePhotoIsRead() async throws {
        let presents = CompareWindow.presentsWindows
        CompareWindow.presentsWindows = false
        defer { CompareWindow.presentsWindows = presents }
        let files = try (0..<4).map { try photos.photo("\($0).png", width: 4000 + 100 * $0) }
        let window = CompareWindow.open(CompareRequest(list: files.map { ImageGroup(primary: $0) }, shown: [0, 1], truncated: false),
                                        services: photos.services, origin: nil, frame: NSRect(x: 40, y: 60, width: 1000, height: 560))
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        let pane = window.panes[0], view = pane.view.imageView, gate = Gate()
        let loaded = await WidthPhotos.wait { window.panes.allSatisfy { $0.loadedURL != nil } }
        XCTAssertTrue(loaded)
        let before = pane.listTask
        pane.listTask = Task { await before?.value; await gate.wait() }
        pane.index = 2
        window.load(pane)
        view.setPixelScale(1, anchor: nil)
        window.requestFullResolutionIfNeeded(pane)
        await pane.fullResTask?.value
        // Nothing may be done to it yet.
        window.focus(0)
        window.trashFocused()
        XCTAssertEqual(window.list.count, 4)
        gate.open()
        let ended = await WidthPhotos.wait { pane.loadedURL == files[2] }
        XCTAssertTrue(ended)
        let isLarge = await WidthPhotos.wait { view.currentDisplayForTesting?.texture.width == 4200 }
        XCTAssertTrue(isLarge, "\(view.currentDisplayForTesting?.texture.width ?? 0)")
        XCTAssertEqual(view.sourceID, files[2].absoluteString)
    }
}

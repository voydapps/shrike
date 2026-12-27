//
//  ShownPhotoTests.swift
//  ShrikeUITests
//
//  The picture on the screen and the photo the window names are one and the
//  same, also in the moment when the list changes while a picture is on its
//  way: what is pressed then is done to the photo one sees. No window is shown.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeRendering

@MainActor
final class ShownPhotoTests: XCTestCase {

    /// Holds one paint until the list changes.
    @MainActor private final class Hold {
        private var waiting: CheckedContinuation<Void, Never>?
        private(set) var isOpen = false
        var isReached: Bool { waiting != nil }
        func wait() async { if !isOpen, waiting == nil { await withCheckedContinuation { waiting = $0 } } }
        func open() { isOpen = true; waiting?.resume(); waiting = nil }
    }

    private var root: URL!
    private var dir: URL!
    private var target: URL!
    private var trash: URL!
    private var services: ShrikeServices!
    /// Each photo has its own width: that is how a test sees which picture is drawn.
    private let widths = ["a.png": 64, "n.png": 96, "t.png": 128]

    override func setUp() async throws {
        root = TestScratch.directory.appendingPathComponent("shown-photo-\(UUID().uuidString)", isDirectory: true)
        ViewerWindow.watchFoldersForTesting = false   // the tests tell what is new
    }

    /// Stand-ins are for photos that are slow to read: what is known of PNG files says so.
    private func pngsTake(_ time: TimeInterval) async {
        for _ in 0..<DecodeStatsStore.sampleWindow { await DecodeStatsStore.shared.record(format: .png, duration: time) }
    }

    override func tearDown() async throws {
        ViewerWindow.watchFoldersForTesting = true
        await pngsTake(0.005)
        try? FileManager.default.removeItem(at: root)
    }

    /// Fresh folders with a.png and t.png.
    private func start() async throws -> ViewerWindow {
        let run = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        dir = run.appendingPathComponent("Photos", isDirectory: true)
        target = run.appendingPathComponent("Target", isDirectory: true)
        trash = run.appendingPathComponent("FakeTrash", isDirectory: true)
        for folder in [dir!, target!, trash!] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let groups = [try photo("a.png"), try photo("t.png")].map { ImageGroup(primary: $0) }
        services = ShrikeServices(thumbnailCache: try ThumbnailCache(diskURL: run.appendingPathComponent("thumbs", isDirectory: true)),
                                  metadataStore: MetadataStore.openWithFallback(primary: run.appendingPathComponent("meta.sqlite"), fallback: nil))
        services.backupStore = BackupStore(root: run.appendingPathComponent("Backups", isDirectory: true))
        let viewer = ViewerWindow(groups: groups, startIndex: 0, services: services), trash = trash!
        viewer.fileOps = FileOps(metadata: services.metadataStore, backups: services.backupStore, watchers: nil, trashItem: { url in
            let to = trash.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            return to
        })
        viewer.renameResponderForTesting = { _ in "new" }
        let shown = await waitUntil { viewer.navCoalescer.isIdle && self.drawn(viewer) == "a.png" && viewer.displayedItem != nil }
        XCTAssertTrue(shown)
        return viewer
    }

    private func photo(_ name: String, width: Int? = nil) throws -> URL {
        let url = dir.appendingPathComponent(name), width = width ?? widths[name]!
        let context = CGContext(data: nil, width: width, height: 48, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.7, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: 48))
        let file = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(file))
        return url
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return condition()
    }

    /// The photo whose picture is on the canvas.
    private func drawn(_ viewer: ViewerWindow) -> String {
        let width = viewer.imageViewForTesting.currentDisplayForTesting?.texture.width
        return widths.first { $0.value == width }?.key ?? "nothing (\(width ?? 0))"
    }

    private func named(_ viewer: ViewerWindow) -> String { viewer.displayedItem?.group.primary.lastPathComponent ?? "nothing" }

    /// The photos that are gone, changed or rated.
    private func touched(_ before: [String: Data]) async -> [String] {
        var names: [String] = []
        for (name, data) in before.sorted(by: { $0.key < $1.key }) {
            let url = dir.appendingPathComponent(name)
            let rating = await services.metadataStore.records(for: [url])[url]?.rating ?? 0
            if (try? Data(contentsOf: url)) != data || rating > 0 { names.append(name) }
        }
        return names
    }

    /// → was pressed, and t.png is on its way. In the very turn in which it would be
    /// drawn, n.png is listed before it: the place of t.png is that of n.png now.
    func testAKeyPressedWhenTheListChangesIsForThePhotoOneSees() async throws {
        let actions: [(String, @MainActor (ViewerWindow) async -> Void, @MainActor (ViewerWindow) async -> Void)] = [
            ("Delete", { $0.dispatch(.deleteToTrash) }, { await $0.waitForPendingTrash() }),
            ("Rename", { $0.dispatch(.rename) }, { await $0.waitForPendingFileWork() }),
            ("Move", { [target = { self.target! }] in $0.transfers.slots.setLast(target(), for: .move); $0.fileToFolder(.move, .last) },
             { await $0.waitForPendingFileWork() }),
            ("Rate", { $0.dispatch(.rate(4)) }, { _ in }),
            ("Rotate", { $0.dispatch(.rotateRight) }, { await $0.waitForOrientationWrites() }),
        ]
        for step in [ViewerWindow.PaintStep.photo, .standIn] {
            for (what, press, end) in actions {
                await pngsTake(step == .standIn ? 1 : 0.005)
                let viewer = try await start(), hold = Hold(), decode = Hold(), next = Hold()
                viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
                let label = "\(what), \(step)"
                var asked = 0
                viewer.beforePaintForTesting = {
                    if $0 == step { return await hold.wait() }
                    guard $0 == .decode else { return }
                    asked += 1
                    // The second time it is asked for in the new list: the key comes first.
                    if asked > 1 { await next.wait() } else if step == .standIn { await decode.wait() }
                }
                // Not read ahead: the stand-in comes first. (`evict` alone reads it again at once.)
                if step == .standIn { await viewer.navigation.decodeQueue.setBackground(true) }
                viewer.dispatch(.nextImage)
                let reached = await waitUntil { hold.isReached }
                XCTAssertTrue(reached, label)
                _ = try photo("n.png")
                let before = try Dictionary(uniqueKeysWithValues: widths.keys.map { ($0, try Data(contentsOf: dir.appendingPathComponent($0))) })
                // In this order on the main thread: the list changes, the held paint, the key.
                viewer.beforeInsertForTesting = { hold.open() }
                viewer.insertAddedFiles(in: dir)
                let isNext = await waitUntil { next.isReached }
                XCTAssertTrue(isNext, label)
                XCTAssertEqual(viewer.groups.count, 3, label)
                let seen = drawn(viewer)
                XCTAssertEqual(named(viewer), seen, "\(label): the name of the window and the picture")
                await press(viewer)
                next.open()
                decode.open()
                await end(viewer)
                var changed: [String] = []
                let deadline = Date().addingTimeInterval(5)
                repeat { changed = await touched(before) } while changed.isEmpty && Date() < deadline
                XCTAssertEqual(changed, [seen], "\(label): the photo one saw, and no other")
                // Delete and Move go on to the next photo, the others to the one that was asked for.
                // (The photo that was renamed is new.png; on a busy machine that can be the one that was asked for.)
                let ended = await waitUntil { viewer.navCoalescer.isIdle && (self.named(viewer) == "new.png" ? seen : self.named(viewer)) == self.drawn(viewer) }
                XCTAssertTrue(ended, "\(label): \(named(viewer)), \(drawn(viewer))")
                if ["Rate", "Rotate"].contains(what) { XCTAssertEqual(drawn(viewer), "t.png", label) }
                viewer.close()
            }
        }
    }

    // MARK: Swipe

    /// Lists n.png at `index`, as a report about the folder does.
    private func list(_ url: URL, at index: Int, in viewer: ViewerWindow) {
        viewer.list.insert([RemovedGroup(index: index, group: ImageGroup(primary: url))])
        viewer.syncListKeepingDisplayed()
    }

    private func swipeOn(_ view: MetalImageView) {
        view.beginSwipe(isDirectionInverted: true, hasNext: true, hasPrevious: false)
        view.handleSwipe(amount: -0.2, phase: .changed, isComplete: false)
    }

    private func endSwipe(_ view: MetalImageView) {
        view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
        view.handleSwipe(amount: -1.0, phase: [], isComplete: true)
    }

    /// The photo that slid in has its name in the same moment, not when the navigation is done.
    func testTheEndOfASwipeNamesThePhotoThatSlidIn() async throws {
        let viewer = try await start(), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await waitUntil { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        XCTAssertEqual(drawn(viewer), "t.png")
        XCTAssertEqual(named(viewer), "t.png")
        let ended = await waitUntil { viewer.navCoalescer.isIdle }
        XCTAssertTrue(ended)
        XCTAssertEqual([named(viewer), drawn(viewer)], ["t.png", "t.png"])
    }

    /// Another photo has the place of the one that slides in: the swipe ends where it began.
    func testAPhotoListedDuringASwipe() async throws {
        let viewer = try await start(), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        let arrived = await waitUntil { view.swipeNeighbourForTesting?.texture.width == self.widths["t.png"] }
        XCTAssertTrue(arrived)
        list(try photo("n.png"), at: 1, in: viewer)
        endSwipe(view)
        XCTAssertEqual(named(viewer), drawn(viewer))
        let ended = await waitUntil { viewer.navCoalescer.isIdle }
        XCTAssertTrue(ended)
        XCTAssertEqual(named(viewer), drawn(viewer))
    }

    /// The same, and the picture for the first swipe comes when the next one runs.
    func testThePictureOfAnEarlierSwipeIsNotForTheNextOne() async throws {
        let viewer = try await start(), view = viewer.imageViewForTesting
        defer { viewer.close() }
        swipeOn(view)
        list(try photo("n.png"), at: 1, in: viewer)
        view.cancelActiveSwipe()
        swipeOn(view)
        let deadline = Date().addingTimeInterval(10)
        while view.swipeNeighbourForTesting == nil, Date() < deadline { await Task.yield() }
        XCTAssertEqual(view.swipeNeighbourForTesting?.texture.width, widths["n.png"])
        view.cancelActiveSwipe()
    }

    // MARK: Drawn again

    /// The decode queue gets a new list a moment after the window: what it answers
    /// from the one before is not drawn as the photo that is shown.
    func testADecodeFromTheListBeforeIsNotDrawn() async throws {
        let viewer = try await start(), view = viewer.imageViewForTesting
        defer { viewer.close() }
        let before = viewer.groups.map { FileImageSource(url: $0.primary) }
        list(try photo("n.png"), at: 0, in: viewer)
        let synced = await waitUntil { viewer.navCoalescer.isIdle }
        XCTAssertTrue(synced)
        await viewer.navigation.setNavigation(list: before, currentIndex: 0)
        await viewer.redrawDisplayedKeepingViewNow()
        XCTAssertEqual([named(viewer), drawn(viewer)], ["a.png", "a.png"])

        // The large picture at a zoom, too. The file is larger than its texture now.
        _ = try photo("a.png", width: 4000)
        _ = try photo("t.png", width: 5000)
        await viewer.navigation.setNavigation(list: viewer.groups.map { FileImageSource(url: $0.primary) }, currentIndex: 1)
        viewer.setContentSize(NSSize(width: 800, height: 600))
        await viewer.navigation.decodeQueue.setMaxLongEdge(1000)
        await viewer.redrawDisplayedKeepingViewNow()
        view.sourcePixelSize = CGSize(width: 4000, height: 48)
        await viewer.navigation.setNavigation(list: before, currentIndex: 0)
        view.zoomToFit()
        view.setPixelScale(1, anchor: nil)
        viewer.requestFullResolutionIfNeeded()
        let load = try XCTUnwrap(viewer.fullResTask, "nothing large was asked for")
        await load.value
        XCTAssertNotEqual(view.currentDisplayForTesting?.texture.width, 5000, "the large picture of t.png is on the screen as a.png")
    }

    /// The RAW of a pair is on the screen when the next photo slides in; the way back shows the JPEG again.
    func testASwipeAwayFromARAW() async throws {
        let viewer = try await start(), view = viewer.imageViewForTesting
        defer { viewer.close() }
        let raw = dir.appendingPathComponent("a.dng")
        try FileManager.default.copyItem(at: dir.appendingPathComponent("a.png"), to: raw)
        let pair = ImageGroup(primary: viewer.groups[0].primary, companions: [.init(url: raw, kind: .raw)])
        viewer.setGroups([pair, viewer.groups[1]], startIndex: 0)
        let paired = await waitUntil { viewer.navCoalescer.isIdle && viewer.displayedItem?.group == pair }
        XCTAssertTrue(paired)
        viewer.swapShownSource(at: 0, to: raw, group: pair)
        let isRAW = await waitUntil { viewer.navCoalescer.isIdle && viewer.displayedItem?.isRAWShown == true }
        XCTAssertTrue(isRAW)
        swipeOn(view)
        let arrived = await waitUntil { view.swipeNeighbourForTesting != nil }
        XCTAssertTrue(arrived)
        endSwipe(view)
        XCTAssertEqual([named(viewer), drawn(viewer)], ["t.png", "t.png"])
        let ended = await waitUntil { viewer.navCoalescer.isIdle }
        XCTAssertTrue(ended)
        viewer.dispatch(.prevImage)
        let back = await waitUntil { viewer.navCoalescer.isIdle && self.named(viewer) == "a.png" }
        XCTAssertTrue(back)
        XCTAssertEqual(viewer.displayedItem?.isRAWShown, false)
        XCTAssertEqual(view.sourceID, pair.primary.absoluteString)
    }

    /// The strip gets the new list a moment later: a cell is not dragged out as another photo.
    func testADragFromTheStripIsThePhotoOfTheCell() async throws {
        let viewer = try await start(), strip = viewer.contentRootForTesting.filmstripForTesting
        defer { viewer.close() }
        let built = await waitUntil { strip.cellViewForTesting(1) != nil }
        XCTAssertTrue(built)
        XCTAssertNotNil(strip.dragItem(for: 1))
        list(try photo("n.png"), at: 1, in: viewer)
        XCTAssertNil(strip.dragItem(for: 1), "the cell shows t.png, its place is that of n.png")
        let synced = await waitUntil { viewer.navCoalescer.isIdle }
        XCTAssertTrue(synced)
        XCTAssertNotNil(strip.dragItem(for: 1))
    }
}

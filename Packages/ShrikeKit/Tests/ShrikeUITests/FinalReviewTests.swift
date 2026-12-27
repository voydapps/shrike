//
//  FinalReviewTests.swift
//  ShrikeUITests
//
//  Review of 8623bfcc..cef7d3ae: the cursor that moves with the key, Rename without a
//  new reading, and photos that come back while Shrike's own work is in the line.
//  No window is shown.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeRendering

extension WidthPhotos {
    /// A viewer whose reports come from the test (`handleFolderChange`): without a watched
    /// folder it takes none.
    func openTold(_ files: [URL], at index: Int = 0) async -> ViewerWindow {
        let viewer = await open(files, at: index)
        viewer.watchedFolderPath = dir.standardizedFileURL.path
        return viewer
    }
}

@MainActor
final class FinalReviewTests: XCTestCase {

    private typealias Gate = ShownPhotoReviewTests.Gate
    private var photos: WidthPhotos!

    override func setUp() async throws {
        ViewerWindow.watchFoldersForTesting = false
        MetalImageView.reduceMotionOverrideForTesting = false
        photos = try WidthPhotos()
    }
    override func tearDown() async throws {
        ViewerWindow.watchFoldersForTesting = true
        MetalImageView.reduceMotionOverrideForTesting = nil
        photos.end()
    }

    private func five() throws -> [URL] {
        try ["a", "c", "e", "g", "i"].enumerated().map { try photos.photo($1 + ".png", width: 64 + 32 * $0) }
    }
    private func quiet(_ viewer: ViewerWindow) async {
        let isQuiet = await WidthPhotos.wait {
            viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.scansForTesting == 0 && viewer.reportsInWorkForTesting == 0
        }
        XCTAssertTrue(isQuiet, "comes to rest")
    }
    private func listed(_ viewer: ViewerWindow) -> [String] { viewer.groups.map(\.primary.lastPathComponent) }
    /// The width of the photo that has the name in the title, by the file itself.
    private func widthOfNamed(_ viewer: ViewerWindow) -> Int? {
        guard let url = viewer.displayedItem?.shownURL, let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let all = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] else { return nil }
        return all[kCGImagePropertyPixelWidth] as? Int
    }
    private func drawnWidth(_ viewer: ViewerWindow) -> Int? { viewer.imageViewForTesting.currentDisplayForTesting?.texture.width }

    // MARK: A photo that came back

    /// Another window puts a photo back from the Trash. Its file is there, and the rest of
    /// that work (stars, backups of all the photos) still goes on when the report comes.
    func testAPhotoPutBackByAnotherWindowIsListedAgain() async throws {
        let files = try five(), viewer = await photos.openTold(files), gate = Gate()
        defer { viewer.close() }
        let away = photos.trash.appendingPathComponent("c.png")
        try FileManager.default.moveItem(at: files[1], to: away)
        viewer.handleFolderChange(FolderChange(removed: [files[1]]), in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(listed(viewer), ["a.png", "e.png", "g.png", "i.png"])
        // As `undoTrash` of the Browser, Compare and the viewer puts it in the line.
        let undo = OrientationWrites.fileWork(.move, [files[1]], after: nil) { _ in
            try? FileManager.default.moveItem(at: away, to: files[1])
            await gate.wait()
        }
        let isBack = await WidthPhotos.wait { FileManager.default.fileExists(atPath: files[1].path) && gate.isReached }
        XCTAssertTrue(isBack)
        viewer.handleFolderChange(FolderChange(added: [files[1]]), in: photos.dir)
        await quiet(viewer)
        gate.open()
        await undo.value
        await quiet(viewer)
        XCTAssertEqual(listed(viewer), ["a.png", "c.png", "e.png", "g.png", "i.png"], "c.png is in its folder")
    }

    /// The same with the real Undo, a real watcher and many photos: is it a matter of size?
    func testManyPhotosPutBackByAnotherWindowAreListedAgain() async throws {
        let count = Int(ProcessInfo.processInfo.environment["BACK_COUNT"] ?? "") ?? 400
        let first = try photos.photo("p0000.png", width: 64), data = try Data(contentsOf: first)
        var files = [first]
        for number in 1..<count {
            files.append(photos.dir.appendingPathComponent(String(format: "p%04d.png", number)))
            try data.write(to: files[number])
        }
        let one = await photos.openTold(files)
        defer { one.close() }
        ViewerWindow.watchFoldersForTesting = true
        let other = await photos.openTold(files)
        defer { other.close() }
        let groups = files.dropFirst().map { ImageGroup(primary: $0) }
        let receipt = await one.fileOps.trashEach(Array(groups))
        XCTAssertEqual(receipt.items.count, count - 1)
        let areGone = await WidthPhotos.wait(30) { other.groups.count == 1 }
        XCTAssertTrue(areGone, "\(other.groups.count) listed after the Delete")
        await quiet(other)
        let removed = one.list.remove(primaries: Set(groups.map(\.primary)))
        let begun = Date()
        one.undoTrash(receipt, removed: removed)
        await one.waitForPendingTrash()
        print("BACK \(count) photos: the Undo took \(Int(Date().timeIntervalSince(begun) * 1000)) ms")
        let areBack = await WidthPhotos.wait(20) { other.groups.count == count }
        XCTAssertTrue(areBack, "\(other.groups.count) of \(count) listed")
    }

    /// Undo of a Delete waits, and another photo arrives: the one that comes back is listed once.
    func testAPhotoArrivesWhileTheUndoOfADeleteWaits() async throws {
        let files = try five(), viewer = await photos.openTold(files, at: 1), gate = Gate()
        defer { viewer.close() }
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        viewer.trashChain = Task { await gate.wait() }
        viewer.performUndo()
        try photos.photo("z.png", width: 320)
        viewer.handleFolderChange(FolderChange(added: [photos.dir.appendingPathComponent("z.png")]), in: photos.dir)
        await quiet(viewer)
        gate.open()
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(listed(viewer), ["a.png", "c.png", "e.png", "g.png", "i.png", "z.png"])
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
    }

    // MARK: Rename

    /// A RAW arrives beside the photo while the Rename waits (or its sheet is open). It keeps
    /// its name on the disk: it is no part of the renamed photo, and Delete must leave it.
    func testARAWThatArrivesDuringTheRenameIsNotDeletedWithThePhoto() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 128, type: .jpeg)
        let viewer = await photos.openTold([a, b]), gate = Gate()
        defer { viewer.close() }
        viewer.trashChain = Task { await gate.wait() }
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        let raw = try photos.broken("a.dng")
        viewer.handleFolderChange(FolderChange(added: [raw]), in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(viewer.groups[0].allURLs.map(\.lastPathComponent), ["a.jpg", "a.dng"])
        gate.open()
        await viewer.waitForPendingFileWork()
        await quiet(viewer)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.dir.path).sorted(), ["a.dng", "b.jpg", "new.jpg"])
        XCTAssertEqual(viewer.list.index(of: a.deletingLastPathComponent().appendingPathComponent("new.jpg")).flatMap { viewer.list[$0] }?
            .allURLs.map(\.lastPathComponent), ["new.jpg"], "a.dng is no part of new.jpg")
        XCTAssertEqual(photos.named(viewer), "new.jpg")
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), ["new.jpg"], "the title said new.jpg only")
        await quiet(viewer)
    }

    /// A photo turned for viewing only is renamed: its size is still that of what one sees.
    func testTheSizeOfAPhotoTurnedForViewingAfterARename() async throws {
        let a = try photos.photo("a.gif", width: 96, type: .gif), viewer = await photos.openTold([a])
        defer { viewer.close() }
        let view = viewer.imageViewForTesting
        let isRead = await WidthPhotos.wait { view.sourcePixelSize == CGSize(width: 96, height: 48) }
        XCTAssertTrue(isRead)
        viewer.dispatch(.rotateRight)
        XCTAssertEqual(viewer.viewOnlyTurnedURLs.count, 1, "GIF is turned for viewing only")
        XCTAssertEqual(view.sourcePixelSize, CGSize(width: 48, height: 96))
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        await viewer.waitForPendingFileWork()
        await quiet(viewer)
        let isKnown = await WidthPhotos.wait { view.sourcePixelSize != nil && viewer.headerPixelSizes[viewer.groups[0].primary] != nil }
        XCTAssertTrue(isKnown)
        let isTurned = abs(view.rotationDegrees.truncatingRemainder(dividingBy: 180)) == 90
        XCTAssertEqual(view.sourcePixelSize, isTurned ? CGSize(width: 48, height: 96) : CGSize(width: 96, height: 48),
                       "turned \(isTurned), title \(viewer.subtitle)")
    }

    /// Other case, letters with marks, a photo that is not shown, a pair with a sidecar; there and back and there.
    func testRenamesThereAndBack() async throws {
        for (index, stem) in [(0, "A"), (0, "e\u{301}te\u{301}"), (0, "\u{e9}t\u{e9}"), (3, "0first"), (4, "I")] {
            photos.end()
            photos = try WidthPhotos()
            let files = try five(), sidecar = files[index].deletingPathExtension().appendingPathExtension("xmp")
            try Data("<x/>".utf8).write(to: sidecar)
            let viewer = await photos.openTold(files)
            defer { viewer.close() }
            viewer.insertAddedFiles(in: photos.dir)
            await quiet(viewer)
            XCTAssertEqual(viewer.groups[index].companions.count, 1)
            viewer.rename(viewer.groups[index], to: stem, registerUndo: true)
            for step in ["rename", "undo", "redo"] {
                if step == "undo" { viewer.performUndo() }
                if step == "redo" { viewer.performRedo() }
                await viewer.waitForPendingFileWork()
                await quiet(viewer)
                let wanted = step == "undo" ? files[index].deletingPathExtension().lastPathComponent : stem
                XCTAssertEqual(viewer.groups.count, 5, "\(stem) \(step)")
                XCTAssertEqual(viewer.groups[index].allURLs.map(\.lastPathComponent), [wanted + ".png", wanted + ".xmp"], step)
                XCTAssertEqual(drawnWidth(viewer), widthOfNamed(viewer), "\(stem) \(step)")
                XCTAssertEqual(viewer.displayedItem?.listIndex, 0)
                XCTAssertEqual(viewer.intent.currentIndex, 0)
                XCTAssertTrue(viewer.canBeginEditingDisplayedPhoto, "\(stem) \(step)")
                viewer.insertAddedFiles(in: photos.dir)
                await quiet(viewer)
                XCTAssertEqual(viewer.groups.count, 5, "\(stem) \(step), after a look at the folder")
            }
        }
    }

    // MARK: Cursor

    /// "Show" of a Save Copy toast is clicked while a photo still slides in: the click does not end the slide.
    func testAJumpWhileThePhotoStillSlides() async throws {
        for (target, isPainted) in [(3, false), (3, true), (4, false), (4, true)] {
            photos.end()
            photos = try WidthPhotos()
            let files = try five(), viewer = await photos.openTold(files), view = viewer.imageViewForTesting
            defer { viewer.close() }
            view.beginSwipe(isDirectionInverted: true, hasNext: true, hasPrevious: false)
            view.handleSwipe(amount: -0.2, phase: .changed, isComplete: false)
            let hasPicture = await WidthPhotos.wait { view.swipeNeighbourForTesting != nil }
            XCTAssertTrue(hasPicture)
            view.handleSwipe(amount: -0.6, phase: .ended, isComplete: false)
            viewer.jump(to: target)         // what the toast's button does
            if isPainted { await quiet(viewer) }
            view.handleSwipe(amount: -1, phase: [], isComplete: true)
            XCTAssertEqual(photos.drawn(viewer), photos.named(viewer), "right after the slide, to \(target), painted \(isPainted)")
            await quiet(viewer)
            XCTAssertEqual(photos.drawn(viewer), photos.named(viewer), "at rest, to \(target), painted \(isPainted)")
        }
    }

    /// Many keys in one turn, to and past both ends, with Home and End, in lists of five, one and none.
    func testManyKeysInOneTurn() async throws {
        let files = try five(), viewer = await photos.openTold(files)
        defer { viewer.close() }
        for _ in 0..<9 { viewer.dispatch(.nextImage) }
        XCTAssertEqual(viewer.intent.currentIndex, 4)
        XCTAssertEqual(photos.named(viewer), "a.png", "the one that is still drawn")
        await quiet(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["i.png", "i.png"])
        for _ in 0..<9 { viewer.dispatch(.prevImage) }
        await quiet(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["a.png", "a.png"])
        viewer.dispatch(.lastImage)
        viewer.handleFolderChange(FolderChange(removed: [files[4]]), in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        XCTAssertEqual(viewer.intent.currentIndex, viewer.displayedItem?.listIndex)
        for action in [ViewerAction.firstImage, .nextImage, .deleteToTrash, .lastImage, .deleteToTrash] { viewer.dispatch(action) }
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        XCTAssertEqual(viewer.intent.currentIndex, viewer.displayedItem?.listIndex)
        viewer.setGroups([ImageGroup(primary: files[2])], startIndex: 0)
        await quiet(viewer)
        for action in [ViewerAction.nextImage, .prevImage, .lastImage, .firstImage] { viewer.dispatch(action) }
        await quiet(viewer)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["e.png", "e.png"])
        viewer.setGroups([], startIndex: 0)
        for action in [ViewerAction.nextImage, .prevImage, .lastImage, .firstImage, .deleteToTrash] { viewer.dispatch(action) }
        await quiet(viewer)
        XCTAssertNil(viewer.displayedItem)
        XCTAssertTrue(FileManager.default.fileExists(atPath: files[2].path))
    }

    /// Delete between the key and the picture: the photo one sees goes.
    func testDeleteBetweenTheKeyAndThePicture() async throws {
        for action in [ViewerAction.nextImage, .prevImage, .firstImage, .lastImage] {
            photos.end()
            photos = try WidthPhotos()
            let files = try five(), viewer = await photos.openTold(files, at: 2), gate = Gate()
            defer { viewer.close() }
            viewer.beforePaintForTesting = { if $0 == .decode { await gate.wait() } }
            viewer.dispatch(action)
            for _ in 0..<20 { await Task.yield() }
            let seen = photos.drawn(viewer)
            viewer.dispatch(.deleteToTrash)
            await viewer.waitForPendingTrash()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: photos.trash.path), [seen], "\(action)")
            gate.open()
            await quiet(viewer)
            XCTAssertEqual(photos.named(viewer), photos.drawn(viewer))
        }
    }

    // MARK: The card

    /// The file becomes unreadable for good: the card comes, and the work ends.
    func testTheCardOfAFileThatBreaks() async throws {
        let files = try five(), viewer = await photos.openTold(files, at: 1)
        defer { viewer.close() }
        try Data("not a photo".utf8).write(to: files[1])
        viewer.handleFolderChange(FolderChange(modified: [files[1]]), in: photos.dir)
        await quiet(viewer)
        XCTAssertTrue(viewer.contentRootForTesting.isShowingDecodeError)
        XCTAssertEqual(photos.named(viewer), "c.png")
    }
}

// MARK: - Work that ends another way

extension FinalReviewTests {

    /// Another window's Delete waits, and a look at the folder skips its photo. The Delete fails:
    /// the photo is listed. It succeeds: it is not.
    func testAPhotoWhoseDeleteFailsInAnotherWindowIsListed() async throws {
        for fails in [true, false] {
            let made = try WidthPhotos(), gate = ShownPhotoReviewTests.Gate()
            defer { made.end() }
            let files = try ["a", "c", "e"].enumerated().map { try made.photo($1 + ".png", width: 64 + 32 * $0) }
            let viewer = await made.openTold([files[0], files[2]])
            defer { viewer.close() }
            let away = made.trash.appendingPathComponent("c.png")
            let work = OrientationWrites.fileWork(.trash, [files[1]], after: nil) { _ in
                await gate.wait()
                if !fails { try? FileManager.default.moveItem(at: files[1], to: away) }
            }
            viewer.handleFolderChange(FolderChange(added: [files[1]]), in: made.dir)
            let isRead = await WidthPhotos.wait { gate.isReached && viewer.scansForTesting == 0 && !viewer.isSettling }
            XCTAssertTrue(isRead)
            XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), ["a.png", "e.png"], "it is on its way out")
            gate.open()
            await work.value
            let hasLooked = await WidthPhotos.wait { viewer.scansForTesting == 0 && viewer.navCoalescer.isIdle }
            XCTAssertTrue(hasLooked)
            XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), fails ? ["a.png", "c.png", "e.png"] : ["a.png", "e.png"], "fails \(fails)")
        }
    }

    /// The disk has no Trash. While Shrike asks, a look at the folder lists the photo again; the answer is Delete.
    func testAPhotoDeletedForGoodIsNotListedAgain() async throws {
        let made = try WidthPhotos()
        defer { made.end() }
        let files = try ["a", "c", "e"].enumerated().map { try made.photo($1 + ".png", width: 64 + 32 * $0) }
        let viewer = await made.openTold(files, at: 1)
        defer { viewer.close() }
        viewer.fileOps = FileOps(metadata: nil, backups: nil, watchers: nil, trashItem: { throw FileOpsError.noTrash(volumeName: "NAS", url: $0) })
        viewer.alertResponderForTesting = { [weak viewer] _ in
            viewer?.list.insert([RemovedGroup(index: 1, group: ImageGroup(primary: files[1]))])
            viewer?.syncListKeepingDisplayed()
            return 0
        }
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        let isQuiet = await WidthPhotos.wait { viewer.navCoalescer.isIdle && viewer.scansForTesting == 0 }
        XCTAssertTrue(isQuiet)
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[1].path))
        XCTAssertEqual(viewer.groups.map(\.primary.lastPathComponent), ["a.png", "e.png"])
        XCTAssertEqual(made.named(viewer), made.drawn(viewer))
    }

    /// The files of each listed photo.
    private func shots(_ viewer: ViewerWindow) -> [[String]] { viewer.groups.map { $0.allURLs.map(\.lastPathComponent).sorted() }.sorted { $0[0] < $1[0] } }

    private func atRest(_ viewer: ViewerWindow) async {
        let isQuiet = await WidthPhotos.wait {
            viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.scansForTesting == 0 && viewer.reportsInWorkForTesting == 0
        }
        XCTAssertTrue(isQuiet, "comes to rest")
    }

    /// A RAW and a sidecar come while the Rename waits: they stay behind, the RAW as a photo of its own.
    /// Undo and Redo leave the two photos apart: a listed RAW never gets into another photo's
    /// group. Never is a file listed twice.
    func testARAWThatStaysBehindIsAPhotoOfItsOwn() async throws {
        for isRAWShown in [false, true] {
            let made = try WidthPhotos(), gate = ShownPhotoReviewTests.Gate()
            defer { made.end() }
            let a = try made.photo("a.jpg", width: 64, type: .jpeg), b = try made.photo("b.jpg", width: 128, type: .jpeg)
            let viewer = await made.openTold([a, b])
            defer { viewer.close() }
            viewer.trashChain = Task { await gate.wait() }
            viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
            let raw = try made.photo("a.dng", width: 96), sidecar = made.dir.appendingPathComponent("a.xmp")
            made.names[64] = nil
            try Data("<x/>".utf8).write(to: sidecar)
            viewer.handleFolderChange(FolderChange(added: [raw, sidecar]), in: made.dir)
            await atRest(viewer)
            XCTAssertEqual(shots(viewer), [["a.dng", "a.jpg", "a.xmp"], ["b.jpg"]])
            if isRAWShown {
                viewer.swapShownSource(at: 0, to: raw, group: viewer.groups[0])
                await atRest(viewer)
                XCTAssertEqual(made.named(viewer), "a.dng")
            }
            gate.open()
            await viewer.waitForPendingFileWork()
            await atRest(viewer)
            XCTAssertEqual(shots(viewer), [["a.dng", "a.xmp"], ["b.jpg"], ["new.jpg"]], "RAW shown \(isRAWShown)")
            for (step, wanted) in [("undo", [["a.dng", "a.xmp"], ["a.jpg"], ["b.jpg"]]), ("redo", [["a.dng", "a.xmp"], ["b.jpg"], ["new.jpg"]])] {
                if step == "undo" { viewer.performUndo() } else { viewer.performRedo() }
                await viewer.waitForPendingFileWork()
                await atRest(viewer)
                XCTAssertEqual(shots(viewer), wanted, "\(step), RAW shown \(isRAWShown)")
                XCTAssertEqual(viewer.displayedItem.map { viewer.list.index(of: $0.group.primary) }, viewer.displayedItem?.listIndex)
                XCTAssertEqual(viewer.intent.currentIndex, viewer.displayedItem?.listIndex)
            }
        }
    }

    /// Another program renames the JPEG of a pair, and the RAW and the sidecar a moment later: two photos,
    /// and the sidecar goes with its RAW.
    func testAPairRenamedByAnotherProgramFileByFile() async throws {
        let made = try WidthPhotos()
        defer { made.end() }
        let files = try ["a.jpg", "b.jpg"].enumerated().map { try made.photo($1, width: 64 + 64 * $0, type: .jpeg) }
        let others = [try made.broken("a.dng"), try made.broken("a.xmp")]
        let viewer = await made.openTold(files)
        defer { viewer.close() }
        viewer.insertAddedFiles(in: made.dir)
        await atRest(viewer)
        XCTAssertEqual(shots(viewer), [["a.dng", "a.jpg", "a.xmp"], ["b.jpg"]])
        let wanted = [[["a.dng", "a.xmp"], ["b.jpg"], ["new.jpg"]], [["b.jpg"], ["new.dng"], ["new.jpg"]], [["b.jpg"], ["new.dng", "new.xmp"], ["new.jpg"]]]
        for (file, shotsThen) in zip([files[0]] + others, wanted) {
            let new = made.dir.appendingPathComponent("new").appendingPathExtension(file.pathExtension)
            try FileManager.default.moveItem(at: file, to: new)
            viewer.handleFolderChange(FolderChange(renamed: [.init(from: file, to: new)]), in: made.dir)
            XCTAssertFalse(viewer.groups.contains { group in
                group.companions.contains { $0.url.deletingPathExtension().lastPathComponent != group.primary.deletingPathExtension().lastPathComponent }
            }, "in the same turn")
            await atRest(viewer)
            XCTAssertEqual(shots(viewer), shotsThen)
            XCTAssertEqual(made.named(viewer), "new.jpg")
        }
    }

    /// At 100 % the large picture still loads when the photo gets another name, or another one is
    /// listed before it: the large picture comes all the same.
    func testTheLargePictureComesAfterARename() async throws {
        for isRenamed in [true, false] {
            let made = try WidthPhotos()
            defer { made.end() }
            let photo = try made.photo("m.png", width: 5000), viewer = await made.openTold([photo]), view = viewer.imageViewForTesting
            defer { viewer.close() }
            let isRead = await WidthPhotos.wait { view.sourcePixelSize?.width == 5000 }
            XCTAssertTrue(isRead)
            view.setPixelScale(1, anchor: nil)
            viewer.requestFullResolutionIfNeeded()
            XCTAssertNotNil(viewer.fullResTask, "nothing large was asked for")
            if isRenamed {
                let new = made.dir.appendingPathComponent("new.png")
                try FileManager.default.moveItem(at: photo, to: new)
                viewer.handleFolderChange(FolderChange(renamed: [.init(from: photo, to: new)]), in: made.dir)
            } else {
                viewer.list.insert([RemovedGroup(index: 0, group: ImageGroup(primary: try made.photo("a.png", width: 64)))])
                viewer.syncListKeepingDisplayed()
            }
            let isLarge = await WidthPhotos.wait { view.isShowingFullResolution }
            XCTAssertTrue(isLarge, "renamed \(isRenamed)")
            XCTAssertEqual(made.named(viewer), isRenamed ? "new.png" : "m.png")
        }
    }
}

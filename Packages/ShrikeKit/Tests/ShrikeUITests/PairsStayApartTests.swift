//
//  PairsStayApartTests.swift
//  ShrikeUITests
//
//  A RAW that is a photo of its own in the viewer stays one when a look at the folder finds
//  its JPEG: Delete, Move and Edit are for the photo one sees, and for no other file.
//  No window is shown.
//

import XCTest
import AppKit
@testable import ShrikeUI
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeRendering

@MainActor
final class PairsStayApartTests: XCTestCase {

    private typealias Gate = ShownPhotoReviewTests.Gate
    private var photos: WidthPhotos!

    override func setUp() async throws {
        ViewerWindow.watchFoldersForTesting = false
        photos = try WidthPhotos()
    }
    override func tearDown() async throws {
        ViewerWindow.watchFoldersForTesting = true
        photos.end()
    }

    private func quiet(_ viewer: ViewerWindow) async {
        let isQuiet = await WidthPhotos.wait {
            viewer.navCoalescer.isIdle && !viewer.isSettling && viewer.scansForTesting == 0 && viewer.reportsInWorkForTesting == 0
        }
        XCTAssertTrue(isQuiet, "comes to rest")
    }
    private func shots(_ viewer: ViewerWindow) -> [[String]] { viewer.groups.map { $0.allURLs.map(\.lastPathComponent) }.sorted { $0[0] < $1[0] } }
    private func files(_ folder: URL) throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted() }
    private func tell(_ viewer: ViewerWindow, _ files: URL...) async {
        viewer.handleFolderChange(FolderChange(added: files), in: photos.dir)
        await quiet(viewer)
    }

    /// a.nef and b.nef were opened from the Finder, their JPEGs lie beside them.
    private func onlyRAWs() async throws -> (viewer: ViewerWindow, a: URL, b: URL) {
        let a = try photos.photo("a.nef", width: 64), b = try photos.photo("b.nef", width: 96)
        try photos.photo("a.jpg", width: 128, type: .jpeg)
        try photos.photo("b.jpg", width: 160, type: .jpeg)
        return (await photos.openTold([a, b]), a, b)
    }

    func testDeleteAndMoveOfARAWThatWasOpenedAlone() async throws {
        let (viewer, a, _) = try await onlyRAWs()
        defer { viewer.close() }
        let all = [["a.jpg"], ["a.nef"], ["b.jpg"], ["b.nef"], ["z.jpg"]]
        await tell(viewer, try photos.photo("z.jpg", width: 192, type: .jpeg))
        XCTAssertEqual(shots(viewer), all)
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["a.nef", "a.nef"])
        XCTAssertEqual(viewer.displayedItem?.group.allURLs, [a])

        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try files(photos.trash), ["a.nef"])
        await quiet(viewer)
        // Also while it is away, and when it comes back.
        await tell(viewer, a.deletingLastPathComponent().appendingPathComponent("z.jpg"))
        viewer.performUndo()
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), all, "after the Undo of the Delete")
        XCTAssertEqual(photos.named(viewer), "a.nef")

        let to = photos.root.appendingPathComponent("Target", isDirectory: true)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        viewer.transfers.slots = DestinationSlots(defaults: makeTestDefaults())
        viewer.transfers.slots.setLast(to, for: .move)
        viewer.fileToFolder(.move, .last)
        await viewer.waitForPendingFileWork()
        XCTAssertEqual(try files(to), ["a.nef"])
        await quiet(viewer)
        viewer.performUndo()
        await viewer.waitForPendingFileWork()
        await quiet(viewer)
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), all, "after the Undo of the Move")
        XCTAssertEqual(try files(to), [])
    }

    /// Compare deletes the RAW and puts it back: the first look at the folder is the one after that.
    func testARAWThatComparePutBackIsStillAPhotoOfItsOwn() async throws {
        let (viewer, a, _) = try await onlyRAWs(), away = photos.trash.appendingPathComponent("a.nef")
        defer { viewer.close() }
        try FileManager.default.moveItem(at: a, to: away)
        viewer.compareDidRemove([a])
        await quiet(viewer)
        try FileManager.default.moveItem(at: away, to: a)
        viewer.compareDidRestore([ImageGroup(primary: a, primaryIsRAW: true)])
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["a.nef"], ["b.jpg"], ["b.nef"]])
        XCTAssertEqual([photos.named(viewer), photos.drawn(viewer)], ["b.nef", "b.nef"])
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try files(photos.trash), ["b.nef"])
        await quiet(viewer)
    }

    /// Another photo is edited when the JPEG of the RAW comes.
    func testAJPEGThatComesDuringTheEditOfAnotherPhoto() async throws {
        let raw = try photos.photo("a.nef", width: 64), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
        let viewer = await photos.openTold([raw, b], at: 1), content = viewer.contentRootForTesting
        defer { viewer.close() }
        content.enterEditMode(image: SaveFlowTests.image(width: 96, height: 48), url: b, landOn: .rotate)
        await content.editModeController.settleForTesting()
        await tell(viewer, try photos.photo("a.jpg", width: 128, type: .jpeg))
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["a.nef"], ["b.jpg"]])
        XCTAssertEqual(viewer.displayedItem?.group.primary, b)
        content.editModeController.finalizeExit()
        let hasEnded = await WidthPhotos.wait { !content.isEditModeActive && viewer.navCoalescer.isIdle }
        XCTAssertTrue(hasEnded)
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        let index = try XCTUnwrap(viewer.groups.firstIndex { $0.primary == raw })
        viewer.jump(to: index)
        await quiet(viewer)
        XCTAssertEqual(photos.named(viewer), "a.nef")
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(try files(photos.trash), ["a.nef"])
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["b.jpg"]])
    }

    /// The RAW itself is edited when its JPEG comes: Save Copy still knows the photo.
    func testAJPEGThatComesDuringTheEditOfItsRAW() async throws {
        let raw = try photos.photo("a.nef", width: 64), copy = photos.dir.appendingPathComponent("copy.jpg")
        let viewer = await photos.openTold([raw]), content = viewer.contentRootForTesting
        defer { viewer.close() }
        viewer.savePanelResponderForTesting = { _, _ in copy }
        viewer.alertResponderForTesting = { XCTFail("asked: \($0)"); return 0 }
        content.enterEditMode(image: SaveFlowTests.image(width: 64, height: 48), url: raw, landOn: .rotate)
        content.editModeController.appendSnapped90(quarters: 1)
        let recipe = try XCTUnwrap(content.editModeController.recipe)
        let isTurned = await WidthPhotos.wait { await !recipe.operations.isEmpty }
        XCTAssertTrue(isTurned)
        await tell(viewer, try photos.photo("a.jpg", width: 128, type: .jpeg))
        XCTAssertEqual(viewer.displayedItem?.group.allURLs, [raw])
        XCTAssertEqual(viewer.displayedItem?.isRAWShown, false)
        let isSaved = await viewer.saveEditedFile(asPanel: true)
        XCTAssertTrue(isSaved)
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["a.nef"], ["copy.jpg"]])
    }

    /// The window looks again in a folder where work ends, and has gone to another folder since.
    func testTheLookAfterWorkInTheNextFolder() async throws {
        let a = try photos.photo("a.png", width: 64), c = try photos.photo("c.png", width: 96)
        let other = photos.root.appendingPathComponent("Alone/Other", isDirectory: true), d = other.appendingPathComponent("d.png")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        let viewer = await photos.openTold([a]), first = Gate(), second = Gate()
        defer { viewer.close() }
        let one = OrientationWrites.fileWork(.trash, [c], after: nil) { _ in await first.wait() }
        await tell(viewer, c)
        XCTAssertEqual(shots(viewer), [["a.png"]])
        viewer.watchedFolderPath = other.standardizedFileURL.path
        try FileManager.default.copyItem(at: c, to: d)
        let two = OrientationWrites.fileWork(.trash, [d], after: nil) { _ in await second.wait() }
        viewer.handleFolderChange(FolderChange(added: [d]), in: other)
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.png"]])
        second.open()
        await two.value
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.png"], ["d.png"]], "its Delete failed")
        first.open()
        await one.value
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.png"], ["d.png"]], "c.png is in the folder of before")
    }

    /// The RAW waits for the Trash when its JPEG comes.
    func testAJPEGThatComesWhileItsRAWLeaves() async throws {
        let raw = try photos.photo("a.nef", width: 64), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
        let viewer = await photos.openTold([raw, b]), gate = Gate()
        defer { viewer.close() }
        viewer.trashChain = Task { await gate.wait() }
        viewer.dispatch(.deleteToTrash)
        await tell(viewer, try photos.photo("a.jpg", width: 128, type: .jpeg))
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["b.jpg"]], "a.nef is on its way out")
        gate.open()
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["b.jpg"]])
        XCTAssertEqual(try files(photos.trash), ["a.nef"])
        viewer.performUndo()
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["a.nef"], ["b.jpg"]])
    }

    /// The RAW of a listed PNG stays with it when a JPEG of the same name comes.
    func testARAWStaysWithItsPhotoWhenAnotherComes() async throws {
        let photo = try photos.photo("b.png", width: 64), raw = try photos.photo("b.nef", width: 96)
        let viewer = await photos.openTold([photo])
        defer { viewer.close() }
        await tell(viewer, raw)
        XCTAssertEqual(shots(viewer), [["b.png", "b.nef"]])
        await tell(viewer, try photos.photo("b.jpg", width: 128, type: .jpeg))
        XCTAssertEqual(shots(viewer), [["b.jpg"], ["b.png", "b.nef"]])
    }

    // MARK: Renames by another program

    /// Renames the files, and tells the viewer right away, or after a look at the folder has found the new names.
    private func rename(_ viewer: ViewerWindow, _ names: [(String, String)], isSeenFirst: Bool) async throws {
        let renames = names.map { FolderChange.Rename(from: photos.dir.appendingPathComponent($0.0), to: photos.dir.appendingPathComponent($0.1)) }
        for one in renames { try FileManager.default.moveItem(at: one.from, to: one.to) }
        if isSeenFirst {
            viewer.insertAddedFiles(in: photos.dir)
            await quiet(viewer)
        }
        viewer.handleFolderChange(FolderChange(renamed: renames), in: photos.dir)
        await quiet(viewer)
    }

    /// The JPEG of the last pair is renamed, and a look at the folder is faster than the report.
    func testTheJPEGOfTheLastPairIsRenamedAndSeenBeforeTheReport() async throws {
        for (new, index) in [("b.jpg", 0), ("b.jpg", 1), ("zz.jpg", 0), ("zz.jpg", 1)] {
            photos.end()
            photos = try WidthPhotos()
            let m = try photos.photo("m.jpg", width: 64, type: .jpeg), z = try photos.photo("z.jpg", width: 96, type: .jpeg)
            try photos.photo("z.nef", width: 128)
            let viewer = await photos.openTold([m, z], at: index)
            defer { viewer.close() }
            viewer.insertAddedFiles(in: photos.dir)
            await quiet(viewer)
            XCTAssertEqual(shots(viewer), [["m.jpg"], ["z.jpg", "z.nef"]])
            try await rename(viewer, [("z.jpg", new)], isSeenFirst: true)
            XCTAssertEqual(shots(viewer), [[new], ["m.jpg"], ["z.nef"]].sorted { $0[0] < $1[0] })
            XCTAssertEqual(photos.named(viewer), index == 0 ? "m.jpg" : new)
            XCTAssertEqual(viewer.displayedItem.map { viewer.groups[$0.listIndex].primary }, viewer.displayedItem?.group.primary)
            XCTAssertEqual(viewer.intent.currentIndex, viewer.displayedItem?.listIndex)
        }
    }

    /// A look at the folder comes between the two halves of a pair, and one report tells of both.
    func testALookBetweenTheRenamesOfAPair() async throws {
        for isRAWFirst in [true, false] {
            photos.end()
            photos = try WidthPhotos()
            let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 96, type: .jpeg), raw = try photos.photo("a.nef", width: 128)
            let viewer = await photos.openTold([a, b])
            defer { viewer.close() }
            viewer.insertAddedFiles(in: photos.dir)
            await quiet(viewer)
            let renames = (isRAWFirst ? [raw, a] : [a, raw]).map { FolderChange.Rename(from: $0, to: photos.dir.appendingPathComponent("x." + $0.pathExtension)) }
            try FileManager.default.moveItem(at: renames[0].from, to: renames[0].to)
            viewer.insertAddedFiles(in: photos.dir)
            await quiet(viewer)
            try FileManager.default.moveItem(at: renames[1].from, to: renames[1].to)
            viewer.handleFolderChange(FolderChange(renamed: renames), in: photos.dir)
            await quiet(viewer)
            XCTAssertEqual(shots(viewer), isRAWFirst ? [["b.jpg"], ["x.jpg"], ["x.nef"]] : [["b.jpg"], ["x.jpg", "x.nef"]], "RAW first \(isRAWFirst)")
            XCTAssertEqual(photos.named(viewer), "x.jpg")
        }
    }

    /// A sidecar or the movie of a Live Photo is renamed a moment after its photo, or before it: Delete takes both.
    func testASidecarOrMovieRenamedAfterItsPhotoOrBeforeIt() async throws {
        for (photo, other) in [("a.jpg", "a.xmp"), ("a.heic", "a.mov")] {
            for isPhotoFirst in [true, false] {
                photos.end()
                photos = try WidthPhotos()
                let a = try photos.photo(photo, width: 64, type: photo.hasSuffix("heic") ? .heic : .jpeg), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
                try photos.broken(other)
                let viewer = await photos.openTold([a, b]), note = "\(photo) first \(isPhotoFirst)"
                defer { viewer.close() }
                viewer.insertAddedFiles(in: photos.dir)
                await quiet(viewer)
                XCTAssertEqual(shots(viewer), [[photo, other], ["b.jpg"]], note)
                let new = [photo, other].map { $0.replacingOccurrences(of: "a.", with: "x.") }
                for (old, now) in isPhotoFirst ? [(photo, new[0]), (other, new[1])] : [(other, new[1]), (photo, new[0])] {
                    try await rename(viewer, [(old, now)], isSeenFirst: false)
                }
                XCTAssertEqual(shots(viewer), [["b.jpg"], new], note)
                XCTAssertEqual(photos.named(viewer), new[0], note)
                viewer.dispatch(.deleteToTrash)
                await viewer.waitForPendingTrash()
                await quiet(viewer)
                XCTAssertEqual(try files(photos.dir), ["b.jpg"], note)
            }
        }
    }

    /// A sidecar comes while a Rename waits. The Undo brings the photo back to it.
    func testASidecarThatCameDuringARenameIsThePhotosAgainAfterTheUndo() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), viewer = await photos.openTold([a]), gate = Gate()
        defer { viewer.close() }
        viewer.trashChain = Task { await gate.wait() }
        viewer.rename(viewer.groups[0], to: "new", registerUndo: true)
        await tell(viewer, try photos.broken("a.xmp"))
        XCTAssertEqual(shots(viewer), [["a.jpg", "a.xmp"]])
        gate.open()
        await viewer.waitForPendingFileWork()
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["new.jpg"]])
        viewer.performUndo()
        await viewer.waitForPendingFileWork()
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg", "a.xmp"]])
    }

    /// The window was opened on some photos of the folder. Another program, or another window of
    /// Shrike (its Rename and Batch are reported the same way), renames photos: no other one gets into the list.
    func testARenameOfAPhotoThatIsNotListed() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
        try photos.photo("m.jpg", width: 128, type: .jpeg)
        try photos.photo("n.jpg", width: 160, type: .jpeg)
        let viewer = await photos.openTold([a, b])
        defer { viewer.close() }
        try await rename(viewer, [("m.jpg", "x.jpg")], isSeenFirst: false)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["b.jpg"]])
        try await rename(viewer, [("b.jpg", "c.jpg"), ("n.jpg", "y.jpg")], isSeenFirst: false)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["c.jpg"]])
        XCTAssertEqual(photos.named(viewer), "a.jpg")
    }

    /// A download gets its real name. Names that no look at the folder lists start none.
    func testADownloadThatIsComplete() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), viewer = await photos.openTold([a])
        defer { viewer.close() }
        try photos.photo("x.jpg.crdownload", width: 96, type: .jpeg)
        try photos.photo("y.jpg", width: 128, type: .jpeg)      // nobody has told the viewer
        try photos.broken("t1.tmp")
        try await rename(viewer, [("t1.tmp", "t2.tmp")], isSeenFirst: false)
        XCTAssertEqual(shots(viewer), [["a.jpg"]], "the folder was not read")
        try await rename(viewer, [("x.jpg.crdownload", "x.jpg")], isSeenFirst: false)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["x.jpg"], ["y.jpg"]])
    }

    // MARK: Photos that are put back

    /// Only the JPEG of a pair could be moved, the RAW is listed alone. The JPEG comes back (what
    /// the Undo calls): each file is in one group, and Delete of the RAW takes it.
    func testAPhotoWhoseRAWStayedComesBack() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
        try photos.photo("a.nef", width: 128)
        let viewer = await photos.openTold([a, b], at: 1), away = photos.root.appendingPathComponent("a.jpg")
        defer { viewer.close() }
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        let pair = viewer.groups[0]
        XCTAssertEqual(pair.allURLs.count, 2)
        try FileManager.default.moveItem(at: a, to: away)
        viewer.list.remove(primaries: [a])
        viewer.syncListKeepingDisplayed()
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.nef"], ["b.jpg"]])
        try FileManager.default.moveItem(at: away, to: a)
        viewer.reinsert([RemovedGroup(index: 0, group: pair)])
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["a.nef"], ["b.jpg"]])
        viewer.jump(to: try XCTUnwrap(viewer.groups.firstIndex { $0.primary.pathExtension == "nef" }))
        await quiet(viewer)
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(try files(photos.trash), ["a.nef"])
        XCTAssertEqual(shots(viewer), [["a.jpg"], ["b.jpg"]])
    }

    func testAPairComesBackAsAPair() async throws {
        let a = try photos.photo("a.jpg", width: 64, type: .jpeg), b = try photos.photo("b.jpg", width: 96, type: .jpeg)
        try photos.photo("a.nef", width: 128)
        let viewer = await photos.openTold([a, b])
        defer { viewer.close() }
        viewer.insertAddedFiles(in: photos.dir)
        await quiet(viewer)
        viewer.dispatch(.deleteToTrash)
        await viewer.waitForPendingTrash()
        XCTAssertEqual(try files(photos.trash), ["a.jpg", "a.nef"])
        viewer.performUndo()
        await viewer.waitForPendingTrash()
        await quiet(viewer)
        XCTAssertEqual(shots(viewer), [["a.jpg", "a.nef"], ["b.jpg"]])
    }

    /// The window was given another spelling of the folder (through a link) than the look at it uses.
    func testARAWStaysWithItsPhotoInAFolderThroughALink() async throws {
        let link = photos.root.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: photos.dir)
        try photos.photo("b.png", width: 64)
        try photos.photo("b.nef", width: 96)
        let viewer = await photos.openTold([photos.dir.appendingPathComponent("b.png")])
        defer { viewer.close() }
        viewer.setGroups([ImageGroup(primary: link.appendingPathComponent("b.png"), companions: [.init(url: link.appendingPathComponent("b.nef"), kind: .raw)])], startIndex: 0)
        await quiet(viewer)
        await tell(viewer, try photos.photo("b.jpg", width: 128, type: .jpeg))
        XCTAssertEqual(shots(viewer), [["b.jpg"], ["b.png", "b.nef"]])
    }
}

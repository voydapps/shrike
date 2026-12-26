//
//  SymbolicLinkTests.swift
//  ShrikeEditTests
//
//  A photo opened through a symbolic link: the edit lands in the real photo, the link stays a link,
//  and the backup is a real copy of the photo.
//

import XCTest
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class SymbolicLinkTests: XCTestCase {

    private var tmp: EditTempDir!
    private var backups: BackupStore!
    private let fm = FileManager.default

    override func setUp() {
        super.setUp()
        tmp = EditTempDir("SymbolicLink")
        backups = BackupStore(root: tmp.url.appendingPathComponent("backups"), retentionDays: { -1 })
    }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// `photos/real.jpg` and `links/link.jpg` (absolute, relative, or a link to a link).
    private func fixture(_ kind: String) throws -> (real: URL, link: URL) {
        let photos = tmp.url.appendingPathComponent("photos-\(kind)"), links = tmp.url.appendingPathComponent("links-\(kind)")
        for folder in [photos, links] { try fm.createDirectory(at: folder, withIntermediateDirectories: true) }
        let real = photos.appendingPathComponent("real.jpg"), link = links.appendingPathComponent("link.jpg")
        try PixelTestKit.write(PixelTestKit.quadrantImage(width: 40, height: 20), to: real, type: .jpeg, orientation: 1, quality: 0.9)
        switch kind {
        case "absolute": try fm.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
        case "relative": try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "../photos-\(kind)/real.jpg")
        default:
            try fm.createSymbolicLink(atPath: links.appendingPathComponent("middle.jpg").path, withDestinationPath: real.path)
            try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "middle.jpg")
        }
        return (real, link)
    }
    private let kinds = ["absolute", "relative", "chain"]

    private func assertRealCopy(_ record: BackupRecord?, of original: Data, _ label: String) throws {
        let record = try XCTUnwrap(record, label)
        let type = try fm.attributesOfItem(atPath: record.backupPath)[.type] as? FileAttributeType
        XCTAssertEqual(type, .typeRegular, "\(label): the backup is a copy of the photo, not of the link")
        XCTAssertEqual(try Data(contentsOf: record.backupURL), original, label)
    }
    private func assertStillALink(_ link: URL, _ target: String, _ label: String) {
        XCTAssertEqual(try? fm.destinationOfSymbolicLink(atPath: link.path), target, "\(label): still the same link")
    }

    func testSaveThroughALinkEditsTheRealPhotoAndRevertWorks() async throws {
        for kind in kinds {
            let (real, link) = try fixture(kind)
            let original = try Data(contentsOf: real), target = try fm.destinationOfSymbolicLink(atPath: link.path)
            let recipe = EditRecipe(operations: [.crop(CropRect(originX: 0, originY: 0, width: 0.5, height: 1))])
            let record = try await ImageExporter(backupStore: backups).export(recipe: recipe, from: link, to: link, format: .jpeg)
            assertStillALink(link, target, kind)
            XCTAssertEqual(BatchRunner.Header(real)?.displaySize, CGSize(width: 20, height: 20), "\(kind): the edit is in the real photo")
            try assertRealCopy(record, of: original, kind)
            for url in [link, real] {
                let canRevert = await backups.availability(for: url).canRevert
                XCTAssertTrue(canRevert, "\(kind): \(url.lastPathComponent)")
                let states = await backups.states(for: [url])
                XCTAssertEqual(states[url], .edited, "\(kind): \(url.lastPathComponent)")
            }
            try await backups.revertToOriginal(link)
            XCTAssertEqual(try Data(contentsOf: real), original, kind)
            assertStillALink(link, target, kind)
        }
    }

    func testRotateThroughALinkAndItsUndo() async throws {
        for kind in kinds {
            let (real, link) = try fixture(kind)
            let original = try Data(contentsOf: real), target = try fm.destinationOfSymbolicLink(atPath: link.path)
            let rotator = LosslessRotator(backupStore: backups)
            let result = try await rotator.rotate(url: link, quarters: 1)
            XCTAssertEqual(result.url, link, "the caller's own URL")
            assertStillALink(link, target, kind)
            XCTAssertEqual(PixelTestKit.orientation(real), 6, "\(kind): the real photo is turned")
            try assertRealCopy(result.backup, of: original, kind)
            try await rotator.undo(result)
            XCTAssertEqual(try Data(contentsOf: real), original, kind)
            assertStillALink(link, target, kind)
        }
    }

    func testALinkToNothingIsRefused() async throws {
        let link = tmp.url.appendingPathComponent("dead.jpg")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere.jpg")
        do { _ = try await LosslessRotator(backupStore: backups).rotate(url: link, quarters: 1); XCTFail("nothing there") }
        catch { XCTAssertEqual(error as? LosslessRotateError, .sourceMissing) }
        do { try await backups.backup(link, reason: .save); XCTFail("nothing there") }
        catch { XCTAssertEqual(error as? BackupError, .sourceMissing) }
    }

    /// The link is renamed or moved: the real photo keeps its history.
    func testMovingTheLinkLeavesTheRealPhotosHistoryAlone() async throws {
        let (real, link) = try fixture("absolute")
        try await backups.backup(link, reason: .save)
        let ops = FileOps(metadata: nil, backups: backups, watchers: nil)
        let moved = try await ops.rename(ImageGroup(primary: link), toStem: "other")
        for url in [real, moved.primary] {
            let count = await backups.records(for: url).count
            XCTAssertEqual(count, 1, url.lastPathComponent)
        }
    }

    // MARK: Stars

    /// No capture time in these photos, so nothing but size and date tells a photo from another one.
    private func ratingStore(attributes: Bool) throws -> MetadataStore {
        try MetadataStore(databaseURL: tmp.url.appendingPathComponent("stars-\(attributes).sqlite"), writeFileAttributes: { attributes })
    }

    /// The photo is rated under its real path and saved through a link: it is the same photo.
    func testSavingThroughALinkKeepsTheStarsOfTheRealPhoto() async throws {
        for attributes in [false, true] {
            let (real, link) = try fixture(attributes ? "relative" : "absolute")
            let metadata = try ratingStore(attributes: attributes)
            let stars = FileRecord(rating: 4, flagged: true)
            for url in [real, link] {
                try await metadata.setRating(stars.rating, for: url)
                try await metadata.setFlag(stars.flagged, for: url)
            }
            await metadata.waitForProof()
            let recipe = EditRecipe(operations: [.crop(CropRect(originX: 0, originY: 0, width: 0.5, height: 1))])
            try await ImageExporter(backupStore: backups, metadataStore: metadata).export(recipe: recipe, from: link, to: link, format: .jpeg)
            for url in [link, real] {
                let now = await metadata.records(for: [url])[url]
                XCTAssertEqual(now, stars, "\(url.lastPathComponent), attributes \(attributes)")
            }
        }
    }

    /// Save As onto a link to another photo is refused: that photo, the link and their stars stay.
    func testARefusedSaveAsOntoALinkChangesNoStars() async throws {
        for attributes in [false, true] {
            let (real, link) = try fixture(attributes ? "relative" : "absolute")
            let source = tmp.url.appendingPathComponent("source.jpg")
            try PixelTestKit.write(PixelTestKit.quadrantImage(width: 60, height: 20), to: source, type: .jpeg, orientation: 1, quality: 0.9)
            let original = try Data(contentsOf: real), metadata = try ratingStore(attributes: attributes)
            for (url, stars) in [(real, 4), (link, 4), (source, 2)] { try await metadata.setRating(stars, for: url) }
            await metadata.waitForProof()
            do {
                try await ImageExporter(backupStore: backups, metadataStore: metadata)
                    .export(recipe: EditRecipe(operations: []), from: source, to: link, format: .jpeg)
                XCTFail("written through a link to another photo")
            } catch { XCTAssertTrue(error is ExportError, "\(error)") }
            XCTAssertEqual(try Data(contentsOf: real), original)
            for (url, stars) in [(real, 4), (link, 4), (source, 2)] {
                let now = await metadata.records(for: [url])[url]?.rating
                XCTAssertEqual(now, stars, "\(url.lastPathComponent), attributes \(attributes)")
            }
        }
    }

    // MARK: Links and Replace

    private func copyReplace(_ source: URL, to folder: URL, _ ops: FileOps) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in ops.copy([ImageGroup(primary: source)], to: folder, conflicts: .always(.replace)) { last = p }
        return try XCTUnwrap(last)
    }
    private func noTrashOps() -> FileOps {
        FileOps(metadata: nil, backups: backups, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) })
    }

    /// Replace removes a link: the photo it leads to is untouched, and Undo makes the link again.
    func testReplacingALinkTouchesOnlyTheLink() async throws {
        let (real, link) = try fixture("relative")
        let original = try Data(contentsOf: real), target = try fm.destinationOfSymbolicLink(atPath: link.path)
        let incoming = tmp.url.appendingPathComponent("link.jpg")
        try Data("incoming".utf8).write(to: incoming)
        let ops = noTrashOps()
        let last = try await copyReplace(incoming, to: link.deletingLastPathComponent(), ops)
        XCTAssertTrue(last.failures.isEmpty, "\(last.failures)")
        XCTAssertEqual(try Data(contentsOf: link), Data("incoming".utf8))
        XCTAssertEqual(try Data(contentsOf: real), original)
        _ = try await ops.undo(last.receipt)
        assertStillALink(link, target, "after Undo")
        XCTAssertEqual(try Data(contentsOf: real), original)
    }

    /// A link is copied into the folder of its own photo with Replace: the photo would be deleted and a
    /// link to nothing take its place.
    func testALinkNeverReplacesItsOwnPhoto() async throws {
        let (real, _) = try fixture("absolute")
        let original = try Data(contentsOf: real)
        let link = tmp.url.appendingPathComponent("real.jpg")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: real.path)
        let last = try await copyReplace(link, to: real.deletingLastPathComponent(), noTrashOps())
        XCTAssertEqual(last.failures.first?.error.failureReason, "it is a link to the photo it would replace")
        XCTAssertEqual(try Data(contentsOf: real), original)
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: real.deletingLastPathComponent().path), ["real.jpg"])
    }

    /// Batch Replace never removes a link or writes through it: the new file gets a free name.
    func testBatchReplaceNextToALinkTakesAFreeName() async throws {
        let (_, link) = try fixture("absolute")
        let folder = link.deletingLastPathComponent()
        let photo = folder.appendingPathComponent("a.jpg")
        try PixelTestKit.write(PixelTestKit.quadrantImage(width: 40, height: 20), to: photo, type: .jpeg, orientation: 1, quality: 0.9)
        let runner = BatchRunner(fileOps: noTrashOps(), backups: backups)
        let rows = await runner.preview(BatchPlan(items: [ImageGroup(primary: photo)], rename: try RenameTemplate(parsing: "link"),
                                                  output: .inPlace, onConflict: .replace))
        XCTAssertEqual(rows.map(\.outputName), ["link 2.jpg"])
    }
}

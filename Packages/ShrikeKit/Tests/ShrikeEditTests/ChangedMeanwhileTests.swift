//
//  ChangedMeanwhileTests.swift
//  ShrikeEditTests
//
//  Another app saves the photo while Shrike is saving or rotating it: Shrike stops, says so, and the
//  other app's version stays.
//

import XCTest
import UniformTypeIdentifiers
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class ChangedMeanwhileTests: XCTestCase {

    private var tmp: EditTempDir!
    private let other = Data("the other app's version".utf8)

    override func setUp() { super.setUp(); tmp = EditTempDir("ChangedMeanwhile") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func photo(_ name: String) throws -> URL {
        let url = tmp.url.appendingPathComponent(name)
        try PixelTestKit.write(PixelTestKit.quadrantImage(width: 40, height: 20), to: url, type: .jpeg, orientation: 1, quality: 0.9)
        return url
    }
    private var crop: EditRecipe { EditRecipe(operations: [.crop(CropRect(originX: 0, originY: 0, width: 0.5, height: 1))]) }
    private var backupRoot: URL { tmp.url.appendingPathComponent("backups") }
    private func store() -> BackupStore { BackupStore(root: backupRoot, retentionDays: { -1 }) }
    private func assertStopped(_ url: URL, _ body: () async throws -> Void) async {
        do { try await body(); XCTFail("overwritten without a word") } catch {
            XCTAssertTrue(error.localizedDescription.hasPrefix("The photo was changed while Shrike was "), error.localizedDescription)
        }
        XCTAssertEqual(try? Data(contentsOf: url), other)
        let left = ((try? FileManager.default.contentsOfDirectory(atPath: tmp.url.path)) ?? []).filter { $0.hasPrefix(".") }
        XCTAssertEqual(left, [], "no hidden file is left")
    }

    func testSaveStopsBeforeAndAfterTheBackup() async throws {
        for point in [ImageExporter.Checkpoint.rendered, .beforeBackup, .beforeCommit] {
            let url = try photo("a.jpg"), other = self.other
            let exporter = ImageExporter(backupStore: store(), checkpoint: { if $0 == point { try other.write(to: url) } })
            await assertStopped(url) { try await exporter.export(recipe: self.crop, from: url, to: url, format: .jpeg) }
        }
    }

    /// Save As over a file that changes, or appears, while Shrike is encoding.
    func testSaveAsStopsWhenTheDestinationChanges() async throws {
        let source = try photo("a.jpg"), other = self.other
        for exists in [true, false] {
            let dest = tmp.url.appendingPathComponent("b.jpg")
            try? FileManager.default.removeItem(at: dest)
            if exists { _ = try photo("b.jpg") }
            let exporter = ImageExporter(backupStore: store(), checkpoint: { if $0 == .encoded { try other.write(to: dest) } })
            await assertStopped(dest) { try await exporter.export(recipe: self.crop, from: source, to: dest, format: .jpeg) }
        }
    }

    /// Save As stops because another app saved the photo that would be replaced: it has its stars still,
    /// also without camera data in it.
    func testAStoppedSaveAsKeepsTheStarsOfTheOtherPhoto() async throws {
        for attributes in [false, true] {
            let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("stars-\(attributes).sqlite"), writeFileAttributes: { attributes })
            let source = try photo("a.jpg"), dest = try photo("b.jpg"), other = self.other
            for (url, stars) in [(source, 2), (dest, 5)] { try await metadata.setRating(stars, for: url) }
            try await metadata.setFlag(true, for: dest)
            await metadata.waitForProof()
            let exporter = ImageExporter(backupStore: store(), metadataStore: metadata, checkpoint: { if $0 == .beforeCommit { try other.write(to: dest) } })
            await assertStopped(dest) { try await exporter.export(recipe: self.crop, from: source, to: dest, format: .jpeg) }
            let now = await metadata.records(for: [dest])[dest]
            XCTAssertEqual(now, FileRecord(rating: 5, flagged: true), "attributes \(attributes)")
        }
    }

    func testRotateStops() async throws {
        let url = try photo("a.jpg"), other = self.other
        let rotator = LosslessRotator(backupStore: store(), beforeBackup: { try other.write(to: $0) }, beforeCommit: nil)
        await assertStopped(url) { try await rotator.rotate(url: url, quarters: 1) }
        let records = await store().allRecords()
        XCTAssertTrue(records.isEmpty, "stopped before the backup")
    }

    /// The other app saves right after the backup was copied: its version is in no backup, so it must stay.
    func testRotateStopsAfterTheBackupToo() async throws {
        let url = try photo("a.jpg"), other = self.other
        let rotator = LosslessRotator(backupStore: store(), beforeCommit: { try other.write(to: $0) })
        await assertStopped(url) { try await rotator.rotate(url: url, quarters: 1) }
    }

    func testAnUntouchedPhotoIsStillSavedAndRotated() async throws {
        let url = try photo("a.jpg")
        try await ImageExporter(backupStore: store()).export(recipe: crop, from: url, to: url, format: .jpeg)
        try await LosslessRotator(backupStore: store()).rotate(url: url, quarters: 1)
        XCTAssertEqual(BatchRunner.Header(url)?.displaySize, CGSize(width: 20, height: 20))
    }
}

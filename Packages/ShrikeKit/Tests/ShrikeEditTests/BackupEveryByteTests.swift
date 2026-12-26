//
//  BackupEveryByteTests.swift
//  ShrikeEditTests
//
//  A backup that is damaged somewhere in the middle is no backup: nothing is overwritten or deleted then.
//

import XCTest
import UniformTypeIdentifiers
import os
@testable import ShrikeCore
@testable import ShrikeIO
@testable import ShrikeEdit

final class BackupEveryByteTests: XCTestCase {

    private var tmp: EditTempDir!
    private var root: URL { tmp.url.appendingPathComponent("backups") }
    override func setUp() { super.setUp(); tmp = EditTempDir("BackupEveryByte") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// One byte in the middle of every copy is wrong. The size, the start and the end are right.
    private func damagingStore() -> BackupStore {
        BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 }, now: { Date() }, copier: { from, to in
            var data = try Data(contentsOf: from)
            data[data.count / 2] ^= 1
            try data.write(to: to)
        })
    }
    /// About 3.5 MB, longer than what the quick checksum reads.
    private func photo(_ name: String) throws -> URL {
        let url = tmp.url.appendingPathComponent(name)
        try PixelTestKit.write(PixelTestKit.quadrantImage(width: 1200, height: 1000), to: url, type: .tiff, orientation: 1, quality: 1)
        XCTAssertGreaterThan(try Data(contentsOf: url).count, 3 << 20)
        return url
    }
    private func assertNothingHappened(_ url: URL, _ original: Data, _ store: BackupStore, _ label: String) async throws {
        XCTAssertEqual(try Data(contentsOf: url), original, "\(label): the photo is untouched")
        let records = await store.allRecords()
        XCTAssertTrue(records.isEmpty, "\(label): no record")
        let left = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []).filter { !$0.hasDirectoryPath }
        XCTAssertEqual(left, [], "\(label): no damaged copy is left")
    }

    func testADamagedBackupStopsEverythingThatTrustsIt() async throws {
        let store = damagingStore(), url = try photo("a.tiff"), original = try Data(contentsOf: url)
        do { try await store.backup(url, reason: .save); XCTFail("backup") } catch { XCTAssertTrue(error is BackupError, "\(error)") }
        try await assertNothingHappened(url, original, store, "backup")

        let turn = EditRecipe(operations: [.rotate90(quarters: 1)])
        do { try await ImageExporter(backupStore: store).export(recipe: turn, from: url, to: url, format: .tiff); XCTFail("save") }
        catch { guard case .backupFailed? = error as? ExportError else { return XCTFail("\(error)") } }
        try await assertNothingHappened(url, original, store, "Save")

        do { try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1); XCTFail("rotate") }
        catch { guard case .backupFailed? = error as? LosslessRotateError else { return XCTFail("\(error)") } }
        try await assertNothingHappened(url, original, store, "Rotate")

        let folder = tmp.url.appendingPathComponent("card")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("a.tiff")
        try Data("new".utf8).write(to: source)
        let ops = FileOps(metadata: nil, backups: store, watchers: nil, trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) })
        var last: FileOpProgress?
        for try await p in ops.move([ImageGroup(primary: source)], to: tmp.url, conflicts: .always(.replace)) { last = p }
        guard case .backupFailed? = last?.failures.first?.error else { return XCTFail("\(String(describing: last?.failures))") }
        try await assertNothingHappened(url, original, store, "Replace")
        XCTAssertTrue(FileOps.exists(source))
    }

    /// The safety copy that Revert takes of the current version is damaged: Revert does nothing.
    func testRevertTrustsOnlyACompleteSafetyCopy() async throws {
        let url = try photo("a.tiff"), good = BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 })
        try await ImageExporter(backupStore: good).export(recipe: EditRecipe(operations: [.rotate90(quarters: 1)]), from: url, to: url, format: .tiff)
        let edited = try Data(contentsOf: url)
        do { try await damagingStore().revertToOriginal(url); XCTFail("reverted") } catch {}
        XCTAssertEqual(try Data(contentsOf: url), edited)
    }

    /// The copy is made before the operation has its turn. Another operation changes the photo while this one
    /// waits: the copy is an old version, so the save stops and leaves no record.
    func testACopyMadeBeforeTheTurnIsCheckedAgain() async throws {
        let copied = expectation(description: "copied before the turn")
        copied.assertForOverFulfill = false
        let store = BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 }, now: { Date() }, copier: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            copied.fulfill()
        })
        let url = try photo("a.tiff")
        await FileWorkGate.shared.enter(.rename)
        let save = Task { try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: [.rotate90(quarters: 1)]), from: url, to: url, format: .tiff) }
        await fulfillment(of: [copied], timeout: 30)
        try Data("another version".utf8).write(to: url)
        FileWorkGate.shared.leave()
        do { _ = try await save.value; XCTFail("overwritten") } catch { XCTAssertEqual(error as? ExportError, .changedMeanwhile) }
        try await assertNothingHappened(url, Data("another version".utf8), store, "changed while it waited")
    }


    /// The copy that was made before the turn is the backup: the photo is not copied a second time.
    func testAPhotoIsCopiedOnceForItsBackup() async throws {
        let copies = OSAllocatedUnfairLock(initialState: 0), early = OSAllocatedUnfairLock(initialState: 0)
        let store = BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 }, now: { Date() }, copier: { from, to in
            copies.withLock { $0 += 1 }
            if FileWorkGate.shared.status == nil { early.withLock { $0 += 1 } }
            try FileManager.default.copyItem(at: from, to: to)
        })
        let url = try photo("a.tiff")
        for round in 1...3 {
            try await ImageExporter(backupStore: store).export(recipe: EditRecipe(operations: [.rotate90(quarters: 1)]), from: url, to: url, format: .tiff)
            XCTAssertEqual(copies.withLock { $0 }, 2 * round - 1, "Save \(round)")
            try await LosslessRotator(backupStore: store).rotate(url: url, quarters: 1)
            XCTAssertEqual(copies.withLock { $0 }, 2 * round, "Rotate \(round)")
        }
        XCTAssertEqual(early.withLock { $0 }, 6, "all of them before the turn")
        let records = await store.records(for: url).count
        XCTAssertEqual(records, 6)
    }

    /// A copy of another photo is handed over by mistake: the backup is made of the right one.
    func testACopyOfAnotherPhotoIsNotTaken() async throws {
        let a = try photo("a.tiff"), b = try photo("b.tiff"), store = BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 })
        try Data("quite another photo".utf8).write(to: b)
        let wrong = try await store.prepareBackup(b)
        let record = try await store.backup(a, using: wrong, reason: .save)
        XCTAssertEqual(try Data(contentsOf: record.backupURL), try Data(contentsOf: a))
        let ofB = await store.records(for: b)
        XCTAssertTrue(ofB.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: wrong.copy.path), "the wrong copy is not left behind")
    }

    /// The folder of a day is removed when it is empty, and never with something in it.
    func testAFolderOfADayGoesOnlyWhenItIsEmpty() throws {
        let day = root.appendingPathComponent("2026-12-24"), fm = FileManager.default
        try fm.createDirectory(at: day.appendingPathComponent("copy"), withIntermediateDirectories: true)
        try Data().write(to: day.appendingPathComponent(".DS_Store"))
        BackupStore.removeIfEmpty(day)
        XCTAssertTrue(fm.fileExists(atPath: day.appendingPathComponent("copy").path))
        try fm.removeItem(at: day.appendingPathComponent("copy"))
        BackupStore.removeIfEmpty(day)
        XCTAssertFalse(fm.fileExists(atPath: day.path))
    }

    /// The store reads its folder for the first time while a copy has no record yet. That folder must not be
    /// taken for a leftover later on.
    func testACopyWithoutItsRecordIsNotALeftoverOnceItHasOne() async throws {
        let url = try photo("a.tiff"), store = BackupStore(root: root, retentionDays: { 0 }, maxBytes: { 0 })
        let ready = try await store.prepareBackup(url)
        _ = await store.totalBytes()                                              // reads the folder
        let record = try await XCTUnwrapAsync(try await store.adopt(ready, reason: .save))
        await store.purge(olderThan: 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.backupPath), "the only copy of the original")
        let records = await store.records(for: url)
        XCTAssertEqual(records.map(\.id), [record.id])
        // And one that was cleaned away in between is noticed.
        let gone = try await store.prepareBackup(url)
        try FileManager.default.removeItem(at: gone.copy.deletingLastPathComponent())
        let none = try await store.adopt(gone, reason: .save)
        XCTAssertNil(none)
    }
}

private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

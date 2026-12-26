//
//  HeldPhotosTests.swift
//  ShrikeIOTests
//
//  A photo whose only copy is held in the backups can be found and put back, also after a restart.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class HeldPhotosTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    private let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))

    override func setUpWithError() throws { tmp = IOTempDir("HeldPhotos"); dest = try tmp.dir("dest") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func store(maxBytes: Int64 = 0) -> BackupStore {
        let clock = self.clock
        return BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { maxBytes },
                           now: { clock.withLock { $0 } })
    }
    private func advance(days: Double) { clock.withLock { $0 = $0.addingTimeInterval(days * 86_400) } }
    private var old: URL { dest.appendingPathComponent("x.jpg") }

    /// What a crash between the delete of the old photo and the landing leaves: file gone, chain held.
    private func crash(_ s: BackupStore, edited: Bool = false) async throws {
        try tmp.file("x.jpg", "old", in: "dest")
        if edited {
            try await s.backup(old, reason: .save)
            await s.noteWritten(old)
        }
        try await s.backup(old, reason: .replace)
        await s.detachForReplace(chainAt: old, untilRestored: true)
        try FileManager.default.removeItem(at: old)
    }

    func testAHeldPhotoIsFoundAfterARestartAndPutBackWithItsHistory() async throws {
        try await crash(store(), edited: true)
        advance(days: 400)
        let s = store()
        await s.reap()
        let held = await s.heldPhotos()
        let photo = try XCTUnwrap(held.first)
        XCTAssertEqual(held.count, 1)
        XCTAssertEqual(photo.name, "x.jpg")
        XCTAssertEqual(CanonicalPath.of(photo.folder), CanonicalPath.of(dest))
        XCTAssertEqual(photo.state, .missing)
        XCTAssertEqual(photo.heldSince, Date(timeIntervalSince1970: 1_800_000_000))
        let back = try await s.restoreHeld(photo.id)
        XCTAssertEqual(CanonicalPath.of(back), CanonicalPath.of(old))
        XCTAssertEqual(readString(old), "old")
        let left = await s.heldPhotos()
        XCTAssertTrue(left.isEmpty)
        let canRevert = await s.availability(for: old).canRevert
        XCTAssertTrue(canRevert)
    }

    /// Another photo has the name: it stays, the held one gets a free name.
    func testAHeldPhotoNeverOverwritesAnother() async throws {
        let s = store()
        try await crash(s)
        try tmp.file("x.jpg", "another", in: "dest")
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        XCTAssertEqual(photo.state, .nameTaken)
        let back = try await s.restoreHeld(photo.id)
        XCTAssertEqual(back.lastPathComponent, "x 2.jpg")
        XCTAssertEqual(readString(back), "old")
        XCTAssertEqual(readString(old), "another")
    }

    func testAMissingFolderIsSaidAndThePhotoStaysHeld() async throws {
        let s = store()
        try await crash(s)
        try FileManager.default.removeItem(at: dest)
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        XCTAssertEqual(photo.state, .folderUnavailable)
        do { _ = try await s.restoreHeld(photo.id); XCTFail("no folder") } catch {
            guard case .destinationUnavailable? = error as? FileOpsError else { return XCTFail("\(error)") }
        }
        let still = await s.heldPhotos().count
        XCTAssertEqual(still, 1)
    }

    /// The user does not want it back: it goes on the normal clock.
    func testAReleasedPhotoExpiresLikeAnyOther() async throws {
        let s = store()
        try await crash(s)
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        advance(days: 100)
        await s.releaseHeld(photo.id)
        advance(days: 29)
        await s.reap()
        var count = await s.allRecords().count
        XCTAssertEqual(count, 1)
        advance(days: 2)
        await s.reap()
        count = await s.allRecords().count
        XCTAssertEqual(count, 0)
    }

    /// A crash right before the delete: the photo is still there and gets its history back at launch.
    func testTheLaunchCheckGivesAPhotoThatIsStillThereItsHistory() async throws {
        let s = store()
        try await crash(s, edited: true)
        try tmp.file("x.jpg", "old", in: "dest")
        let relaunched = store()
        let ops = FileOps(metadata: nil, backups: relaunched, watchers: nil)
        _ = await ops.recoverRenames(journal: RenameJournal(directory: tmp.url.appendingPathComponent("Journal")), startedBefore: Date())
        let held = await relaunched.heldPhotos()
        XCTAssertTrue(held.isEmpty)
        let canRevert = await relaunched.availability(for: old).canRevert
        XCTAssertTrue(canRevert)
    }

    /// Held copies are not counted against the size cap: they can't be removed, so others would go for them.
    func testHeldCopiesDoNotPushOutOtherRecords() async throws {
        let s = store(maxBytes: 40)
        let other = try tmp.file("a.jpg", "1", in: "dest")
        for text in ["2", "3"] {
            try await s.backup(other, reason: .save)
            try Data(text.utf8).write(to: other)
            await s.noteWritten(other)
        }
        try tmp.file("x.jpg", String(repeating: "o", count: 100), in: "dest")
        try await s.backup(old, reason: .replace)
        await s.detachForReplace(chainAt: old, untilRestored: true)
        advance(days: 2)
        let report = await s.reap()
        let left = await s.records(for: other).count
        XCTAssertEqual(left, 2)
        XCTAssertTrue(report.overCap, "the store is over its cap, and says so")
    }

    // MARK: Every byte counts before a hold ends

    /// Longer than the parts the quick checksum reads, and different only in between.
    private func big(_ middle: UInt8) -> Data {
        var data = Data(repeating: 1, count: 3 << 20)
        data[data.count / 2] = middle
        return data
    }
    private func holdBig(_ s: BackupStore) async throws {
        try Data("version 1".utf8).write(to: old)
        try await s.backup(old, reason: .save)                     // an older version, so the held one is not the original
        try big(1).write(to: old)
        await s.noteWritten(old)
        try await s.backup(old, reason: .replace)
        await s.detachForReplace(chainAt: old, untilRestored: true)
    }
    private func keptCopies() -> Int {
        (FileManager.default.enumerator(at: tmp.url.appendingPathComponent("Backups"), includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { (try? Data(contentsOf: $0)) == big(1) }.count
    }

    /// Another version of the held photo is at its place, with one byte changed in the middle.
    func testTheLaunchCheckComparesEveryByte() async throws {
        for (middle, stays) in [(UInt8(9), true), (1, false)] {
            clock.withLock { $0 = Date(timeIntervalSince1970: 1_800_000_000) }
            try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent("Backups"))
            try await holdBig(store())
            try big(middle).write(to: old)
            let relaunched = store()
            let ops = FileOps(metadata: nil, backups: relaunched, watchers: nil)
            _ = await ops.recoverRenames(journal: RenameJournal(directory: tmp.url.appendingPathComponent("Journal")), startedBefore: Date())
            let held = await relaunched.heldPhotos().count
            XCTAssertEqual(held, stays ? 1 : 0, "middle \(middle)")
            guard stays else { continue }
            advance(days: 31)
            await store().reap()
            XCTAssertEqual(keptCopies(), 1, "the only copy of the held version is never cleaned up")
        }
    }

    /// The disk that was pulled comes back with a slightly other version: Undo does not take it for the old photo.
    func testAPutBackComparesEveryByteOfAFileThatIsThere() async throws {
        let s = store()
        try big(1).write(to: old)
        let source = try tmp.file("x.jpg", "new", in: "a"), old = self.old
        let other = big(9)
        let ops = noTrashOps(s) { at, _ in if at == .place { try other.write(to: old) } }
        let last = try await copied([source], ops)
        guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(left.inBackups.map(\.lastPathComponent), ["x.jpg"])
        let held = await s.heldPhotos().count
        XCTAssertEqual(held, 1)
    }

    /// The copy that is written back is damaged in the middle: it is not put in place and the hold stays.
    func testADamagedCopyIsNeverPutBack() async throws {
        let damage = OSAllocatedUnfairLock(initialState: false), clock = self.clock
        let s = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: { clock.withLock { $0 } },
                            copier: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            guard damage.withLock({ $0 }) else { return }
            let h = try FileHandle(forWritingTo: to)
            try h.seek(toOffset: 3 << 19); try h.write(contentsOf: Data([7])); try h.close()
        })
        try await holdBig(s)
        try FileManager.default.removeItem(at: old)
        damage.withLock { $0 = true }
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        do { _ = try await s.restoreHeld([photo.id], ratings: nil); XCTFail("put back damaged") } catch {}
        let record = try await XCTUnwrapAsync(await s.allRecords().first { $0.id == photo.id })
        do { _ = try await s.restoreReporting(record.with(originalPath: old.path)); XCTFail("restored damaged") } catch {}
        XCTAssertFalse(FileOps.exists(old))
        let held = await s.heldPhotos().count
        XCTAssertEqual(held, 1)
        damage.withLock { $0 = false }
        try await s.restoreHeld([photo.id], ratings: nil)
        XCTAssertEqual(try Data(contentsOf: old), big(1))
    }

    // MARK: One photo, several files

    /// RAW + JPEG + sidecar, held by a Replace that failed at landing and could not be put back.
    private func heldPhoto(_ s: BackupStore, _ text: String = "old", metadata: MetadataStore? = nil,
                           stars: [String: FileRecord] = [:], trash: FakeTrash? = nil) async throws -> [HeldPhoto] {
        let names = ["x.jpg", "x.ORF", "x.xmp"]
        let before = Set(await s.heldPhotos().map(\.id))
        for name in names {
            let url = try tmp.file(name, "\(text) \(name)", in: "dest")
            guard let metadata, let record = stars[name] else { continue }
            try await metadata.setRating(record.rating, for: url)
            try await metadata.setFlag(record.flagged, for: url)
        }
        await metadata?.waitForProof()
        let source = try XCTUnwrap(ImageGrouping.group(try names.map { try tmp.file($0, "new \($0), longer", in: "src") }, options: .default).first)
        let ops = FileOps(metadata: metadata, backups: s, watchers: nil,
                          trashItem: { url in
                              guard let trash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
                              return try trash.trash(url)
                          },
                          copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                          removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: { at, _ in if at != .removeOld { throw POSIXError(.EIO) } })
        for try await _ in ops.copy([source], to: dest, conflicts: .always(.replace)) {}
        return await s.heldPhotos().filter { !before.contains($0.id) }
    }
    private func inDest() -> [String: String] {
        Dictionary(uniqueKeysWithValues: ((try? FileManager.default.contentsOfDirectory(atPath: dest.path)) ?? []).map { ($0, readString(dest.appendingPathComponent($0)) ?? "?") })
    }

    /// Only the JPEG's name is taken: the RAW and the sidecar get the same " 2" name.
    func testAPhotoComesBackUnderOneName() async throws {
        let s = store()
        let held = try await heldPhoto(s)
        XCTAssertEqual(Set(held.map(\.name)), ["x.jpg", "x.ORF", "x.xmp"])
        XCTAssertEqual(Set(held.map(\.photo)).count, 1, "one photo")
        try tmp.file("x.jpg", "another photo", in: "dest")
        let back = try await s.restoreHeld(held.map(\.id), ratings: nil)
        XCTAssertEqual(inDest(), ["x.jpg": "another photo", "x 2.jpg": "old x.jpg", "x 2.ORF": "old x.ORF", "x 2.xmp": "old x.xmp"])
        for file in held { XCTAssertEqual(back[file.id].flatMap(readString), "old \(file.name)", "by id") }
        let left = await s.heldPhotos()
        XCTAssertTrue(left.isEmpty)
        for name in ["x 2.jpg", "x 2.ORF"] {
            let history = await s.records(for: dest.appendingPathComponent(name)).count
            XCTAssertEqual(history, 1, "\(name): its history is with it")
        }
    }

    /// The second file can't be copied, or its name is taken in the last moment: nothing comes back, all stay held.
    func testAPhotoComesBackCompletelyOrNotAtAll() async throws {
        for full in [true, false] {
            let armed = OSAllocatedUnfairLock(initialState: 0), dest = self.dest!
            let clock = self.clock
            let s = BackupStore(root: tmp.url.appendingPathComponent("Backups-\(full)"), retentionDays: { 30 }, maxBytes: { 0 }, now: { clock.withLock { $0 } },
                                copier: { from, to in
                if armed.withLock({ if $0 > 0 { $0 += 1 }; return $0 }) == 3 {            // the second file that is put back
                    if full { throw POSIXError(.ENOSPC) }
                    try Data("somebody else".utf8).write(to: dest.appendingPathComponent(from.lastPathComponent))
                }
                try FileManager.default.copyItem(at: from, to: to)
            })
            let held = try await heldPhoto(s)
            armed.withLock { $0 = 1 }
            do { _ = try await s.restoreHeld(held.map(\.id), ratings: nil); XCTFail("full \(full)") } catch {
                switch error as? FileOpsError {
                case .diskFull where full, .nameTaken where !full: break
                default: XCTFail("\(error)")
                }
            }
            XCTAssertEqual(Array(inDest().values), full ? [] : ["somebody else"], "nothing of the photo is there, no hidden file")
            let still = await s.heldPhotos()
            XCTAssertEqual(Set(still.map(\.id)), Set(held.map(\.id)), "all are held")
            // The next try works.
            armed.withLock { $0 = 0 }
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try await s.restoreHeld(held.map(\.id), ratings: nil)
            XCTAssertEqual(Set(inDest().keys), ["x.jpg", "x.ORF", "x.xmp"])
            try FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        }
    }

    /// Two photos had the name one after the other. They are told apart, also after a restart, and can't be mixed.
    func testTwoPhotosWithOneNameAreNotOnePhoto() async throws {
        let s = store()
        let first = try await heldPhoto(s, "first")
        advance(days: 1)
        let second = try await heldPhoto(s, "second")
        XCTAssertNotEqual(first[0].photo, second[0].photo)
        let relaunched = store()
        let all = await relaunched.heldPhotos()
        XCTAssertEqual(all.count, 6)
        XCTAssertEqual(Dictionary(grouping: all, by: \.photo).values.map(\.count), [3, 3])
        do { _ = try await relaunched.restoreHeld(all.map(\.id), ratings: nil); XCTFail("two photos in one call") } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "these files do not belong to one photo")
        }
        XCTAssertEqual(inDest(), [:])
        try await relaunched.restoreHeld(first.map(\.id), ratings: nil)
        try await relaunched.restoreHeld(second.map(\.id), ratings: nil)
        XCTAssertEqual(inDest(), ["x.jpg": "first x.jpg", "x.ORF": "first x.ORF", "x.xmp": "first x.xmp",
                                  "x 2.jpg": "second x.jpg", "x 2.ORF": "second x.ORF", "x 2.xmp": "second x.xmp"])
    }

    private func hold(_ name: String, _ s: BackupStore) async throws {
        let url = try tmp.file(name, "old \(name)", in: "dest")
        try await s.backup(url, reason: .replace)
        await s.detachForReplace(chainAt: url, untilRestored: true)
        try FileManager.default.removeItem(at: url)
    }

    /// Two photos ticked in a list are two calls. In one call the RAW of the one would get the other's name.
    func testFilesOfTwoPhotosInOneCallAreRefused() async throws {
        let s = store()
        for name in ["IMG_1.jpg", "IMG_2.ORF"] { try await hold(name, s) }
        try tmp.file("IMG_1.jpg", "another photo", in: "dest")
        let held = await s.heldPhotos()
        do { _ = try await s.restoreHeld(held.map(\.id), ratings: nil); XCTFail("two photos") } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "these files do not belong to one photo")
        }
        XCTAssertEqual(inDest(), ["IMG_1.jpg": "another photo"])
        let still = await s.heldPhotos().count
        XCTAssertEqual(still, 2)
    }

    /// A Replace takes every file with the name away, also a JPEG and a PNG: they come back in one call.
    func testEveryFileOfOneNameComesBackInOneCall() async throws {
        let s = store()
        for name in ["x.jpg", "x.png", "x.ORF", "x.ORF.xmp"] { try await hold(name, s) }
        try tmp.file("X.PNG", "another photo", in: "dest")
        let held = await s.heldPhotos()
        try await s.restoreHeld(held.map(\.id), ratings: nil)
        XCTAssertEqual(inDest(), ["X.PNG": "another photo", "x 2.jpg": "old x.jpg", "x 2.png": "old x.png",
                                  "x 2.ORF": "old x.ORF", "x 2.ORF.xmp": "old x.ORF.xmp"])
    }

    /// One id is not held any more: the others stay as they are.
    func testAnUnknownFileStopsTheCall() async throws {
        let s = store()
        let held = try await heldPhoto(s)
        do { _ = try await s.restoreHeld(held.map(\.id) + [UUID()], ratings: nil); XCTFail("unknown") } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "this photo is not in Shrike's backups any more")
        }
        XCTAssertEqual(inDest(), [:])
        let still = await s.heldPhotos().count
        XCTAssertEqual(still, 3)
        let nothing = try await s.restoreHeld([UUID](), ratings: nil)
        XCTAssertTrue(nothing.isEmpty)
    }

    /// A name of 255 bytes is taken: the photo gives up its last letters for the number.
    func testAPhotoWithAVeryLongNameComesBackToo() async throws {
        for letter in ["n", "é"] {
            let s = BackupStore(root: tmp.url.appendingPathComponent("Backups-\(letter)"), retentionDays: { 30 })
            let stem = String(repeating: letter, count: 251 / letter.utf8.count), names = ["\(stem).jpg", "\(stem).ORF"]
            for name in names { try await hold(name, s) }
            try tmp.file(names[0], "another photo", in: "dest")
            let held = await s.heldPhotos()
            let back = try await s.restoreHeld(held.map(\.id), ratings: nil)
            XCTAssertEqual(Set(back.values.map { $0.deletingPathExtension().lastPathComponent }).count, 1, "one name for both")
            for url in back.values {
                XCTAssertLessThanOrEqual(url.lastPathComponent.precomposedStringWithCanonicalMapping.utf8.count, 255, "as disks count, with the accents joined")
                XCTAssertTrue(url.lastPathComponent.contains(" 2."), url.lastPathComponent)
                XCTAssertTrue(readString(url)?.hasPrefix("old") == true)
            }
            XCTAssertEqual(readString(dest.appendingPathComponent(names[0])), "another photo")
        }
    }

    /// A hold that was written only for the older record (a full disk): the photo is listed and comes back.
    func testAHoldOnAnOlderRecordOnlyIsFound() async throws {
        try await crash(store(), edited: true)
        let root = tmp.url.appendingPathComponent("Backups")
        let files = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { $0.lastPathComponent == BackupStore.recordFileName }
        XCTAssertEqual(files.count, 2)
        for file in files {
            var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            if json["reason"] as? String == "replace" { json["heldFor"] = nil }
            try JSONSerialization.data(withJSONObject: json).write(to: file)
        }
        let s = store()
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        XCTAssertEqual(photo.name, "x.jpg")
        try await s.restoreHeld([photo.id], ratings: nil)
        XCTAssertEqual(readString(old), "old")
    }

    func testAReleasedPhotoIsNotHeldAnyMore() async throws {
        let s = store()
        let held = try await heldPhoto(s)
        await s.releaseHeld(held.map(\.id))
        for each in [s, store()] {
            let left = await each.heldPhotos()
            XCTAssertTrue(left.isEmpty)
        }
        advance(days: 31)
        await s.reap()
        let count = await s.allRecords().count
        XCTAssertEqual(count, 0)
    }

    /// "Keep the new one" on an old question: only while there is a new one.
    func testAHeldPhotoIsReleasedForANewOneOnlyWhenThereIsOne() async throws {
        let s = store()
        let ids = try await heldPhoto(s).map(\.id)
        XCTAssertEqual(ids.count, 3)
        let none = await s.releaseHeldIfReplaced(ids)
        XCTAssertFalse(none, "nothing is at the names")
        var left = await s.heldPhotos().count
        XCTAssertEqual(left, 3, "the only copy stays held")
        // The new photo is a JPEG alone: it replaces the whole old photo, as Replace does.
        try tmp.file("x.jpg", "the new one", in: "dest")
        let released = await s.releaseHeldIfReplaced(ids)
        XCTAssertTrue(released)
        left = await s.heldPhotos().count
        XCTAssertEqual(left, 0)
        let again = await s.releaseHeldIfReplaced(ids)
        XCTAssertTrue(again, "nothing is held any more: nothing to ask")
        let count = await s.allRecords().count
        XCTAssertEqual(count, 3, "on the normal clock, not deleted")
    }

    /// "Shrike deletes the old copy after 30 days", also while the new photo sits at the name.
    func testAReleasedPhotoExpiresWhileTheNewOneIsThere() async throws {
        let s = store(), ids = try await heldPhoto(s).map(\.id)
        try tmp.file("x.jpg", "the new one", in: "dest")
        let released = await s.releaseHeldIfReplaced(ids)
        XCTAssertTrue(released)
        advance(days: 29.9)
        await s.reap()
        var count = await s.allRecords().count
        XCTAssertEqual(count, 3, "not before")
        advance(days: 0.2)
        await s.reap()
        count = await s.allRecords().count
        XCTAssertEqual(count, 0, "at the next clean-up")
        XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "the new one")
    }

    /// Another app writes a new sidecar: that is no new photo.
    func testASidecarAtTheNameIsNoNewPhoto() async throws {
        let s = store()
        let held = try await heldPhoto(s), ids = held.map(\.id)
        try tmp.file("x.xmp", "new keywords", in: "dest")
        let released = await s.releaseHeldIfReplaced(ids)
        XCTAssertFalse(released)
        var left = await s.heldPhotos().count
        XCTAssertEqual(left, 3, "the only copy stays held")
        // A held sidecar on its own: there the sidecar is the new one.
        let alone = try XCTUnwrap(held.first { $0.name == "x.xmp" }).id
        let sidecar = await s.releaseHeldIfReplaced([alone])
        XCTAssertTrue(sidecar)
        // The RAW counts as much as the JPEG.
        try tmp.file("x.ORF", "new raw", in: "dest")
        let raw = await s.releaseHeldIfReplaced(ids)
        XCTAssertTrue(raw)
        left = await s.heldPhotos().count
        XCTAssertEqual(left, 0)
    }

    func testTheMissingDiskHasAName() async throws {
        XCTAssertEqual(FileOps.missingDisk(of: URL(fileURLWithPath: "/Volumes/SHRIKE TEST DISK/DCIM/100")), "SHRIKE TEST DISK")
        XCTAssertNil(FileOps.missingDisk(of: dest))
        let s = store()
        _ = try await heldPhoto(s)
        try FileManager.default.removeItem(at: dest)
        let photo = try await XCTUnwrapAsync(await s.heldPhotos().first)
        XCTAssertEqual(photo.state, .folderUnavailable)
        XCTAssertNil(photo.missingDisk, "its disk is there, only the folder is not")
    }

    // MARK: Stars

    /// The photo has its stars and flag again under its own name and under a " 2" name, after a restart,
    /// and the photo that has the name now keeps its own. No camera data, so only size and date help the store.
    func testAPhotoThatComesBackHasItsStars() async throws {
        for (attributes, taken, trash) in [(false, false, false), (false, true, false), (true, false, false), (true, true, false), (false, true, true), (true, true, true)] {
            let label = "on the file \(attributes), name taken \(taken), Trash \(trash)"
            for name in ["dest", "src", "Backups"] { try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent(name)) }
            let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/\(UUID().uuidString).sqlite"), writeFileAttributes: { attributes })
            let jpeg = dest.appendingPathComponent("x.jpg"), stars = ["x.jpg": FileRecord(rating: 5, flagged: true), "x.ORF": FileRecord(rating: 3, flagged: false)]
            let bin = trash ? FakeTrash(folder: tmp.url.appendingPathComponent("_trash-\(UUID().uuidString)")) : nil
            let s = store()
            let held = try await heldPhoto(s, metadata: metadata, stars: stars, trash: bin)
            if trash { try FileManager.default.removeItem(at: XCTUnwrap(bin).folder) }           // the Trash was emptied
            if taken {
                try tmp.file("x.jpg", "another photo, with stars of its own", in: "dest")
                try await metadata.setRating(2, for: jpeg)
                await metadata.waitForProof()
            }
            let back = try await store().restoreHeld(held.map(\.id), ratings: metadata)
            for name in ["x.jpg", "x.ORF", "x.xmp"] {
                let want = stars[name] ?? FileRecord()
                let url = try XCTUnwrap(back[try XCTUnwrap(held.first { $0.name == name }).id])
                XCTAssertEqual(url.lastPathComponent.hasPrefix("x 2"), taken, label)
                let now = await metadata.records(for: [url])[url]
                XCTAssertEqual(now, want, "\(label): \(url.lastPathComponent)")
                if attributes, want != FileRecord() { XCTAssertEqual(FileAttributes.rating(at: url), want.rating, label) }
            }
            if taken {
                let other = await metadata.records(for: [jpeg])[jpeg]
                XCTAssertEqual(other, FileRecord(rating: 2, flagged: false), "\(label): the photo that has the name")
            }
        }
    }

    // MARK: Undo of a copy without a Trash

    private func noTrashOps(_ s: BackupStore, _ checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) -> FileOps {
        FileOps(metadata: nil, backups: s, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint)
    }
    private func copied(_ sources: [URL], _ ops: FileOps, move: Bool = false) async throws -> FileOpProgress {
        var last: FileOpProgress?
        let groups = sources.map { ImageGroup(primary: $0) }
        for try await p in move ? ops.move(groups, to: dest, conflicts: .always(.replace)) : ops.copy(groups, to: dest, conflicts: .always(.replace)) { last = p }
        return try XCTUnwrap(last)
    }

    /// Two photos with one name replace each other; Undo goes all the way back to the old photo.
    func testUndoOfTwoCopiesWithOneNameBringsTheOldPhotoBack() async throws {
        let s = store(), ops = noTrashOps(s)
        try tmp.file("x.jpg", "old", in: "dest")
        let last = try await copied([try tmp.file("x.jpg", "A", in: "a"), try tmp.file("x.jpg", "B", in: "b")], ops)
        XCTAssertEqual(last.receipt.items.count, 2)
        _ = try await ops.undo(last.receipt)
        XCTAssertEqual(readString(old), "old")
    }

    /// The original is gone meanwhile: the copy is the only one left, so Undo leaves it.
    func testUndoLeavesACopyWhoseOriginalIsGone() async throws {
        let ops = noTrashOps(store())
        let source = try tmp.file("n.jpg", "photo", in: "a")
        let last = try await copied([source], ops)
        try FileManager.default.removeItem(at: source)
        do { _ = try await ops.undo(last.receipt); XCTFail("says so") } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "the original is gone, so the copy was left in place")
        }
        XCTAssertEqual(readString(dest.appendingPathComponent("n.jpg")), "photo")
    }

    // MARK: The disk goes away

    func testAFolderThatGoesAwaySaysSoAndNotThatThePhotoIsGone() async throws {
        let dest = self.dest!, away = tmp.url.appendingPathComponent("away")
        for step in [FileOps.TransferStep.removeOld, .place] {
            try tmp.file("x.jpg", "old", in: "dest")
            let source = try tmp.file("x.jpg", "new", in: "a")
            let ops = noTrashOps(store()) { at, _ in if at == step { try? FileManager.default.moveItem(at: dest, to: away) } }
            let last = try await copied([source], ops, move: true)
            var error = try XCTUnwrap(last.failures.first?.error)
            if case .notUndone(_, let cause) = error { error = cause }
            XCTAssertEqual(error, .destinationUnavailable(dest), "\(step)")
            XCTAssertEqual(readString(source), "new")
            try? FileManager.default.removeItem(at: away)
        }
        // On a disk under /Volumes that is not mounted any more, the text names the disk.
        let gone = FileOps.unavailable(URL(fileURLWithPath: "/Volumes/SHRIKE TEST DISK/Photos"))
        XCTAssertEqual(gone.failureReason, "the disk “SHRIKE TEST DISK” is no longer connected")
        XCTAssertEqual(FileOps.unavailable(dest), .destinationUnavailable(dest))
    }
}

private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }

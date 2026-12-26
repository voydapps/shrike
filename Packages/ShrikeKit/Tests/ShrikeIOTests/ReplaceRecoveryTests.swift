//
//  ReplaceRecoveryTests.swift
//  ShrikeIOTests
//
//  Replace on a disk without a Trash: the old photo is removed only when the new one is
//  completely on the disk, and a step that fails never leaves the old photo unreachable.
//

import XCTest
import os
import ShrikeCore
@testable import ShrikeIO

final class ReplaceRecoveryTests: XCTestCase {

    var tmp: IOTempDir!
    var dest: URL!
    let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    let allNames = ["x.jpg", "x.ORF", "x.xmp"]

    override func setUpWithError() throws {
        tmp = IOTempDir("ReplaceRecovery")
        dest = try tmp.dir("dest")
    }

    override func tearDown() {
        setWritable(dest, true)
        tmp.cleanup()
        super.tearDown()
    }

    // MARK: Fixture

    private func store(maxBytes: Int64 = 0) -> BackupStore {
        let clock = self.clock
        return BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 },
                           maxBytes: { maxBytes }, now: { clock.withLock { $0 } })
    }

    /// RAW + JPEG + sidecar on both sides, with different contents.
    private func fixture(_ names: [String]? = nil) throws -> ImageGroup {
        let names = names ?? allNames
        let urls = try names.map { try tmp.file($0, "new \($0)", in: "src") }
        for name in names { try tmp.file(name, "old \(name)", in: "dest") }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }

    private func contents(_ folder: URL) -> [String: String] {
        var out: [String: String] = [:]
        for name in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            out[name] = readString(folder.appendingPathComponent(name))
        }
        return out
    }
    private func old(_ names: [String]? = nil) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (names ?? allNames).map { ($0, "old \($0)") })
    }
    private func new(_ names: [String]? = nil) -> [String: String] {
        Dictionary(uniqueKeysWithValues: (names ?? allNames).map { ($0, "new \($0)") })
    }

    private func drain(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in stream { last = p }
        return try XCTUnwrap(last)
    }

    private func run(_ kind: FileOpReceipt.Kind, _ ops: FileOps, _ group: ImageGroup) async throws -> FileOpProgress {
        try await drain(kind == .copy ? ops.copy([group], to: dest, conflicts: .always(.replace))
                                      : ops.move([group], to: dest, conflicts: .always(.replace)))
    }

    // MARK: During the copy

    /// While the new files are being written, every old file is still at its place.
    func testTheOldPhotoIsStillThereWhileTheNewOneIsBeingCopied() async throws {
        for kind in [FileOpReceipt.Kind.copy, .move] {
            let group = try fixture()
            let missing = OSAllocatedUnfairLock(initialState: [String]())
            let (dest, names) = (self.dest!, allNames)
            let ops = FileOps(metadata: nil, backups: store(), watchers: nil, trashItem: noTrash, copyFile: { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                for n in names where readString(dest.appendingPathComponent(n)) != "old \(n)" { missing.withLock { $0.append(n) } }
            }, sameVolume: { _, _ in false })
            let last = try await run(kind, ops, group)
            XCTAssertTrue(last.failures.isEmpty)
            XCTAssertEqual(missing.withLock { $0 }, [], "\(kind): removed before the new photo was complete")
            XCTAssertEqual(contents(dest), new())
        }
    }

    /// The copy of the last file fails and the disk refuses every write from then on. Nothing was removed yet.
    func testAFailedCopyOnADiskThatRefusesWritesLosesNothing() async throws {
        for kind in [FileOpReceipt.Kind.copy, .move] {
            setWritable(dest, true)
            let group = try fixture()
            let dest = self.dest!
            let count = OSAllocatedUnfairLock(initialState: 0)
            let ops = FileOps(metadata: nil, backups: store(), watchers: nil, trashItem: noTrash, copyFile: { from, to in
                if count.withLock({ $0 += 1; return $0 }) == 3 {
                    setWritable(dest, false)
                    throw POSIXError(.EIO)
                }
                try FileManager.default.copyItem(at: from, to: to)
            }, sameVolume: { _, _ in false })
            let last = try await run(kind, ops, group)
            XCTAssertEqual(last.failures.count, 1)
            XCTAssertEqual(contents(dest).filter { !$0.key.hasPrefix(".") }, old(), "\(kind): the old photo is untouched")
            XCTAssertEqual(contents(tmp.url.appendingPathComponent("src")), new(), "\(kind): the source is untouched")
        }
    }

    // MARK: Step by step

    private func ops(_ s: BackupStore, crossVolume: Bool = true, trash: (@Sendable (URL) throws -> URL)? = nil,
                     _ checkpoint: @escaping @Sendable (FileOps.TransferStep, URL) throws -> Void) -> FileOps {
        FileOps(metadata: nil, backups: s, watchers: nil, trashItem: trash ?? noTrash,
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) },
                sameVolume: { _, _ in !crossVolume },
                removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint)
    }

    private enum Way: CaseIterable { case copy, moveAcross, moveOnOneVolume
        var kind: FileOpReceipt.Kind { self == .copy ? .copy : .move }
        var crossVolume: Bool { self != .moveOnOneVolume }
    }

    private var src: URL { tmp.url.appendingPathComponent("src") }

    /// Any one step fails for any one file of the group: everything is as before, and nothing is held.
    func testAnyFailedStepPutsTheWholeGroupBack() async throws {
        for way in Way.allCases {
            for step in [FileOps.TransferStep.removeOld, .place] {
                for name in allNames {
                    let label = "\(way) \(step) \(name)"
                    let s = store()
                    let group = try fixture()
                    let ops = ops(s, crossVolume: way.crossVolume) { at, url in
                        if at == step, url.lastPathComponent == name { throw POSIXError(.EIO) }
                    }
                    let last = try await run(way.kind, ops, group)
                    guard case .io? = last.failures.first?.error else { return XCTFail("\(label): \(last.failures)") }
                    XCTAssertEqual(contents(dest), old(), label)
                    XCTAssertEqual(contents(src), new(), label)
                    XCTAssertTrue(last.receipt.isEmpty, label)
                    for name in allNames {
                        let file = dest.appendingPathComponent(name)
                        let chain = await s.records(for: file)
                        XCTAssertFalse(chain.isEmpty, "\(label): the history of \(name) is back at its path")
                        XCTAssertTrue(chain.allSatisfy { $0.detachedAt == nil && $0.heldFor == nil }, label)
                    }
                    try FileManager.default.removeItem(at: tmp.url.appendingPathComponent("Backups"))
                }
            }
        }
    }

    /// The swap fails and the put-back fails too. The failure names the files and where their copies
    /// are, clean-ups never delete them, a new photo there does not inherit them, Undo brings them back.
    func testAFailedPutBackIsReportedKeptAndUndoable() async throws {
        for way in Way.allCases {
            let label = "\(way)"
            clock.withLock { $0 = Date(timeIntervalSince1970: 1_800_000_000) }
            let s = store(maxBytes: 1)                        // always over the cap, so that pass runs too
            let group = try fixture()
            // The old JPEG was edited before: its newest record is not the first one of its chain.
            let oldPhoto = dest.appendingPathComponent("x.jpg")
            try await s.backup(oldPhoto, reason: .save)
            try Data("old x.jpg".utf8).write(to: oldPhoto)
            await s.noteWritten(oldPhoto)
            let dest = self.dest!
            let failing = ops(s, crossVolume: way.crossVolume) { at, _ in
                if at == .place { setWritable(dest, false) }   // from here on the real disk calls fail
            }
            let last = try await run(way.kind, failing, group)
            setWritable(dest, true)

            guard case .notUndone(let left, let cause)? = last.failures.first?.error else {
                return XCTFail("\(label): \(last.failures)")
            }
            XCTAssertEqual(Set(left.inBackups.map(\.lastPathComponent)), Set(allNames), label)
            XCTAssertTrue(left.inTrash.isEmpty && left.withoutCopy.isEmpty, label)
            guard case .permissionDenied = cause else { return XCTFail("\(label): \(cause)") }
            for name in allNames { XCTAssertTrue(left.text.contains("“\(name)”"), left.text) }
            XCTAssertTrue(left.text.contains("Shrike's backups"), left.text)
            XCTAssertEqual(contents(src), new(), "\(label): the source is untouched")
            XCTAssertTrue(last.receipt.items.isEmpty)
            XCTAssertFalse(last.receipt.isEmpty, "\(label): there is something for Undo")

            // Far past retention and over the cap, also after a relaunch.
            clock.withLock { $0 = $0.addingTimeInterval(400 * 86_400) }
            let relaunched = store(maxBytes: 1)
            for each in [s, relaunched] {
                let before = await each.allRecords().count
                await each.purge(olderThan: 30)
                await each.reap()
                let after = await each.allRecords().count
                XCTAssertEqual(after, before, "\(label): the only copy is never reaped")
            }

            // A new photo at the path has no history, before and after its first edit.
            try Data("a new photo".utf8).write(to: oldPhoto)
            var canRevert = await s.availability(for: oldPhoto).canRevert
            XCTAssertFalse(canRevert, label)
            try await s.backup(oldPhoto, reason: .save)
            try Data("a new photo, edited".utf8).write(to: oldPhoto)
            await s.noteWritten(oldPhoto)
            try await s.revertToOriginal(oldPhoto)
            XCTAssertEqual(readString(oldPhoto), "a new photo", "\(label): never the old photo")
            try FileManager.default.removeItem(at: oldPhoto)

            _ = try await failing.undo(last.receipt)
            XCTAssertEqual(contents(dest).filter { !$0.key.hasPrefix(".") }, old(), "\(label): Undo brings them back")
            canRevert = await s.availability(for: oldPhoto).canRevert
            XCTAssertTrue(canRevert, "\(label): with its own history")
            let live = await s.records(for: oldPhoto)
            XCTAssertTrue(live.allSatisfy { $0.heldFor == nil && $0.detachedAt == nil }, label)

            try FileManager.default.removeItem(at: dest)
            try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
            try FileManager.default.removeItem(at: tmp.url.appendingPathComponent("Backups"))
        }
    }

    /// Removing the second old file fails and the first one can't be put back.
    func testAFailedRemovalWhosePutBackFailsIsReportedToo() async throws {
        let s = store()
        let group = try fixture()
        let failing = ops(s) { at, url in
            if at == .removeOld, url.lastPathComponent == "x.ORF" { throw POSIXError(.EIO) }
            if at == .putBack { throw POSIXError(.EIO) }
        }
        let last = try await run(.copy, failing, group)
        guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(left.inBackups.map(\.lastPathComponent), ["x.jpg"])
        XCTAssertEqual(last.receipt.notPutBack.map(\.original.lastPathComponent), ["x.jpg"])
        XCTAssertEqual(contents(dest), old(["x.ORF", "x.xmp"]), "the others were not touched, no hidden file is left")
    }

    /// Another app writes a file at the name in the moment of the swap. It stays, and the old photo is reported.
    func testAFileThatAppearsAtTheSwapStaysAndTheOldPhotoIsKept() async throws {
        let s = store()
        let group = try fixture(["x.jpg"])
        let ops = ops(s) { at, url in if at == .place { try Data("someone else".utf8).write(to: url) } }
        let last = try await run(.copy, ops, group)
        XCTAssertEqual(contents(dest), ["x.jpg": "someone else"])
        guard case .notUndone(let left, .nameTaken)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(left.inBackups.map(\.lastPathComponent), ["x.jpg"])
        let here = await s.records(for: dest.appendingPathComponent("x.jpg"))
        XCTAssertTrue(here.isEmpty, "the other file does not inherit the old photo's history")
    }

    /// With a Trash the old photo stays in the Trash when it can't be put back, and the failure says so.
    func testWithATrashAFailedPutBackSaysTheOldPhotoIsInTheTrash() async throws {
        let s = store()
        let group = try fixture()
        let bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash"))
        let dest = self.dest!
        let failing = ops(s, trash: { try bin.trash($0) }) { at, _ in if at == .place { setWritable(dest, false) } }
        let last = try await run(.move, failing, group)
        setWritable(dest, true)
        guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(Set(left.inTrash.map(\.lastPathComponent)), Set(allNames))
        XCTAssertTrue(left.text.hasSuffix("They are in the Trash"), left.text)
        _ = try await failing.undo(last.receipt)
        XCTAssertEqual(contents(dest).filter { !$0.key.hasPrefix(".") }, old())
        XCTAssertEqual(contents(bin.folder), [:], "they came out of the Trash, no duplicate is left there")
    }

    /// Undo of a finished Replace whose put-back fails: said, and off the clock.
    func testAnUndoWhosePutBackFailsSaysSoAndKeepsTheCopy() async throws {
        let s = store()
        let group = try fixture(["x.jpg"])
        let fail = OSAllocatedUnfairLock(initialState: true)
        let ops = ops(s) { at, _ in if at == .putBack, fail.withLock({ $0 }) { throw POSIXError(.EIO) } }
        let last = try await run(.copy, ops, group)
        XCTAssertTrue(last.failures.isEmpty)
        let onClock = await s.allRecords()
        XCTAssertTrue(onClock.allSatisfy { $0.detachedAt != nil && $0.heldFor == nil },
                      "after a Replace that worked the old photo is on the retention clock, as before")
        do { _ = try await ops.undo(last.receipt); XCTFail("the put-back failed") } catch {
            guard case .notUndone(let left, _)? = error as? FileOpsError else { return XCTFail("\(error)") }
            XCTAssertEqual(left.inBackups.map(\.lastPathComponent), ["x.jpg"])
        }
        clock.withLock { $0 = $0.addingTimeInterval(400 * 86_400) }
        await s.reap()
        let kept = await s.allRecords().count
        XCTAssertEqual(kept, 1)
        // A second try works.
        fail.withLock { $0 = false }
        _ = try await ops.undo(last.receipt)
        XCTAssertEqual(contents(dest), old(["x.jpg"]))
    }

    /// What a crash right after the old photo was deleted leaves behind: a copy that is never reaped.
    func testFromTheMomentTheOldPhotoIsGoneItsCopyIsHeld() async throws {
        let s = store()
        let group = try fixture(["x.jpg"])
        let root = tmp.url.appendingPathComponent("Backups")
        let onDisk = OSAllocatedUnfairLock(initialState: [String]())
        let ops = ops(s) { at, _ in
            guard at == .place else { return }
            let files = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            onDisk.withLock { $0 = files.filter { $0.lastPathComponent == BackupStore.recordFileName }.compactMap(readString) }
        }
        _ = try await run(.copy, ops, group)
        let records = onDisk.withLock { $0 }
        XCTAssertEqual(records.count, 1)
        XCTAssertTrue(records.allSatisfy { $0.contains("\"heldFor\"") }, "\(records)")
    }

    /// A copy that came out too short is never swapped in.
    func testAnIncompleteCopyNeverReplacesTheOldPhoto() async throws {
        let group = try fixture()
        let ops = FileOps(metadata: nil, backups: store(), watchers: nil, trashItem: noTrash, copyFile: { from, to in
            try Data((from.pathExtension == "xmp" ? "short" : try String(contentsOf: from, encoding: .utf8)).utf8).write(to: to)
        }, sameVolume: { _, _ in false })
        let last = try await run(.move, ops, group)
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(contents(dest), old())
        XCTAssertEqual(contents(src), new())
    }

    /// The file changes between its backup and its removal: the backup is not the photo any more.
    func testAnOldPhotoThatChangesAfterItsBackupIsNotDeleted() async throws {
        let s = store()
        let group = try fixture(["x.jpg"])
        let ops = ops(s) { at, url in if at == .removeOld { try Data("edited just now".utf8).write(to: url) } }
        let last = try await run(.copy, ops, group)
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(contents(dest), ["x.jpg": "edited just now"])
    }

    // MARK: A move that fails half way

    private func moveOps(_ s: BackupStore, copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
                         remove: @escaping @Sendable (URL) throws -> Void) -> FileOps {
        FileOps(metadata: nil, backups: s, watchers: nil, trashItem: noTrash, copyFile: copy,
                sameVolume: { _, _ in false }, removeFile: remove)
    }

    private func pair() throws -> ImageGroup {
        let urls = try ["x.jpg", "x.ORF"].map { try tmp.file($0, "new \($0)", in: "src") }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }

    /// The copy of the second file fails and the old folder refuses writes: no source was removed yet.
    func testAMoveWhoseSecondCopyFailsLeavesThePairAtTheOldPlace() async throws {
        let group = try pair()
        let src = self.src
        defer { setWritable(src, true) }
        let ops = moveOps(store(), copy: { from, to in
            if from.lastPathComponent == "x.ORF" { setWritable(src, false); throw POSIXError(.EIO) }
            try FileManager.default.copyItem(at: from, to: to)
        }, remove: { try FileManager.default.removeItem(at: $0) })
        let last = try await drain(ops.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(contents(src), new(["x.jpg", "x.ORF"]))
        XCTAssertEqual(contents(dest), [:])
    }

    /// The old disk goes away after the first source was removed: the pair is complete at the new place.
    func testAMoveWhoseOldDiskGoesAwayIsCompleteAtTheNewPlace() async throws {
        let group = try pair()
        let (src, away) = (self.src, tmp.url.appendingPathComponent("away"))
        let ops = moveOps(store(), remove: { url in
            if url.lastPathComponent == "x.ORF" { try FileManager.default.moveItem(at: src, to: away) }
            try FileManager.default.removeItem(at: url)
        })
        let last = try await drain(ops.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertTrue(last.failures.isEmpty)
        XCTAssertEqual(contents(dest), new(["x.jpg", "x.ORF"]))
    }

    /// The second source can't be removed: the first one comes back, nothing stays at the new place.
    func testAMoveWhoseSecondSourceStaysIsUndoneCompletely() async throws {
        let group = try pair()
        let ops = moveOps(store(), remove: { url in
            if url.lastPathComponent == "x.ORF" { throw POSIXError(.EACCES) }
            try FileManager.default.removeItem(at: url)
        })
        let last = try await drain(ops.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(last.failures.map(\.error), [.permissionDenied(src.appendingPathComponent("x.ORF"))])
        XCTAssertEqual(contents(src), new(["x.jpg", "x.ORF"]))
        XCTAssertEqual(contents(dest), [:])
    }

    /// Neither way works any more: the new place keeps the whole pair, the failure names the file that
    /// is only there, and its backups went with it.
    func testAMoveThatCannotBeUndoneKeepsThePairTogetherAndNamesTheFile() async throws {
        let s = store()
        let group = try pair()
        let jpeg = src.appendingPathComponent("x.jpg")
        try await s.backup(jpeg, reason: .save)
        let src = self.src
        defer { setWritable(src, true) }
        let ops = moveOps(s, remove: { url in
            if url.lastPathComponent == "x.ORF" { setWritable(src, false); throw POSIXError(.EACCES) }
            try FileManager.default.removeItem(at: url)
        })
        let last = try await drain(ops.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(contents(dest), new(["x.jpg", "x.ORF"]), "never half of the pair")
        XCTAssertEqual(contents(src), new(["x.ORF"]))
        guard case .notUndone(let left, .permissionDenied)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(left.notMovedBack, [FileMove(from: jpeg, to: dest.appendingPathComponent("x.jpg"))])
        XCTAssertEqual(left.text, "“x.jpg” could not be moved back. It is now in “dest”. “x.ORF” is now in both folders")
        let chain = await s.records(for: dest.appendingPathComponent("x.jpg"))
        XCTAssertEqual(chain.map(\.reason), [.save], "Revert to Original still works for it")
    }

    /// The first source is deleted, the second delete fails, and then the old folder refuses writes. Every file
    /// that stays at the new place is named, and the copies there have the stars.
    func testAMoveThatCannotBeUndoneNamesEveryFileThatStays() async throws {
        let s = store(), group = try fixture(), src = self.src
        let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { false })
        for url in group.allURLs { try await metadata.setRating(4, for: url) }
        defer { setWritable(src, true) }
        let count = OSAllocatedUnfairLock(initialState: 0)
        let o = FileOps(metadata: metadata, backups: s, watchers: nil, trashItem: noTrash, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) },
                        sameVolume: { _, _ in false }, removeFile: { url in
            if count.withLock({ $0 += 1; return $0 }) == 2 { setWritable(src, false); throw POSIXError(.EIO) }
            try FileManager.default.removeItem(at: url)
        })
        let last = try await run(.move, o, group)
        XCTAssertEqual(contents(dest), new())
        guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        let inSrc = Set(contents(src).keys)
        XCTAssertEqual(inSrc.count, 2)
        XCTAssertEqual(Set(left.notMovedBack.map(\.to.lastPathComponent)), Set(allNames).subtracting(inSrc))
        XCTAssertEqual(Set(left.inBoth.map(\.to.lastPathComponent)), inSrc)
        for name in allNames {
            XCTAssertTrue(left.text.contains("“\(name)”"), left.text)
            let url = dest.appendingPathComponent(name)
            let stars = await metadata.records(for: [url])[url]?.rating
            XCTAssertEqual(stars, 4, name)
        }
        XCTAssertTrue(left.text.contains("are now in both folders"), left.text)
        XCTAssertEqual(Set(left.inBackups.map(\.lastPathComponent)), Set(allNames), "the old photo is safe and named too")
    }

    /// The same for a move on one volume, where the files are renamed one by one.
    func testARenameMoveThatCannotBeUndoneNamesTheFile() async throws {
        let s = store()
        let group = try pair()
        try await s.backup(src.appendingPathComponent("x.jpg"), reason: .save)
        let src = self.src
        defer { setWritable(src, true) }
        let ops = ops(s, crossVolume: false) { at, url in
            if at == .place, url.lastPathComponent == "x.ORF" { setWritable(src, false); throw POSIXError(.EIO) }
        }
        let last = try await drain(ops.move([group], to: dest, conflicts: .always(.keepBoth)))
        guard case .notUndone(let left, .io)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(left.notMovedBack.map(\.to), [dest.appendingPathComponent("x.jpg")])
        let chain = await s.records(for: dest.appendingPathComponent("x.jpg"))
        XCTAssertEqual(chain.count, 1)
    }
}

// MARK: - Helpers

private let noTrash: @Sendable (URL) throws -> URL = { _ in
    throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
}

/// A folder that refuses writes, like a disk that was pulled or turned read-only.
private func setWritable(_ folder: URL, _ on: Bool) {
    try? FileManager.default.setAttributes([.posixPermissions: on ? 0o755 : 0o555], ofItemAtPath: folder.path)
}

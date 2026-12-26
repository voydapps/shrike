//
//  TwoSharesTests.swift
//  ShrikeIOTests
//
//  One folder of a server, reached through two shares, and a server that shows new names late. Nothing on
//  this side can tell that it is one folder, so a Move would delete the photo as its own copy. `src` and
//  `dest` play the two shares: what is deleted in one is gone in the other.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class TwoSharesTests: XCTestCase {

    private var tmp: IOTempDir!
    private let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    private var src: URL { tmp.url.appendingPathComponent("src") }
    private var dest: URL { tmp.url.appendingPathComponent("dest") }
    private var root: URL { tmp.url.appendingPathComponent("Backups") }

    override func setUp() { super.setUp(); tmp = IOTempDir("TwoShares") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func store(maxBytes: Int64 = 0, copier: (@Sendable (URL, URL) throws -> Void)? = nil) -> BackupStore {
        let clock = self.clock
        return BackupStore(root: root, retentionDays: { 30 }, maxBytes: { maxBytes }, now: { clock.withLock { $0 } },
                           copier: copier ?? { try FileManager.default.copyItem(at: $0, to: $1) })
    }
    private func advance(days: Double) { clock.withLock { $0 = $0.addingTimeInterval(days * 86_400) } }

    /// `oneFolder`: whether the two shares show one folder.
    private func ops(_ s: BackupStore, oneFolder: Bool, network: Bool = true, metadata: MetadataStore? = nil,
                     _ checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) -> FileOps {
        let (src, dest) = (self.src, self.dest)
        return FileOps(metadata: metadata, backups: s, watchers: nil,
                       trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                       copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                       removeFile: { url in
            try FileManager.default.removeItem(at: url)
            guard oneFolder else { return }
            let other = url.deletingLastPathComponent().path == src.path ? dest : src
            try? FileManager.default.removeItem(at: other.appendingPathComponent(url.lastPathComponent))
        }, checkpoint: checkpoint, isOnNetwork: { _ in network }, arrivalDelay: .milliseconds(20))
    }
    private func fresh(clash: Bool = false) throws -> ImageGroup {
        for url in [src, dest, root] { try? FileManager.default.removeItem(at: url) }
        _ = try tmp.dir("dest")
        let urls = try ["x.jpg", "x.ORF"].map { try tmp.file($0, "photo \($0)", in: "src") }
        if clash { for url in urls { try FileManager.default.copyItem(at: url, to: dest.appendingPathComponent(url.lastPathComponent)) } }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }
    private func run(_ kind: FileOpReceipt.Kind, _ ops: FileOps, _ group: ImageGroup, stop: TransferStop? = nil,
                     each: (FileOpProgress) -> Void = { _ in }) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in kind == .copy ? ops.copy([group], to: dest, conflicts: .always(.replace), stop: stop)
                                         : ops.move([group], to: dest, conflicts: .always(.replace), stop: stop) { last = p; each(p) }
        return try XCTUnwrap(last)
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func hasPhoto(_ folder: URL) -> Bool { ["x.jpg", "x.ORF"].allSatisfy { readString(folder.appendingPathComponent($0)) == "photo \($0)" } }
    private func copies(_ s: BackupStore) async -> Int { await s.allRecords().count }

    // MARK: One folder

    /// Seen at once: the photo is put back where it was, with its stars and history, and the user is told.
    func testAPhotoThatVanishedWithItsSourceIsPutBack() async throws {
        for clash in [false, true] {
            for kind in ["move", "undo"] {
                let label = "clash \(clash), \(kind)"
                let group = try fresh(clash: clash), s = store()
                let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/\(UUID().uuidString).sqlite"), writeFileAttributes: { false })
                let jpeg = src.appendingPathComponent("x.jpg")
                try await metadata.setRating(4, for: jpeg)
                try await s.backup(jpeg, reason: .save)
                await s.noteWritten(jpeg)
                let own = await s.records(for: jpeg).map(\.id)
                if kind == "move" {
                    let last = try await run(.move, ops(s, oneFolder: true, metadata: metadata), group)
                    XCTAssertEqual(last.failures.first?.error.failureReason, "it was not at the new place afterwards, so it was put back", label)
                    XCTAssertTrue(last.receipt.items.isEmpty, label)
                    XCTAssertTrue(hasPhoto(src), "\(label): \(names(src))")
                    let stars = await metadata.records(for: [jpeg])[jpeg]?.rating
                    XCTAssertEqual(stars, 4, label)
                    let history = await s.records(for: jpeg).map(\.id)
                    XCTAssertEqual(history, own, "\(label): its own history, nothing more")
                } else {
                    // The move works (two folders then); its Undo meets the one folder.
                    let done = try await run(.move, ops(s, oneFolder: false, metadata: metadata), group)
                    XCTAssertTrue(done.failures.isEmpty)
                    do { _ = try await ops(s, oneFolder: true, metadata: metadata).undo(done.receipt); XCTFail(label) } catch {}
                    XCTAssertTrue(hasPhoto(dest) || hasPhoto(src), "\(label): \(names(src)) \(names(dest))")
                }
                let held = await s.heldPhotos().count
                XCTAssertEqual(held, 0, label)
            }
        }
    }

    /// The server shows the photo a while longer. It is gone later, and Undo brings it back from the copy.
    func testUndoBringsBackAPhotoThatVanishedLater() async throws {
        let group = try fresh(), s = store()
        let last = try await run(.move, ops(s, oneFolder: false), group)
        XCTAssertTrue(last.failures.isEmpty)
        for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
        _ = try await ops(s, oneFolder: false).undo(last.receipt)
        XCTAssertTrue(hasPhoto(src))
    }

    /// The system still shows the photo when its source was deleted. The look at the end finds that it is gone:
    /// `a.jpg` vanishes while the next photo is on its way. For a Move, and for an Undo of a Copy.
    func testTheLookAtTheEndFindsAPhotoThatVanished() async throws {
        for kind in [FileOpReceipt.Kind.move, .copy] {
            for clash in [false, true] {
                let label = "\(kind) clash \(clash)"
                for url in [src, dest, root] { try? FileManager.default.removeItem(at: url) }
                _ = try tmp.dir("dest")
                let s = store(), src = self.src, dest = self.dest, first = src.appendingPathComponent("a.jpg"), second = src.appendingPathComponent("b.jpg")
                for name in ["a.jpg", "b.jpg"] {
                    let url = try tmp.file(name, "photo \(name)", in: "src")
                    if clash { try FileManager.default.copyItem(at: url, to: dest.appendingPathComponent(name)) }
                }
                let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/\(UUID().uuidString).sqlite"), writeFileAttributes: { false })
                try await metadata.setRating(3, for: first); try await metadata.setRating(2, for: second)
                let undoing = OSAllocatedUnfairLock(initialState: false)
                let o = FileOps(metadata: metadata, backups: s, watchers: nil, trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false }, removeFile: { url in
                    try FileManager.default.removeItem(at: url)
                    // An Undo goes backwards: there `b.jpg` is first.
                    if undoing.withLock({ $0 }) { if url.lastPathComponent == "a.jpg" { try FileManager.default.removeItem(at: src.appendingPathComponent("b.jpg")) } }
                    else if kind == .move, url.lastPathComponent == "b.jpg" { try FileManager.default.removeItem(at: dest.appendingPathComponent("a.jpg")) }
                }, isOnNetwork: { _ in true }, arrivalDelay: .milliseconds(20))
                let groups = [ImageGroup(primary: first), ImageGroup(primary: second)]
                var last: FileOpProgress?
                for try await p in kind == .move ? o.move(groups, to: dest, conflicts: .always(.replace)) : o.copy(groups, to: dest, conflicts: .always(.replace)) { last = p }
                let end = try XCTUnwrap(last), vanished = kind == .move ? first : second
                if kind == .move {
                    XCTAssertEqual(end.failures.map(\.group.primary), [first], label)
                    XCTAssertEqual(end.failures.first?.error.failureReason, "it was not at the new place afterwards, so it was put back", label)
                    XCTAssertEqual(end.receipt.items.map(\.source.primary), [second], label)
                    XCTAssertEqual(end.completed, 2, label)
                } else {
                    XCTAssertTrue(end.failures.isEmpty, label)
                    undoing.withLock { $0 = true }
                    _ = try? await o.undo(end.receipt)
                }
                XCTAssertEqual(readString(vanished), "photo \(vanished.lastPathComponent)", label)
                let stars = await metadata.records(for: [vanished])[vanished]?.rating
                XCTAssertEqual(stars, kind == .move ? 3 : 2, label)
                let kept = await copies(s)
                XCTAssertGreaterThanOrEqual(kept, 2, "\(label): the copies stay for the retention time")
            }
        }
    }

    /// One folder, a Replace, and the old photo comes back through the other path: the photo is there, so nothing
    /// is held and the message does not say that it could not be put back.
    func testNoFalseAlarmWhenThePhotoIsBackThroughTheOtherPath() async throws {
        let group = try fresh(clash: true), s = store(), src = self.src
        let o = ops(s, oneFolder: true) { at, _ in
            // The first path shows nothing any more and takes nothing.
            guard at == .place else { return }
            for name in ["x.jpg", "x.ORF"] { try? FileManager.default.removeItem(at: src.appendingPathComponent(name)) }
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: src.path)
            throw POSIXError(.EIO)
        }
        let last = try await run(.move, o, group)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src.path)
        XCTAssertTrue(hasPhoto(dest))
        guard case .io? = last.failures.first?.error else { return XCTFail("\(last.failures.first?.error.localizedDescription ?? "")") }
        let held = await s.heldPhotos().count
        XCTAssertEqual(held, 0)
    }

    /// The old photo shows up at its place, with exactly its bytes, while it is being put back: it is back. Another
    /// photo there is not it: that one stays, and the old photo is held.
    func testAnOldPhotoThatShowsUpWhileItIsPutBackIsBack() async throws {
        for same in [true, false] {
            let group = try fresh(clash: true), dest = self.dest
            let s = store(copier: { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                guard to.lastPathComponent.contains("shrikerestore"), to.lastPathComponent.contains("x.jpg") else { return }
                try Data((same ? "photo x.jpg" : "PHOTO X.JPG").utf8).write(to: dest.appendingPathComponent("x.jpg"))
            })
            let last = try await run(.move, ops(s, oneFolder: false) { at, _ in if at == .place { throw POSIXError(.EIO) } }, group)
            XCTAssertTrue(hasPhoto(src))
            let old = dest.appendingPathComponent("x.jpg"), held = await s.heldPhotos().map(\.name)
            if same {
                guard case .io? = last.failures.first?.error else { return XCTFail("\(last.failures.first?.error.localizedDescription ?? "")") }
                XCTAssertTrue(hasPhoto(dest))
                XCTAssertEqual(held, [])
            } else {
                guard case .notUndone? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
                XCTAssertEqual(readString(old), "PHOTO X.JPG")
                XCTAssertEqual(held, ["x.jpg"])
            }
        }
    }

    /// What is at the place is an empty file, or another one: that is not the photo. It stays, and the photo is held.
    func testAFileAtThePlaceIsNotTakenForThePhoto() async throws {
        let group = try fresh(), s = store(), src = self.src, dest = self.dest
        let o = FileOps(metadata: nil, backups: s, watchers: nil, trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                        copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false }, removeFile: { url in
            try FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: dest.appendingPathComponent(url.lastPathComponent))
            if url.lastPathComponent == "x.ORF" { try Data().write(to: src.appendingPathComponent("x.jpg")); throw POSIXError(.EIO) }
        }, isOnNetwork: { _ in true }, arrivalDelay: .milliseconds(20))
        _ = try await run(.move, o, group)
        let held = await s.heldPhotos().map(\.name)
        XCTAssertTrue(held.contains("x.jpg"), "\(held)")
        let kept = await copies(s)
        XCTAssertEqual(kept, 2, "no copy was thrown away")
    }

    /// The put-back fails too: the photo is held and can be found, and the message names it.
    func testAVanishedPhotoThatCannotBePutBackIsHeld() async throws {
        let group = try fresh(), s = store(), src = self.src, dest = self.dest
        let o = FileOps(metadata: nil, backups: s, watchers: nil, trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                        copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false }, removeFile: { url in
            try FileManager.default.removeItem(at: url)
            try? FileManager.default.removeItem(at: dest.appendingPathComponent(url.lastPathComponent))
            if url.pathExtension != "jpg" { try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: src.path) }
        }, isOnNetwork: { _ in true }, arrivalDelay: .milliseconds(20))
        let last = try await run(.move, o, group)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src.path)
        guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(Set(left.inBackups.map(\.lastPathComponent)), ["x.jpg", "x.ORF"])
        let held = await store().heldPhotos()
        XCTAssertEqual(Set(held.map(\.name)), ["x.jpg", "x.ORF"])
        XCTAssertEqual(Set(held.map(\.photo)).count, 1, "one photo")
        try await s.restoreHeld(held.map(\.id), ratings: nil)
        XCTAssertTrue(hasPhoto(src))
    }

    /// The second file can't land. Taking the first copy back would delete the photo itself.
    func testARollbackDeletesNothingThere() async throws {
        for kind in [FileOpReceipt.Kind.copy, .move] {
            let group = try fresh()
            let last = try await run(kind, ops(store(), oneFolder: true) { at, url in
                if at == .place, url.pathExtension == "ORF" { throw POSIXError(.EIO) }
            }, group)
            XCTAssertTrue(hasPhoto(src), "\(kind)")
            guard case .notUndone(let left, _)? = last.failures.first?.error else { return XCTFail("\(kind): \(last.failures)") }
            XCTAssertEqual(left.inBoth.map(\.to.lastPathComponent), ["x.jpg"], "named, not deleted")
        }
    }

    /// Undo of a Copy deletes the copy. When that was the photo itself, it is put back.
    func testUndoOfACopyKeepsThePhoto() async throws {
        let group = try fresh(), s = store()
        let last = try await run(.copy, ops(s, oneFolder: false), group)
        XCTAssertTrue(last.failures.isEmpty)
        // From here on the two folders are one: what goes in `dest` is gone in `src`.
        do { _ = try await ops(s, oneFolder: true).undo(last.receipt); XCTFail("says so") } catch {
            XCTAssertEqual((error as? FileOpsError)?.failureReason, "it was not at the new place afterwards, so it was put back")
        }
        XCTAssertTrue(hasPhoto(src), "\(names(src))")
    }

    // MARK: Two folders

    /// The normal case: moved, nothing said, a copy for the retention time that is no part of the photo's history.
    func testAMoveBetweenTwoSharesKeepsACopyForAWhile() async throws {
        let group = try fresh(), s = store(), jpeg = src.appendingPathComponent("x.jpg")
        try await s.backup(jpeg, reason: .save)                         // the JPEG was edited before, the RAW never
        await s.noteWritten(jpeg)
        let own = await s.records(for: jpeg).map(\.id)
        let last = try await run(.move, ops(s, oneFolder: false), group)
        XCTAssertTrue(last.failures.isEmpty && hasPhoto(dest) && names(src).isEmpty)
        let moved = dest.appendingPathComponent("x.jpg"), raw = dest.appendingPathComponent("x.ORF")
        let history = await s.records(for: moved).map(\.id)
        XCTAssertEqual(history, own)
        let states = await s.states(for: [moved, raw])
        XCTAssertEqual(states[moved], .edited)
        XCTAssertEqual(states[raw], BackupState.none)
        let rawCanRevert = await s.availability(for: raw).canRevert
        XCTAssertFalse(rawCanRevert, "nothing to revert in a photo that was only moved")
        let held = await s.heldPhotos().count
        XCTAssertEqual(held, 0)
        var count = await copies(s)
        XCTAssertEqual(count, 3)
        advance(days: 1.1); await ops(s, oneFolder: false).settleSafetyCopies()
        count = await copies(s)
        XCTAssertEqual(count, 1, "only the photo's own original")
    }

    /// No copy can be made: moved, but the old files stay. Nothing is left in the store.
    func testWithoutACopyTheSourceStays() async throws {
        let full: @Sendable (URL, URL) throws -> Void = { from, to in
            if from.pathExtension == "ORF" { throw POSIXError(.ENOSPC) }
            try FileManager.default.copyItem(at: from, to: to)
        }
        let broken: @Sendable (URL, URL) throws -> Void = { from, to in
            if from.pathExtension == "ORF" { throw POSIXError(.EIO) }
            try FileManager.default.copyItem(at: from, to: to)
        }
        for (label, s, noRoom) in [("the disk is full", store(copier: full), true), ("the copy fails", store(copier: broken), false)] {
            let group = try fresh()
            let last = try await run(.move, ops(s, oneFolder: true), group)
            XCTAssertTrue(hasPhoto(src) && hasPhoto(dest), label)
            guard case .keptWithoutSafetyCopy(let kept, noRoom)? = last.failures.first?.error else { return XCTFail("\(label): \(last.failures)") }
            XCTAssertEqual(kept.count, 2, label)
            XCTAssertEqual(last.receipt.items.first?.keptSources.count, 2, label)
            XCTAssertEqual(last.receipt.items.first?.isKeptForLackOfRoom, noRoom, label)
            let count = await copies(s)
            XCTAssertEqual(count, 0, "\(label): no copy that nobody needs")
            let left = (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []).filter { !$0.hasDirectoryPath }
            XCTAssertEqual(left, [], label)
        }
    }

    /// Everywhere else nothing changes: no copy is made.
    func testNoCopyWhenOneSideIsADiskOfThisMac() async throws {
        let group = try fresh(), s = store()
        let last = try await run(.move, ops(s, oneFolder: false, network: false), group)
        XCTAssertTrue(last.failures.isEmpty && hasPhoto(dest))
        let count = await copies(s)
        XCTAssertEqual(count, 0)
    }

    // MARK: Long files

    /// A long video: the bar moves while its safety copy is made, other windows are not held up, and Cancel ends
    /// it before anything was moved.
    func testProgressAndCancelDuringTheSafetyCopy() async throws {
        for cancels in [false, true] {
            for url in [src, dest, root] { try? FileManager.default.removeItem(at: url) }
            _ = try tmp.dir("dest"); _ = try tmp.dir("src")
            let movie = src.appendingPathComponent("long.mov"), size = 48 << 20
            FileManager.default.createFile(atPath: movie.path, contents: Data(repeating: 7, count: size))
            let s = BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 })          // the real copy
            let stop = TransferStop(), steps = OSAllocatedUnfairLock(initialState: [Int64]()), busy = OSAllocatedUnfairLock(initialState: 0)
            let last = try await run(.move, ops(s, oneFolder: false), ImageGroup(primary: movie), stop: stop) { p in
                guard !p.isFinished, p.completed == 0, p.bytesDone > 0 else { return }
                steps.withLock { $0.append(p.bytesDone) }
                if FileWorkStatus.current != nil { busy.withLock { $0 += 1 } }
                if cancels { stop.stop() }
            }
            let seen = steps.withLock { $0 }
            XCTAssertEqual(seen, seen.sorted(), "only forward")
            XCTAssertLessThanOrEqual(seen.last ?? 0, Int64(size))
            XCTAssertGreaterThan(seen.count, cancels ? 0 : 4)
            // The steps are heard late, so the last ones can come when the move has its turn already.
            XCTAssertLessThan(busy.withLock { $0 }, seen.count, "the copy is made before the move has its turn")
            XCTAssertEqual(last.wasCancelled, cancels)
            XCTAssertEqual(names(src), cancels ? ["long.mov"] : [])
            XCTAssertEqual(names(dest), cancels ? [] : ["long.mov"], "no hidden file")
            let count = await copies(s)
            XCTAssertEqual(count, cancels ? 0 : 1)
        }
    }
}

//
//  ReplaceStarsTests.swift
//  ShrikeIOTests
//
//  Replace on a disk without a Trash: whatever step fails, every photo that is there afterwards has its
//  own stars and flag. The photos carry no camera data, so only size and date tell them apart.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class ReplaceStarsTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    private let oldStars = FileRecord(rating: 5, flagged: true), newStars = FileRecord(rating: 2, flagged: false)

    override func setUpWithError() throws { tmp = IOTempDir("ReplaceStars"); dest = try tmp.dir("dest") }
    override func tearDown() { setBackups(root, writable: true); tmp.cleanup(); super.tearDown() }

    private struct World {
        let metadata: MetadataStore, backups: BackupStore, old: URL, source: URL, attributes: Bool
        func stars(_ url: URL) async -> FileRecord { await metadata.records(for: [url])[url]! }
    }
    private var root: URL { tmp.url.appendingPathComponent("Backups") }
    private func world(_ attributes: Bool, source text: String = "the new photo, longer") async throws -> World {
        setBackups(root, writable: true)
        for name in ["dest", "src", "Backups"] { try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent(name)) }
        let w = World(metadata: try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/\(UUID().uuidString).sqlite"), writeFileAttributes: { attributes }),
                      backups: BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }),
                      old: try tmp.file("x.jpg", "the old photo", in: "dest"), source: try tmp.file("x.jpg", text, in: "src"), attributes: attributes)
        for (url, stars) in [(w.old, oldStars), (w.source, newStars)] {
            try await w.metadata.setRating(stars.rating, for: url)
            try await w.metadata.setFlag(stars.flagged, for: url)
        }
        await w.metadata.waitForProof()
        return w
    }
    private func ops(_ w: World, _ checkpoint: @escaping @Sendable (FileOps.TransferStep, URL) throws -> Void) -> FileOps {
        FileOps(metadata: w.metadata, backups: w.backups, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint)
    }
    private func run(_ kind: FileOpReceipt.Kind, _ ops: FileOps, _ w: World) async throws -> FileOpProgress {
        var last: FileOpProgress?
        let group = ImageGroup(primary: w.source)
        for try await p in kind == .copy ? ops.copy([group], to: dest, conflicts: .always(.replace)) : ops.move([group], to: dest, conflicts: .always(.replace)) { last = p }
        return try XCTUnwrap(last)
    }
    private func assertBefore(_ w: World, _ label: String, line: UInt = #line) async {
        XCTAssertEqual(readString(w.old), "the old photo", label, line: line)
        let old = await w.stars(w.old), new = await w.stars(w.source)
        XCTAssertEqual(old, oldStars, "\(label): the old photo", line: line)
        XCTAssertEqual(new, newStars, "\(label): the source", line: line)
        if w.attributes { XCTAssertEqual(FileAttributes.rating(at: w.old), 5, "\(label): on the file", line: line) }
    }
    /// Copy and Move, ratings stored with the file or not.
    private let ways: [(FileOpReceipt.Kind, Bool)] = [(.copy, false), (.copy, true), (.move, false), (.move, true)]

    func testAReplaceThatIsRefusedKeepsTheStars() async throws {
        for (kind, attributes) in ways {
            let w = try await world(attributes)
            let root = self.root
            let last = try await run(kind, ops(w) { at, _ in if at == .removeOld { setBackups(root, writable: false) } }, w)
            setBackups(root, writable: true)
            XCTAssertEqual(last.failures.count, 1)
            await assertBefore(w, "hold not written, \(kind) \(attributes)")
        }
    }

    func testAReplaceWhoseLandingFailsGivesTheStarsBack() async throws {
        for (kind, attributes) in ways {
            let w = try await world(attributes)
            let last = try await run(kind, ops(w) { at, _ in if at == .place { throw POSIXError(.EIO) } }, w)
            XCTAssertEqual(last.failures.count, 1)
            await assertBefore(w, "landing failed, \(kind) \(attributes)")
            // Nothing is remembered as "being replaced": the photo keeps its stars through a rename and back.
            let ops = FileOps(metadata: w.metadata, backups: w.backups, watchers: nil)
            let renamed = try await ops.rename(ImageGroup(primary: w.old), toStem: "y")
            _ = try await ops.rename(renamed, toStem: "x")
            await assertBefore(w, "renamed and back, \(kind) \(attributes)")
        }
    }

    func testAPutBackThatFailsAndALaterUndoGiveTheStarsBack() async throws {
        for (kind, attributes) in ways {
            let w = try await world(attributes)
            let broken = OSAllocatedUnfairLock(initialState: true)
            let o = ops(w) { at, _ in if at != .removeOld, broken.withLock({ $0 }) { throw POSIXError(.EIO) } }
            let last = try await run(kind, o, w)
            XCTAssertFalse(FileOps.exists(w.old))
            _ = await w.stars(w.old)                                             // the grid looks while it is gone
            broken.withLock { $0 = false }
            _ = try await o.undo(last.receipt)
            await assertBefore(w, "Undo after a failed put-back, \(kind) \(attributes)")
        }
    }

    func testAHeldPhotoThatIsPutBackLaterHasItsStars() async throws {
        for attributes in [false, true] {
            let w = try await world(attributes)
            _ = try await run(.copy, ops(w) { at, _ in if at != .removeOld { throw POSIXError(.EIO) } }, w)
            let held = await w.backups.heldPhotos()
            try await w.backups.restoreHeld(try XCTUnwrap(held.first).id)
            await assertBefore(w, "held, \(attributes)")
        }
    }

    /// Another app saves the old photo in the last moment. It is still the same photo with its stars.
    func testAnOldPhotoSavedInTheLastMomentKeepsItsStars() async throws {
        for (kind, attributes) in ways {
            let w = try await world(attributes), old = w.old
            let once = OSAllocatedUnfairLock(initialState: false)
            let s = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: {
                // The history is put aside after the stars were: the next date the store asks for.
                if once.withLock({ let a = $0; $0 = false; return a }) { try? Data("the old photo, edited by another app".utf8).write(to: old) }
                return Date()
            })
            let w2 = World(metadata: w.metadata, backups: s, old: w.old, source: w.source, attributes: attributes)
            let last = try await run(kind, ops(w2) { at, _ in if at == .removeOld { once.withLock { $0 = true } } }, w2)
            XCTAssertEqual(last.failures.count, 1)
            XCTAssertEqual(readString(old), "the old photo, edited by another app")
            let now = await w.stars(old)
            XCTAssertEqual(now, oldStars, "\(kind) \(attributes)")
        }
    }

    /// The same photo comes from the card again: same size, same date, other stars.
    func testUndoOfAReplaceByTheSamePhotoGivesTheOldStarsBack() async throws {
        for (kind, attributes) in ways {
            let w = try await world(attributes, source: "the old photo")
            let date = Date(timeIntervalSince1970: 1_700_000_000)
            for url in [w.old, w.source] { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path) }
            for (url, stars) in [(w.old, oldStars), (w.source, newStars)] { try await w.metadata.setRating(stars.rating, for: url) }
            await w.metadata.waitForProof()
            let o = ops(w) { _, _ in }
            let last = try await run(kind, o, w)
            let after = await w.stars(w.old)
            XCTAssertEqual(after, newStars, "\(kind) \(attributes): the new photo")
            _ = try await o.undo(last.receipt)
            await assertBefore(w, "Undo, \(kind) \(attributes)")
        }
    }

    /// The user rates the old photo while it is being replaced. Each field that was set wins, also when the
    /// Replace is refused or undone, and it never reaches the new photo.
    func testARatingSetDuringAReplaceIsNotLost() async throws {
        for (kind, attributes) in ways {
            for (stars, flag) in [(Int?(4), Bool?.none), (nil, false), (3, false)] {
                for refused in [true, false] {
                    let label = "\(kind) attributes \(attributes), set \(String(describing: stars)) \(String(describing: flag)), refused \(refused)"
                    let w = try await world(attributes), old = w.old, metadata = w.metadata
                    let o = ops(w) { at, _ in
                        guard at == .place else { return }
                        let done = DispatchSemaphore(value: 0)
                        Task.detached {
                            if let stars { try? await metadata.setRating(stars, for: old) }
                            if let flag { try? await metadata.setFlag(flag, for: old) }
                            done.signal()
                        }
                        done.wait()
                        if refused { throw POSIXError(.EIO) }
                    }
                    let last = try await run(kind, o, w)
                    XCTAssertEqual(last.failures.isEmpty, !refused, label)
                    if !refused {
                        let new = await w.stars(old)
                        XCTAssertEqual(new, newStars, "\(label): the new photo")
                        _ = try await o.undo(last.receipt)
                    }
                    let now = await w.stars(old)
                    XCTAssertEqual(now, FileRecord(rating: stars ?? 5, flagged: flag ?? true), "\(label): the old photo")
                    let left = await metadata.ratedMeanwhile
                    XCTAssertTrue(left.isEmpty, "\(label): nothing is remembered for later")
                }
            }
        }
    }

    /// With a Trash, and a rating while the new photo is arriving: the old photo has it, the new one does not, and
    /// nothing is remembered for later.
    func testARatingSetDuringAReplaceWithATrashIsNotLost() async throws {
        for (refused, attributes) in [(true, false), (true, true), (false, false), (false, true)] {
            let w = try await world(attributes), old = w.old, metadata = w.metadata
            let bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash-\(refused)-\(attributes)"))
            let o = FileOps(metadata: metadata, backups: w.backups, watchers: nil, trashItem: { try bin.trash($0) },
                            copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false },
                            removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: { at, _ in
                guard at == .place else { return }
                let done = DispatchSemaphore(value: 0)
                Task.detached { try? await metadata.setRating(1, for: old); done.signal() }
                done.wait()
                if refused { throw POSIXError(.EIO) }
            })
            let last = try await run(.copy, o, w)
            if !refused {
                let new = await w.stars(old)
                XCTAssertEqual(new, newStars, "the new photo")
                _ = try await o.undo(last.receipt)
            }
            let left = await metadata.ratedMeanwhile, busy = await metadata.replacing.union(await metadata.noting)
            XCTAssertTrue(left.isEmpty && busy.isEmpty, "refused \(refused)")
            let now = await w.stars(old)
            XCTAssertEqual(now, FileRecord(rating: 1, flagged: true), "refused \(refused), attributes \(attributes): the old photo is back with what the user set")
        }
    }

    /// A symbolic link that is replaced has its own stars, by its own path.
    func testAReplacedLinkHasItsStarsAfterUndo() async throws {
        let w = try await world(false)
        let real = try tmp.file("real.jpg", "a photo somewhere else", in: "other")
        try FileManager.default.removeItem(at: w.old)
        try FileManager.default.createSymbolicLink(at: w.old, withDestinationURL: real)
        try await w.metadata.setRating(4, for: w.old)
        let o = ops(w) { _, _ in }
        let last = try await run(.copy, o, w)
        let after = await w.stars(w.old)
        XCTAssertEqual(after, newStars)
        _ = try await o.undo(last.receipt)
        let undone = await w.stars(w.old)
        XCTAssertEqual(undone.rating, 4)
    }
}

private func setBackups(_ root: URL, writable: Bool) {
    for case let url as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() where url.hasDirectoryPath {
        try? FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: url.path)
    }
}

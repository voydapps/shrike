//
//  ShownNameTests.swift
//  ShrikeIOTests
//
//  A network disk that goes on showing a name for a while after Shrike deleted the file. Played here with a
//  file that Shrike must not touch (nothing can be put at such a name) and the answer "that is only a leftover".
//

import XCTest
import os
import ShrikeCore
@testable import ShrikeIO

final class ShownNameTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    private var store: BackupStore!
    private var old: URL { dest.appendingPathComponent("x.jpg") }
    private var source: URL { tmp.url.appendingPathComponent("src/x.jpg") }

    override func setUpWithError() throws {
        tmp = IOTempDir("ShownNames"); dest = try tmp.dir("dest")
        store = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 })
    }
    override func tearDown() {
        FileOps.leftoverForTesting.withLock { $0 = nil }
        FileOps.shownNameTurns = 70
        tmp.cleanup()
        super.tearDown()
    }

    private static func show(_ url: URL) { FileManager.default.createFile(atPath: url.path, contents: Data("shown".utf8)) }
    /// From now on the disk says that `url` is only a leftover, for as long as something is there.
    private func leftover(_ url: URL) { FileOps.leftoverForTesting.withLock { $0 = { $0 == url && readString($0) == "shown" } } }

    private func ops(sameDisk: Bool = false, remove: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
                     at checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) -> FileOps {
        FileOps(metadata: nil, backups: store, watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) },
                copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in sameDisk }, removeFile: remove, checkpoint: checkpoint)
    }
    private func run(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in stream { last = p }
        return try XCTUnwrap(last)
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    // MARK: What counts

    func testOnlyANameThatCannotBeOpenedOnANetworkDiskCounts() throws {
        let fm = FileManager.default
        let file = try tmp.file("file"), secret = try tmp.file("secret"), folder = try tmp.dir("folder")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
        let link = tmp.url.appendingPathComponent("link"), missing = tmp.url.appendingPathComponent("missing")
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        func open(_ path: String) -> Int32 { Darwin.open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK) }
        for url in [file, secret, folder, link, missing] {
            XCTAssertFalse(FileOps.isLeftover(url, onNetwork: { _ in true }, opening: open), url.lastPathComponent)
        }
        func gone(_: String) -> Int32 { errno = ENOENT; return -1 }
        XCTAssertTrue(FileOps.isLeftover(file, onNetwork: { _ in true }, opening: gone))
        XCTAssertFalse(FileOps.isLeftover(file, onNetwork: { _ in false }, opening: gone), "a disk of this Mac is believed")
        XCTAssertFalse(FileOps.isLeftover(missing, onNetwork: { _ in true }, opening: gone))
        XCTAssertFalse(FileOps.isLeftover(file, onNetwork: { _ in true }, opening: { _ in errno = EIO; return -1 }))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path)
    }

    // MARK: Replace

    func testAReplaceSaysWhatItIsAndTheOldPhotoComesBackLater() async throws {
        try tmp.file("x.jpg", "old", in: "dest"); try tmp.file("x.jpg", "new", in: "src")
        leftover(old)
        let last = try await run(ops(at: { step, url in if step == .place { Self.show(url) } }).copy([ImageGroup(primary: source)], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(last.failures.first?.error.errorDescription,
                       "The disk still shows the old name. In a minute you can put the old photo back with Kept Photos. The old “x.jpg” could not be put back. A copy is in Shrike's backups.")
        XCTAssertEqual(readString(old), "shown", "nothing was written over it")
        XCTAssertEqual(names(dest), ["x.jpg"])
        XCTAssertEqual(last.receipt.notPutBack.map(\.original), [old])

        let held = await store.heldPhotos().map(\.id)
        XCTAssertEqual(held.count, 1)
        do { _ = try await store.restoreHeld(held, ratings: nil); XCTFail("not as “x 2.jpg”") } catch {
            XCTAssertEqual(error.localizedDescription, "The disk still shows the old name. Try again in a minute.")
        }
        XCTAssertEqual(names(dest), ["x.jpg"])
        try FileManager.default.removeItem(at: old)                          // the half minute is over
        let back = try await store.restoreHeld(held, ratings: nil)
        XCTAssertEqual(Array(back.values), [old])
        XCTAssertEqual(readString(old), "old")
    }

    func testAnUndoOfAReplaceSaysWhatItIs() async throws {
        try tmp.file("x.jpg", "old", in: "dest"); try tmp.file("x.jpg", "new", in: "src")
        let o = ops(remove: { try FileManager.default.removeItem(at: $0); Self.show($0) })
        let last = try await run(o.copy([ImageGroup(primary: source)], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(readString(old), "new")
        leftover(old)
        do { _ = try await o.undo(last.receipt); XCTFail("must say so") } catch {
            XCTAssertEqual(error.localizedDescription, "The disk still shows the old name. In a minute you can put the old photo back with Kept Photos. The old “x.jpg” could not be put back. A copy is in Shrike's backups.")
        }
        let held = await store.heldPhotos()
        XCTAssertEqual(held.map(\.url), [old])
        XCTAssertEqual(readString(old), "shown")
    }

    /// A photo of somebody else at the name is one: today's answers.
    func testARealPhotoAtTheNameIsNeverALeftover() async throws {
        try tmp.file("x.jpg", "old", in: "dest"); try tmp.file("x.jpg", "new", in: "src")
        let last = try await run(ops(at: { step, url in if step == .place { Self.show(url) } }).copy([ImageGroup(primary: source)], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(last.failures.first?.error.errorDescription,
                       "A photo named “x.jpg” already exists. The old “x.jpg” could not be put back. A copy is in Shrike's backups.")
        let back = try await store.restoreHeld(await store.heldPhotos().map(\.id), ratings: nil)
        XCTAssertEqual(back.values.map(\.lastPathComponent), ["x 2.jpg"])
        XCTAssertEqual(readString(old), "shown")
    }

    // MARK: A new photo for a name that is only shown

    /// The photo at the name was deleted a moment ago. There is nothing to ask about, and nothing can be put there yet.
    func testANameThatIsOnlyShownIsNoPhotoToReplace() async throws {
        let said = "The disk still shows the old name. Try again in a minute."
        for isMove in [false, true] {
            for policy in [ConflictPolicy.always(.replace), .always(.skip), .ask { _ in XCTFail("no question"); return .init(.replace, applyToRemaining: false) }] {
                let photo = try tmp.file("x.jpg", "new", in: "src"), second = try tmp.file("y.jpg", "second", in: "src")
                Self.show(old)
                leftover(old)
                let groups = [photo, second].map { ImageGroup(primary: $0) }, o = ops()
                let last = try await run(isMove ? o.move(groups, to: dest, conflicts: policy) : o.copy(groups, to: dest, conflicts: policy))
                XCTAssertEqual(last.failures.map(\.error.errorDescription), [said])
                XCTAssertEqual(last.failures.map(\.group.primary), [photo])
                XCTAssertEqual(last.skipped.count, 0)
                XCTAssertEqual(readString(photo), "new", "the photo stays where it is")
                XCTAssertEqual(readString(old), "shown", "never taken for a free name")
                XCTAssertEqual(names(dest), ["x.jpg", "y.jpg"], "the others go on")
                let backups = await store.allRecords().count
                XCTAssertEqual(backups, 0)
                try FileManager.default.removeItem(at: dest)
                dest = try tmp.dir("dest")
            }
        }
    }

    /// One file of the old pair is there, the name of the other is only shown.
    func testAPairOfWhichOneNameIsOnlyShown() async throws {
        let photo = try tmp.file("x.jpg", "new", in: "src"), raw = try tmp.file("x.ORF", "raw", in: "src")
        try tmp.file("x.jpg", "old", in: "dest")
        let shown = dest.appendingPathComponent("x.ORF")
        Self.show(shown)
        leftover(shown)
        let group = try XCTUnwrap(ImageGrouping.group([photo, raw], options: .default).first)
        var last = try await run(ops().copy([group], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(last.failures.map(\.error.errorDescription), ["The disk still shows the old name. Try again in a minute."])
        XCTAssertEqual(readString(old), "old", "nothing was replaced")
        XCTAssertEqual(names(dest), ["x.ORF", "x.jpg"])
        last = try await run(ops().copy([group], to: dest, conflicts: .always(.skip)))
        XCTAssertEqual([last.failures.count, last.skipped.count], [0, 1], "there is a photo with the name")
        // Another name is free in any case.
        last = try await run(ops().copy([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(last.failures.count, 0)
        XCTAssertEqual(names(dest), ["x 2.ORF", "x 2.jpg", "x.ORF", "x.jpg"])
        XCTAssertEqual(readString(shown), "shown")
    }

    // MARK: Undo of a Move

    func testUndoOfAMoveWaitsForTheOldName() async throws {
        for sameDisk in [true, false] {
            try tmp.file("x.jpg", "photo", in: "src")
            let o = ops(sameDisk: sameDisk), source = self.source
            let last = try await run(o.move([ImageGroup(primary: source)], to: dest, conflicts: .always(.skip)))
            Self.show(source)
            let asked = OSAllocatedUnfairLock(initialState: 0), held = OSAllocatedUnfairLock(initialState: false)
            FileOps.leftoverForTesting.withLock { $0 = { url in
                guard url == source, FileOps.exists(url) else { return false }
                let turn = asked.withLock { $0 += 1; return $0 }
                guard turn <= 3 else { return false }                        // the photo itself, back at its place
                if FileWorkStatus.current != nil { held.withLock { $0 = true } }
                if turn == 3 { try? FileManager.default.removeItem(at: url) }
                return turn < 3
            } }
            _ = try await o.undo(last.receipt)
            XCTAssertGreaterThanOrEqual(asked.withLock { $0 }, 3)
            XCTAssertFalse(held.withLock { $0 }, "nobody else waits for it")
            XCTAssertEqual(names(source.deletingLastPathComponent()), ["x.jpg"], "not “x 2.jpg”")
            XCTAssertEqual(readString(source), "photo")
            XCTAssertEqual(names(dest), [])
        }
    }

    /// The limit, and a cancel: nothing is changed.
    func testUndoOfAMoveGivesUpWithoutChangingAnything() async throws {
        for isCancelled in [false, true] {
            try tmp.file("x.jpg", "photo", in: "src")
            let o = ops(), source = self.source
            let last = try await run(o.move([ImageGroup(primary: source)], to: dest, conflicts: .always(.skip)))
            Self.show(source)
            leftover(source)
            FileOps.shownNameTurns = isCancelled ? 1200 : 0
            let undo = Task { try await o.undo(last.receipt) }
            if isCancelled { undo.cancel() }
            do { _ = try await undo.value; XCTFail("must say so") } catch {
                XCTAssertEqual(error.localizedDescription, "The disk still shows the old name, so “x.jpg” was not moved back. In a minute you can move it back yourself.")
            }
            XCTAssertEqual(readString(source), "shown")
            XCTAssertEqual(names(source.deletingLastPathComponent()), ["x.jpg"])
            XCTAssertEqual(names(dest), ["x.jpg"])
            for url in [source, old] { try FileManager.default.removeItem(at: url) }
            FileOps.leftoverForTesting.withLock { $0 = nil }
        }
    }

    /// One time limit for the whole Undo, however many names stay shown. A photo whose name is free goes back.
    func testTheLimitIsForTheWholeUndo() async throws {
        let sources = try (0..<4).map { try tmp.file("p\($0).jpg", "photo \($0)", in: "src") }
        let o = ops(), last = try await run(o.move(sources.map { ImageGroup(primary: $0) }, to: dest, conflicts: .always(.skip)))
        for url in sources where url != sources[1] { Self.show(url) }
        let asked = OSAllocatedUnfairLock(initialState: [URL: Int]())
        FileOps.leftoverForTesting.withLock { $0 = { url in
            guard readString(url) == "shown" else { return false }
            asked.withLock { $0[url, default: 0] += 1 }
            return true
        } }
        FileOps.shownNameTurns = 2
        do { _ = try await o.undo(last.receipt); XCTFail("must say so") } catch {}
        XCTAssertEqual(sources.map { asked.withLock { $0 }[$0] }, [1, nil, 1, 3], "the first one took the time")
        XCTAssertEqual(readString(sources[1]), "photo 1")
        XCTAssertEqual(names(dest), ["p0.jpg", "p2.jpg", "p3.jpg"])
    }

    func testUndoOfAMoveStillGivesWayToARealPhoto() async throws {
        try tmp.file("x.jpg", "photo", in: "src")
        let o = ops(), last = try await run(o.move([ImageGroup(primary: source)], to: dest, conflicts: .always(.skip)))
        Self.show(source)
        _ = try await o.undo(last.receipt)
        XCTAssertEqual(names(source.deletingLastPathComponent()), ["x 2.jpg", "x.jpg"])
        XCTAssertEqual(readString(source), "shown")
    }
}

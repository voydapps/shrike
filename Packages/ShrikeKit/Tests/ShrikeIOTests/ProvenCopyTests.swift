//
//  ProvenCopyTests.swift
//  ShrikeIOTests
//
//  Shrike deletes a file because another copy of it exists: the source of a move, a new copy that is taken back, a
//  copy at Undo. A network disk can go on showing the name of a file that is gone, so a name is no proof: the other
//  copy has to be read. Played here with a file that stays as a stand-in and the answer "only a leftover".
//

import XCTest
import os
import ShrikeCore
@testable import ShrikeIO

final class ProvenCopyTests: XCTestCase {

    private var tmp: IOTempDir!
    private var store: BackupStore!
    /// Deleted for the disk, and still shown.
    private let ghosts = OSAllocatedUnfairLock(initialState: Set<URL>())
    private var src: URL { tmp.url.appendingPathComponent("src") }
    private var dest: URL { tmp.url.appendingPathComponent("dest") }

    override func setUpWithError() throws { tmp = IOTempDir("Proven"); try fresh() }
    override func tearDown() {
        FileOps.leftoverForTesting.withLock { $0 = nil }
        FileOps.shownNameTurns = 70
        tmp.cleanup()
        super.tearDown()
    }

    private func fresh() throws {
        for name in ["src", "dest", "Backups"] { try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent(name)) }
        for name in ["src", "dest"] { _ = try tmp.dir(name) }
        store = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 })
        ghosts.withLock { $0 = [] }
        FileOps.leftoverForTesting.withLock { [ghosts] in $0 = { url in ghosts.withLock { $0.contains(url) } && FileOps.exists(url) } }
        FileOps.shownNameTurns = 0
    }
    private static let noTrash: @Sendable (URL) throws -> URL = { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
    private func ops(trash: @escaping @Sendable (URL) throws -> URL = noTrash,
                     remove: @escaping @Sendable (URL) throws -> Void = { try FileManager.default.removeItem(at: $0) },
                     network: Bool = false, metadata: MetadataStore? = nil,
                     at checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) -> FileOps {
        FileOps(metadata: metadata, backups: store, watchers: nil,
                trashItem: trash,
                copyFile: { [ghosts] from, to in
                    if ghosts.withLock({ $0.contains(from) }) { throw POSIXError(.ENOENT) }
                    try FileManager.default.copyItem(at: from, to: to)
                },
                sameVolume: { _, _ in false }, removeFile: remove, checkpoint: checkpoint, isOnNetwork: { _ in network }, arrivalDelay: .milliseconds(1))
    }
    /// The disk deleted it: opening it fails, and the name, the size and the date are still shown.
    private static func vanish(_ url: URL, _ ghosts: OSAllocatedUnfairLock<Set<URL>>) {
        chmod(url.path, 0)
        ghosts.withLock { _ = $0.insert(url) }
    }
    private func group(_ names: [String]) throws -> ImageGroup {
        try XCTUnwrap(ImageGrouping.group(try names.map { try tmp.file($0, "new \($0)", in: "src") }, options: .default).first)
    }
    private func run(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in stream { last = p }
        return try XCTUnwrap(last)
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    /// Files that can really be read.
    private func real(_ folder: URL) -> [String] { names(folder).filter { name in !ghosts.withLock { $0.contains(folder.appendingPathComponent(name)) } } }
    private func undo(_ ops: FileOps, _ receipt: FileOpReceipt) async -> String? {
        do { _ = try await ops.undo(receipt); return nil } catch { return error.localizedDescription }
    }

    // MARK: What proves a file

    func testOnlyAReadProvesAFile() throws {
        let fm = FileManager.default, file = try tmp.file("file"), empty = try tmp.file("empty", ""), secret = try tmp.file("secret")
        let link = tmp.url.appendingPathComponent("link"), missing = tmp.url.appendingPathComponent("missing")
        try fm.setAttributes([.posixPermissions: 0], ofItemAtPath: secret.path)
        try fm.createSymbolicLink(atPath: link.path, withDestinationPath: "nowhere")
        for url in [file, empty, link] { XCTAssertTrue(FileOps.isProven(url), url.lastPathComponent) }
        for url in [secret, missing] { XCTAssertFalse(FileOps.isProven(url), url.lastPathComponent) }
        ghosts.withLock { $0 = [file] }
        XCTAssertFalse(FileOps.isProven(file))
        XCTAssertEqual([file, secret, missing].map(FileOps.isAway), [true, false, true])
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: secret.path)
    }

    // MARK: Move

    /// The JPEG's source is deleted (and still shown, or not), the RAW's can't be: nothing is lost, and what is told is true.
    func testARollbackNeverDeletesTheOnlyCopy() async throws {
        for shown in [true, false] {
            try fresh()
            let photo = try group(["x.jpg", "x.ORF"]), jpeg = src.appendingPathComponent("x.jpg")
            let o = ops(remove: { [ghosts] url in
                guard url == jpeg else { throw POSIXError(.EIO) }
                if shown { Self.vanish(url, ghosts) } else { try FileManager.default.removeItem(at: url) }
            })
            let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
            XCTAssertEqual(last.failures.count, 1)
            if shown {
                XCTAssertEqual(real(dest), ["x.ORF", "x.jpg"], "the JPEG is only here")
                XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "new x.jpg")
                XCTAssertEqual(last.failures.first?.error.localizedDescription,
                               "The disk could not read or write the file. “x.jpg” could not be moved back. It is now in “dest”. “x.ORF” is now in both folders.")
            } else {
                XCTAssertEqual(real(src), ["x.ORF", "x.jpg"], "all of it is back")
                XCTAssertEqual(names(dest), [], "and nothing is left here")
            }
        }
    }

    /// The delete worked, and the disk reports an error and still shows the name.
    func testADeleteThatWorkedAndReportsAnErrorIsAMove() async throws {
        let photo = try group(["x.jpg"])
        let o = ops(remove: { [ghosts] url in Self.vanish(url, ghosts); throw POSIXError(.EIO) })
        let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "new x.jpg")
        XCTAssertEqual(last.failures, [])
        XCTAssertEqual(last.receipt.items.first?.keptSources, [])
    }

    /// The source is there for `lstat` and can't be read: no clear answer, so both stay.
    func testAnUnclearSourceKeepsBoth() async throws {
        let photo = try group(["x.jpg"])
        let o = ops(remove: { url in chmod(url.path, 0); throw POSIXError(.EIO) })
        let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(names(dest), ["x.jpg"])
        XCTAssertEqual(names(src), ["x.jpg"])
        XCTAssertEqual(last.failures.count, 1)
    }

    /// The new copy can't be read any more right before the source would go.
    func testTheSourceStaysWhenTheNewCopyIsNotProven() async throws {
        let photo = try group(["x.jpg"]), new = dest.appendingPathComponent("x.jpg")
        let o = ops(at: { [ghosts] step, _ in if step == .removeSource { Self.vanish(new, ghosts) } })
        _ = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(real(src), ["x.jpg"])
    }

    // MARK: The old photo of a Replace

    /// Its delete worked and reported an error: the only copy is in the backups, and stays there until it is back.
    func testAnOldPhotoThatIsGoneIsHeld() async throws {
        let photo = try group(["x.jpg"]), old = try tmp.file("x.jpg", "old", in: "dest"), dest = self.dest
        defer { chmod(dest.path, 0o755) }
        let o = ops(trash: { [ghosts] url in               // the last step before the delete, which then fails
            Self.vanish(url, ghosts)
            chmod(dest.path, 0o555)
            throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
        })
        let last = try await run(o.copy([photo], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(last.receipt.notPutBack.map(\.original), [old])
        let again = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 })
        let held = await again.heldPhotos()
        XCTAssertEqual(held.map(\.url), [old], "also after a new launch")
    }

    // MARK: Undo of a Move

    /// The moved photo is gone and its name is still shown: that is not "the Move stands". The old photo is held, and
    /// comes back by itself when the name is free.
    func testUndoOfAMoveWhosePhotoIsGone() async throws {
        for files in [["x.jpg"], ["x.jpg", "x.ORF"]] {
            for shown in [true, false] {
                try fresh()
                let photo = try group(files), o = ops()
                for name in files { try tmp.file(name, "old \(name)", in: "dest") }
                let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
                XCTAssertEqual(last.failures, [])
                for name in files {
                    let url = dest.appendingPathComponent(name)
                    if shown { Self.vanish(url, ghosts) } else { try FileManager.default.removeItem(at: url) }
                }
                let said = await undo(o, last.receipt), held = await store.heldPhotos().map(\.name).sorted()
                if shown {
                    XCTAssertEqual(held, files.sorted(), "\(files)")
                    XCTAssertEqual(said, "The disk still shows the old name. In a minute you can put the old photo back with Kept Photos. " + (files.count == 1
                        ? "The old “x.jpg” could not be put back. A copy is in Shrike's backups."
                        : "The old files “x.ORF” and “x.jpg” could not be put back. Copies are in Shrike's backups."))
                } else {
                    XCTAssertEqual(held, [])
                    XCTAssertEqual(names(dest).map { readString(dest.appendingPathComponent($0)) }, files.sorted().map { "old \($0)" })
                    XCTAssertEqual(said, "“x.jpg” no longer exists.")
                }
            }
        }
    }

    /// Of a pair one file is gone: the other one goes back, and Undo says what is missing.
    func testUndoOfAMoveWithOneFileGone() async throws {
        let photo = try group(["x.jpg", "x.ORF"]), o = ops()
        let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
        Self.vanish(dest.appendingPathComponent("x.jpg"), ghosts)
        let said = await undo(o, last.receipt)
        XCTAssertEqual(said, "“x.jpg” no longer exists.")
        XCTAssertEqual(names(src), ["x.ORF"])
    }

    // MARK: Undo of a Copy, no Trash

    /// The original is gone and still shown, or can't be read: the copy stays, and Undo says why.
    func testUndoOfACopyNeedsTheOriginal() async throws {
        for (shown, text) in [(true, "The original is gone, so the copy was left in place."), (false, "The original can't be read, so the copy was left in place.")] {
            try fresh()
            let photo = try group(["x.jpg"]), o = ops()
            let last = try await run(o.copy([photo], to: dest, conflicts: .always(.replace)))
            if shown { Self.vanish(photo.primary, ghosts) } else { chmod(photo.primary.path, 0) }
            let said = await undo(o, last.receipt)
            XCTAssertEqual(said, text)
            XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "new x.jpg")
        }
    }

    /// The copy is gone already, or its delete worked and reports an error: nothing went wrong.
    func testUndoOfACopyThatIsGoneAlready() async throws {
        for before in [true, false] {
            try fresh()
            let photo = try group(["x.jpg"]), new = dest.appendingPathComponent("x.jpg")
            let o = ops(remove: { [ghosts] url in Self.vanish(url, ghosts); throw POSIXError(.EIO) })
            let last = try await run(o.copy([photo], to: dest, conflicts: .always(.replace)))
            if before { Self.vanish(new, ghosts) }
            let said = await undo(o, last.receipt)
            XCTAssertNil(said)
            XCTAssertEqual(real(dest), [])
        }
    }

    // MARK: Kept Photos

    /// "Keep the new one" counts only when the new one is really there: the held photo would be the only one.
    func testKeepTheNewOneNeedsTheNewOne() async throws {
        let photo = try group(["x.jpg"]), old = try tmp.file("x.jpg", "old", in: "dest")
        let o = ops(at: { step, url in if step == .place { try Data("somebody".utf8).write(to: url) } })
        _ = try await run(o.copy([photo], to: dest, conflicts: .always(.replace)))
        let ids = await store.heldPhotos().map(\.id)
        XCTAssertEqual(ids.count, 1)
        Self.vanish(old, ghosts)
        var isReleased = await store.releaseHeldIfReplaced(ids)
        XCTAssertFalse(isReleased)
        ghosts.withLock { $0 = [] }
        chmod(old.path, 0o644)
        isReleased = await store.releaseHeldIfReplaced(ids)
        XCTAssertTrue(isReleased)
    }

    // MARK: A folder that can't be read

    /// `lstat` fails and the photo is there: that is no "gone". A Move, or its Undo, that could not delete says so,
    /// and nothing is lost, whichever folder closes at whichever delete.
    func testAFolderThatClosesDuringTheDeletes() async throws {
        for isUndo in [false, true] {
            for (closesSource, at) in [(true, 1), (true, 2), (false, 1)] {
                try fresh()
                let label = "undo \(isUndo), \(closesSource ? "source" : "goal") closes at delete \(at)", src = self.src, dest = self.dest
                defer { for folder in [src, dest] { chmod(folder.path, 0o755) } }
                let photo = try group(["x.jpg", "x.ORF"]), count = OSAllocatedUnfairLock(initialState: 0), isOn = OSAllocatedUnfairLock(initialState: !isUndo)
                let (from, to) = isUndo ? (dest, src) : (src, dest)
                let o = ops(remove: { url in
                    if isOn.withLock({ $0 }), count.withLock({ $0 += 1; return $0 }) == at { chmod((closesSource ? from : to).path, 0) }
                    try FileManager.default.removeItem(at: url)
                })
                let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
                var said = last.failures.first?.error.localizedDescription
                if isUndo {
                    XCTAssertEqual(last.failures, [])
                    isOn.withLock { $0 = true }
                    said = await undo(o, last.receipt)
                }
                for folder in [src, dest] { chmod(folder.path, 0o755) }
                for name in ["x.jpg", "x.ORF"] {
                    XCTAssertTrue((names(src) + names(dest)).contains(name), "\(label): \(name) is lost")
                    for folder in [src, dest] where names(folder).contains(name) { XCTAssertEqual(readString(folder.appendingPathComponent(name)), "new \(name)", label) }
                }
                XCTAssertEqual(said == nil, names(from).isEmpty, "\(label): left at the old place \(names(from)), told \(said ?? "nothing")")
            }
        }
    }

    /// Undo of a copy whose folder can't be read: it is still there, so Undo must not say that all is well.
    func testUndoOfACopyInAFolderThatCannotBeRead() async throws {
        let photo = try group(["x.jpg"]), o = ops(), dest = self.dest
        let last = try await run(o.copy([photo], to: dest, conflicts: .always(.replace)))
        chmod(dest.path, 0)
        let said = await undo(o, last.receipt)
        chmod(dest.path, 0o755)
        XCTAssertEqual(said, "It can't be read, so it was left in place.")
        XCTAssertEqual(names(dest), ["x.jpg"])
    }

    /// The source of a Move on one disk can't be looked at any more: the old photo is not taken away for it.
    func testAnUnreadableSourceStopsAReplaceBeforeTheOldPhotoGoes() async throws {
        let photo = try group(["x.jpg"]), old = try tmp.file("x.jpg", "old", in: "dest"), src = self.src
        defer { chmod(src.path, 0o755) }
        let backups = BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }, now: { Date() }, copier: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            chmod(src.path, 0)                                              // during the backup of the old photo
        })
        let removed = OSAllocatedUnfairLock(initialState: false)
        let o = FileOps(metadata: nil, backups: backups, watchers: nil, trashItem: Self.noTrash,
                        copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in true },
                        removeFile: { try FileManager.default.removeItem(at: $0) },
                        checkpoint: { step, _ in if step == .removeOld { removed.withLock { $0 = true } } })
        let last = try await run(o.move([photo], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertFalse(removed.withLock { $0 }, "it was about to go")
        XCTAssertEqual(readString(old), "old")
    }

    /// Not "no longer exists": the photo is there.
    func testDeleteTrashAndRenameSayThatTheFolderCannotBeRead() async throws {
        let photo = try group(["x.jpg"]), o = ops(), seen = PhotoStamp(of: photo), src = self.src
        chmod(src.path, 0)
        defer { chmod(src.path, 0o755) }
        let actions: [(String, () async throws -> Void)] = [
            ("delete", { try await o.deleteImmediately(photo, asSeen: seen) }),
            ("trash", { _ = try await o.trash([photo]) }),
            ("rename", { _ = try await o.rename(photo, toStem: "y") }),
        ]
        for (what, action) in actions {
            do { try await action(); XCTFail(what) } catch {
                XCTAssertEqual(error.localizedDescription, "The folder “src” can't be read, so nothing was changed.", what)
            }
        }
        chmod(src.path, 0o755)
        XCTAssertEqual(readString(photo.primary), "new x.jpg")
        try FileManager.default.removeItem(at: photo.primary)
        for (what, action) in actions {
            do { try await action(); XCTFail(what) } catch { XCTAssertEqual(error.localizedDescription, "“x.jpg” no longer exists.", what) }
        }
    }
}

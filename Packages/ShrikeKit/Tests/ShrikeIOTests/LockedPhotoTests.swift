//
//  LockedPhotoTests.swift
//  ShrikeIOTests
//
//  "Locked" in the Finder's Get Info, which is also what the protect button of many cameras sets on the card. The
//  lock is part of the file, so every copy has it too, and a locked file can be neither renamed nor deleted.
//  Shrike never takes it off a file of the user.
//

import XCTest
import ShrikeCore
@testable import ShrikeIO

final class LockedPhotoTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    private var src: URL { tmp.url.appendingPathComponent("src") }

    override func setUpWithError() throws { tmp = IOTempDir("Locked"); dest = try tmp.dir("dest") }
    override func tearDown() {
        for case let url as URL in FileManager.default.enumerator(at: tmp.url, includingPropertiesForKeys: nil) ?? .init() { lock(url, false) }
        tmp.cleanup()
        super.tearDown()
    }

    private func lock(_ url: URL, _ on: Bool = true) { XCTAssertEqual(lchflags(url.path, on ? UInt32(UF_IMMUTABLE) : 0), 0) }
    private func isLocked(_ url: URL) -> Bool { var st = stat(); return lstat(url.path, &st) == 0 && st.st_flags & UInt32(UF_IMMUTABLE) != 0 }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func store() -> BackupStore { BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }) }

    /// `trash`: a pretended one; it can't take a locked file either.
    private func ops(trash: Bool = false, backups: BackupStore? = nil, metadata: MetadataStore? = nil, sameDisk: Bool = false,
                     copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
                     checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) throws -> FileOps {
        let bin = try tmp.dir("bin")
        return FileOps(metadata: metadata, backups: backups ?? store(), watchers: nil, trashItem: { url in
            guard trash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
            let place = bin.appendingPathComponent(url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: place)
            return place
        }, copyFile: copy, sameVolume: { _, _ in sameDisk }, removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint)
    }
    private func photo(locked: [String] = ["x.jpg"], _ all: [String] = ["x.jpg"]) throws -> ImageGroup {
        let urls = try all.map { try tmp.file($0, "new \($0)", in: "src") }
        for url in urls where locked.contains(url.lastPathComponent) { lock(url) }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }
    private func run(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in stream { last = p }
        return try XCTUnwrap(last)
    }

    // MARK: Copy

    func testALockedPhotoIsCopiedWithItsLock() async throws {
        let metadata = try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/m.sqlite"), writeFileAttributes: { true })
        for locked in [["x.jpg"], ["x.ORF"], ["x.jpg", "x.ORF"]] {
            let group = try photo(locked: locked, ["x.jpg", "x.ORF"])
            try await metadata.setRating(4, for: group.allURLs)
            let last = try await run(ops(metadata: metadata).copy([group], to: dest, conflicts: .always(.skip)))
            XCTAssertEqual(last.failures.map { "\($0.error)" }, [], "\(locked)")
            XCTAssertEqual(names(dest), ["x.ORF", "x.jpg"], "no hidden file")
            for name in ["x.jpg", "x.ORF"] {
                XCTAssertEqual(isLocked(dest.appendingPathComponent(name)), locked.contains(name), "\(locked): \(name)")
                XCTAssertEqual(FileAttributes.rating(at: dest.appendingPathComponent(name)), 4, "\(locked): the stars are on the copy, too")
                XCTAssertEqual(isLocked(src.appendingPathComponent(name)), locked.contains(name), "the user's own file")
            }
            for folder in [src, dest!] {
                for name in names(folder) {
                    lock(folder.appendingPathComponent(name), false)
                    try FileManager.default.removeItem(at: folder.appendingPathComponent(name))
                }
            }
        }
    }

    /// The copy Shrike made goes, with a Trash and without one. The photo stays, and stays locked.
    func testUndoOfTheCopyTakesTheCopyAway() async throws {
        for trash in [true, false] {
            let o = try ops(trash: trash), group = try photo()
            let last = try await run(o.copy([group], to: dest, conflicts: .always(.skip)))
            _ = try await o.undo(last.receipt)
            XCTAssertEqual(names(dest), [], "trash \(trash)")
            XCTAssertTrue(isLocked(src.appendingPathComponent("x.jpg")))
            lock(src.appendingPathComponent("x.jpg"), false)
        }
    }

    /// A lock that did not come along with the copy is the user's.
    func testUndoLeavesACopyTheUserLocked() async throws {
        let o = try ops(), group = try photo(locked: [])
        let last = try await run(o.copy([group], to: dest, conflicts: .always(.skip)))
        lock(dest.appendingPathComponent("x.jpg"))
        do { _ = try await o.undo(last.receipt); XCTFail("must say so") } catch {
            XCTAssertEqual(error.localizedDescription, "“x.jpg” is locked. Unlock it in the Finder first (File > Get Info).")
        }
        XCTAssertEqual(names(dest), ["x.jpg"])
        XCTAssertTrue(isLocked(dest.appendingPathComponent("x.jpg")))
    }

    /// Locked by the user after the copy was made, both of them: the copy came without a lock, so the lock is his.
    func testUndoLeavesACopyWhenTheUserLockedBoth() async throws {
        let o = try ops(), group = try photo(locked: [])
        let last = try await run(o.copy([group], to: dest, conflicts: .always(.skip)))
        for url in [src, dest!].map({ $0.appendingPathComponent("x.jpg") }) { lock(url) }
        do { _ = try await o.undo(last.receipt); XCTFail("must say so") } catch {
            XCTAssertEqual(error.localizedDescription, "“x.jpg” is locked. Unlock it in the Finder first (File > Get Info).")
        }
        XCTAssertEqual(names(dest), ["x.jpg"])
        XCTAssertTrue(isLocked(dest.appendingPathComponent("x.jpg")))
    }

    /// The other way round: the copy came with the lock, and the original has been unlocked since.
    func testUndoTakesALockedCopyAwayWhenTheOriginalIsOpenNow() async throws {
        let o = try ops(), group = try photo()
        let last = try await run(o.copy([group], to: dest, conflicts: .always(.skip)))
        lock(src.appendingPathComponent("x.jpg"), false)
        _ = try await o.undo(last.receipt)
        XCTAssertEqual(names(dest), [])
    }

    func testNoHiddenFileStaysAfterAnyFailure() async throws {
        struct Boom: Error {}
        let group = try photo(locked: ["x.jpg", "x.ORF"], ["x.jpg", "x.ORF"])
        let late = try ops(copy: { from, to in try FileManager.default.copyItem(at: from, to: to); throw Boom() })
        let second = try ops(checkpoint: { step, url in if step == .place, url.pathExtension == "ORF" { throw Boom() } })
        for (o, label) in [(late, "the copy says it failed"), (second, "the second file can't be placed")] {
            let last = try await run(o.copy([group], to: dest, conflicts: .always(.skip)))
            XCTAssertEqual(last.failures.count, 1, label)
            XCTAssertEqual(names(dest), [], label)
            XCTAssertTrue(names(src).allSatisfy { isLocked(src.appendingPathComponent($0)) }, label)
        }
    }

    // MARK: Move

    /// Said before anything is copied, whichever file of the photo it is, on one disk and between two.
    func testAMoveOfALockedPhotoChangesNothing() async throws {
        for sameDisk in [true, false] {
            let group = try photo(locked: ["x.ORF"], ["x.jpg", "x.ORF"])
            try tmp.file("x.jpg", "old", in: "dest")
            let o = try ops(sameDisk: sameDisk, copy: { _, _ in XCTFail("nothing is copied") })
            let last = try await run(o.move([group], to: dest, conflicts: .always(.replace)))
            XCTAssertEqual(last.failures.first?.error.errorDescription,
                           "“x.ORF” is locked. Unlock it in the Finder first (File > Get Info).")
            XCTAssertEqual(names(src), ["x.ORF", "x.jpg"])
            XCTAssertEqual(names(dest), ["x.jpg"])
            XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "old")
            XCTAssertTrue(isLocked(src.appendingPathComponent("x.ORF")))
            XCTAssertEqual(names(tmp.url.appendingPathComponent("Backups")), [])
            lock(src.appendingPathComponent("x.ORF"), false)
        }
    }

    // MARK: Trash

    /// The Trash refuses it: say why. (Where the system can move a locked file to the Trash, it just goes.)
    func testTheTrashSaysThatThePhotoIsLocked() async throws {
        let group = try photo(locked: ["x.ORF"], ["x.jpg", "x.ORF"])
        do { _ = try await ops(trash: true).trash([group]); XCTFail("must say so") } catch {
            XCTAssertEqual(error.localizedDescription, "“x.ORF” is locked. Unlock it in the Finder first (File > Get Info).")
        }
        XCTAssertEqual(names(src), ["x.ORF", "x.jpg"])
        XCTAssertTrue(isLocked(src.appendingPathComponent("x.ORF")))
    }

    // MARK: Replace, backups

    func testALockedOldPhotoIsNotReplaced() async throws {
        let group = try photo(locked: []), old = try tmp.file("x.jpg", "old", in: "dest")
        lock(old)
        for trash in [true, false] {
            let last = try await run(ops(trash: trash).copy([group], to: dest, conflicts: .always(.replace)))
            XCTAssertEqual(last.failures.first?.error.errorDescription,
                           "“x.jpg” is locked. Unlock it in the Finder first (File > Get Info).")
            XCTAssertEqual(readString(old), "old")
            XCTAssertTrue(isLocked(old))
            XCTAssertEqual(names(dest), ["x.jpg"])
            XCTAssertEqual(names(tmp.url.appendingPathComponent("Backups")), [], "and no copy of it is kept")
        }
    }

    /// The copy in the backups is Shrike's own: without the lock it can be cleaned up, and put back.
    func testTheBackupOfALockedPhotoIsNotLocked() async throws {
        let url = try tmp.file("a.jpg", "original", in: "src"), s = store()
        lock(url)
        let record = try await s.backup(url, reason: .save)
        XCTAssertFalse(isLocked(record.backupURL))
        XCTAssertTrue(isLocked(url))
        let ready = try await s.prepareBackup(url)
        s.discard(ready)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready.copy.path))
        lock(url, false)
        // As an older version left it.
        lock(record.backupURL)
        try Data("edited".utf8).write(to: url)
        await s.noteWritten(url)
        _ = try await s.revertToOriginal(url)
        XCTAssertEqual(readString(url), "original")
        XCTAssertEqual(names(src), ["a.jpg"])
        XCTAssertFalse(isLocked(url))
        _ = await s.deleteAll()
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.backupPath))
    }

    // MARK: Leftovers of older versions

    /// The marker alone is no proof that a file is Shrike's, and the lock of a visible file is never touched.
    func testTheSweeperKnowsItsFilesByTheirID() throws {
        let folder = try tmp.dir("cam"), id = UUID().uuidString
        let users = ["my.shrikeedit.x.tmp", ".my.shrikeedit.x.tmp", ".a.shriketransfer.\(id).jpg", ".a.shrikeedit.\(id).jpg", "a.shriketransfer.\(id)", "old.shrikeedit.\(id).jpg.tmp"]
        let own = [".shrikeedit.\(id).jpg.tmp", ".a.shrikeedit.\(id).jpg.tmp", ".shrikerotate.\(id)", ".a.shrikerestore.\(id)"]
        for name in users + own { let url = folder.appendingPathComponent(name); try Data([1]).write(to: url); lock(url) }
        TemporaryFileSweeper.sweep(in: folder, now: Date().addingTimeInterval(7200))
        XCTAssertEqual(names(folder), users.sorted())
        XCTAssertTrue(users.allSatisfy { isLocked(folder.appendingPathComponent($0)) })
        for name in users { lock(folder.appendingPathComponent(name), false) }
        XCTAssertEqual(users.filter(TemporaryFileSweeper.isOwn), ["old.shrikeedit.\(id).jpg.tmp"], "an older version made visible ones; not locked, it goes")
    }

    func testTheSweeperRemovesItsOwnLockedLeftoversOnly() throws {
        let folder = try tmp.dir("cam")
        let own = folder.appendingPathComponent(".x.jpg.shriketransfer.\(UUID().uuidString)"), others = [".x.jpg", "x.jpg", ".other.\(UUID().uuidString)"]
        for url in [own] + others.map(folder.appendingPathComponent) { try Data([1]).write(to: url); lock(url) }
        TemporaryFileSweeper.sweep(in: folder, now: Date().addingTimeInterval(7200))
        XCTAssertEqual(names(folder), others.sorted())
        XCTAssertTrue(others.allSatisfy { isLocked(folder.appendingPathComponent($0)) })
    }
}

//
//  ShareDriftTests.swift
//  ShrikeIOTests
//
//  Some network disks change a file's date after it was renamed, round it, or give the file another number.
//  Nothing in the photo changed then, so Move, Replace and Undo must work. Every case runs a second time with
//  one byte really changed in the middle and the same size: then nothing may be deleted.
//

import XCTest
import os
import ShrikeCore
@testable import ShrikeIO

final class ShareDriftTests: XCTestCase {

    private enum Drift: CaseIterable { case roundedDate, dateOfNow, newNumber }

    private var tmp: IOTempDir!
    private var dest: URL!
    private var src: URL { tmp.url.appendingPathComponent("src") }

    override func setUpWithError() throws { tmp = IOTempDir("ShareDrift"); dest = try tmp.dir("dest") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    /// What the server does to a file; `changed`: and somebody really changes it, size kept.
    private static func apply(_ drift: Drift, to url: URL, changed: Bool) {
        let fm = FileManager.default
        guard var data = try? Data(contentsOf: url), let date = (try? fm.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date else { return }
        if changed { data[data.count / 2] ^= 1 }
        switch drift {
        case .newNumber:
            let copy = url.deletingLastPathComponent().appendingPathComponent(".new-\(UUID().uuidString)")
            var st = stat()
            guard lstat(url.path, &st) == 0, (try? data.write(to: copy)) != nil else { return }
            var times = [st.st_mtimespec, st.st_mtimespec]                  // to the nanosecond
            _ = utimensat(AT_FDCWD, copy.path, &times, 0)
            _ = rename(copy.path, url.path)
        case .roundedDate, .dateOfNow:
            if changed, let h = try? FileHandle(forWritingTo: url) { try? h.write(contentsOf: data); try? h.close() }
            let new = drift == .dateOfNow ? Date().addingTimeInterval(3600) : Date(timeIntervalSince1970: (date.timeIntervalSince1970 / 2).rounded(.down) * 2)
            try? fm.setAttributes([.modificationDate: new], ofItemAtPath: url.path)
        }
    }

    private func ops(_ backups: BackupStore? = nil, crossVolume: Bool = true, network: Bool = false,
                     copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
                     _ checkpoint: @escaping @Sendable (FileOps.TransferStep, URL) throws -> Void) -> FileOps {
        FileOps(metadata: nil, backups: backups ?? store(), watchers: nil,
                trashItem: { _ in throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }, copyFile: copy,
                sameVolume: { _, _ in !crossVolume }, removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint,
                isOnNetwork: { _ in network })
    }
    private func store() -> BackupStore { BackupStore(root: tmp.url.appendingPathComponent("Backups"), retentionDays: { 30 }, maxBytes: { 0 }) }
    private func text(_ name: String) -> String { name + String(repeating: " photo", count: 50) }

    private func fresh() throws -> ImageGroup {
        for name in ["src", "dest", "Backups"] { try? FileManager.default.removeItem(at: tmp.url.appendingPathComponent(name)) }
        dest = try tmp.dir("dest")
        return try XCTUnwrap(ImageGrouping.group(try ["x.jpg", "x.ORF"].map { try tmp.file($0, text($0), in: "src") }, options: .default).first)
    }
    private func run(_ kind: FileOpReceipt.Kind, _ ops: FileOps, _ group: ImageGroup) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in kind == .copy ? ops.copy([group], to: dest, conflicts: .always(.replace)) : ops.move([group], to: dest, conflicts: .always(.replace)) { last = p }
        return try XCTUnwrap(last)
    }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func each(_ body: (Drift, Bool, String) async throws -> Void) async throws {
        for drift in Drift.allCases { for changed in [false, true] { try await body(drift, changed, "\(drift), changed \(changed)") } }
    }

    // MARK: Move

    /// The server touches the landed file, or the source, right before the source is deleted.
    func testAMoveIsCompleteAlthoughTheServerTouchesTheFiles() async throws {
        for landed in [true, false] {
            try await each { drift, changed, label in
                let group = try fresh(), dest = self.dest!
                let o = ops { at, url in
                    guard at == .removeSource, url.lastPathComponent == "x.jpg" else { return }
                    Self.apply(drift, to: landed ? dest.appendingPathComponent("x.jpg") : url, changed: changed)
                }
                let last = try await run(.move, o, group)
                XCTAssertEqual(names(dest), ["x.ORF", "x.jpg"], label)
                if changed {
                    XCTAssertEqual(names(src), ["x.ORF", "x.jpg"], "\(label): nothing is deleted")
                    guard case .changedDuringMove? = last.failures.first?.error else { XCTFail("\(label): \(last.failures)"); return }
                } else {
                    XCTAssertEqual(names(src), [], label)
                    XCTAssertTrue(last.failures.isEmpty, "\(label): \(last.failures)")
                }
            }
        }
    }

    /// The same for the source while it is copied.
    func testACopyIsAcceptedAlthoughTheServerTouchesTheSource() async throws {
        try await each { drift, changed, label in
            let group = try fresh()
            let o = ops(copy: { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                if from.lastPathComponent == "x.jpg" { Self.apply(drift, to: from, changed: changed) }
            }) { _, _ in }
            let last = try await run(.move, o, group)
            XCTAssertEqual(last.failures.count, changed ? 1 : 0, label)
            XCTAssertEqual(names(changed ? src : dest), ["x.ORF", "x.jpg"], label)
            XCTAssertEqual(names(changed ? dest : src), [], label)
        }
    }

    /// A copy deletes nothing at the source, so it works from a folder that can't be written.
    func testACopyFromAReadOnlyFolderIsAcceptedToo() async throws {
        for changed in [false, true] {
            let group = try fresh(), src = self.src
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: src.path) }
            let o = ops(copy: { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                guard from.lastPathComponent == "x.jpg" else { return }
                Self.apply(.dateOfNow, to: from, changed: changed)
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: src.path)
            }) { _, _ in }
            let last = try await run(.copy, o, group)
            XCTAssertEqual(last.failures.count, changed ? 1 : 0, "changed \(changed): \(last.failures)")
            XCTAssertEqual(names(dest), changed ? [] : ["x.ORF", "x.jpg"])
        }
    }

    // MARK: Replace without a Trash

    /// The server touches the old photo after its backup.
    func testAReplaceWorksAlthoughTheServerTouchesTheOldPhoto() async throws {
        try await each { drift, changed, label in
            let group = try fresh(), s = store()
            for name in ["x.jpg", "x.ORF"] { try tmp.file(name, "old " + text(name), in: "dest") }
            let o = ops(s) { at, url in if at == .removeOld, url.lastPathComponent == "x.jpg" { Self.apply(drift, to: url, changed: changed) } }
            let last = try await run(.copy, o, group)
            XCTAssertEqual(last.failures.count, changed ? 1 : 0, "\(label): \(last.failures)")
            let now = readString(dest.appendingPathComponent("x.jpg")) ?? ""
            XCTAssertEqual(now.hasPrefix("old"), changed, "\(label): a version that is in no backup is not deleted")
            XCTAssertEqual(names(dest), ["x.ORF", "x.jpg"], label)
        }
    }

    /// Between the question and the backup there is no copy to compare with. On a network disk another number
    /// alone is fine, another date stops the Replace. A disk of this Mac keeps the number: another one is
    /// another photo, also with the same size and date.
    func testBeforeItsBackupOnlyTheNumberMayChange() async throws {
        for (drift, network) in Drift.allCases.flatMap({ [($0, true), ($0, false)] }) {
            let group = try fresh(), old = try tmp.file("x.jpg", "old " + text("x.jpg"), in: "dest")
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_001)], ofItemAtPath: old.path)
            let o = ops(network: network, copy: { from, to in
                try FileManager.default.copyItem(at: from, to: to)
                if from.lastPathComponent == "x.jpg" { Self.apply(drift, to: old, changed: false) }
            }) { _, _ in }
            let last = try await run(.copy, o, group)
            XCTAssertEqual(last.failures.isEmpty, drift == .newNumber && network, "\(drift), network \(network): \(last.failures)")
        }
    }

    // MARK: Rollback

    /// The second file can't land. The first one, touched by the server meanwhile, is taken back all the same.
    func testARollbackTakesItsOwnFileBackAlthoughTheServerTouchedIt() async throws {
        for (kind, cross) in [(FileOpReceipt.Kind.copy, true), (.move, true), (.move, false)] {
            try await each { drift, changed, label in
                let label = "\(kind) other disk \(cross), \(label)"
                let group = try fresh(), dest = self.dest!
                let landed = dest.appendingPathComponent("x.jpg")
                let o = ops(crossVolume: cross) { at, url in
                    guard at == .place, url.lastPathComponent == "x.ORF" else { return }
                    Self.apply(drift, to: landed, changed: changed)
                    throw POSIXError(.EIO)
                }
                let last = try await run(kind, o, group)
                XCTAssertEqual(last.failures.count, 1, label)
                if cross {
                    XCTAssertEqual(names(src), ["x.ORF", "x.jpg"], label)
                    XCTAssertEqual(names(dest), changed ? ["x.jpg"] : [], "\(label): only a file that is the same as its source goes")
                } else {                                  // a rename back deletes nothing
                    XCTAssertEqual(Set(names(src) + names(dest)), ["x.ORF", "x.jpg"], label)
                    if !changed { XCTAssertEqual(names(src), ["x.ORF", "x.jpg"], label) }
                }
                if names(dest) == ["x.jpg"] {
                    guard case .notUndone(let left, _)? = last.failures.first?.error else { XCTFail("\(label): not named"); return }
                    XCTAssertTrue(left.text.contains("“x.jpg”"), "\(label): \(left.text)")
                }
            }
        }
    }

    // MARK: Undo

    func testUndoOfACopyWorksAlthoughTheServerTouchedTheCopy() async throws {
        try await each { drift, changed, label in
            let group = try fresh(), o = ops { _, _ in }
            let last = try await run(.copy, o, group)
            Self.apply(drift, to: dest.appendingPathComponent("x.jpg"), changed: changed)
            do {
                _ = try await o.undo(last.receipt)
                XCTAssertFalse(changed, label)
            } catch { XCTAssertTrue(changed, "\(label): \(error)") }
            XCTAssertEqual(names(dest), changed ? ["x.jpg"] : [], label)
            XCTAssertEqual(names(src), ["x.ORF", "x.jpg"], label)
        }
    }

    /// Copy A over the old photo, then B over A, as two operations of two windows. Undo, Undo.
    func testTwoCopiesOntoOneNameCanBothBeUndone() async throws {
        for kind in [FileOpReceipt.Kind.copy, .move] {
            _ = try fresh()
            let s = store()
            try tmp.file("x.jpg", "OLD", in: "dest")
            var receipts: [FileOpReceipt] = []
            for (folder, text) in [("a", "first"), ("b", "second")] {
                receipts.append(try await run(kind, ops(s) { _, _ in }, ImageGroup(primary: try tmp.file("x.jpg", text, in: folder))).receipt)
            }
            for (receipt, want) in zip(receipts.reversed(), ["first", "OLD"]) {
                _ = try await ops(s) { _, _ in }.undo(receipt)
                XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), want, "\(kind)")
            }
            let held = await s.heldPhotos().count
            XCTAssertEqual(held, 0, "\(kind)")
        }
    }

    /// The copy was edited, so Undo leaves it. The message says that, and where the old photo is.
    func testARefusedUndoSaysWhereTheOldPhotoIs() async throws {
        _ = try fresh()
        let o = ops { _, _ in }
        try tmp.file("x.jpg", "OLD", in: "dest")
        let last = try await run(.copy, o, ImageGroup(primary: src.appendingPathComponent("x.jpg")))
        try Data("edited".utf8).write(to: dest.appendingPathComponent("x.jpg"))
        do { _ = try await o.undo(last.receipt); XCTFail("undone") } catch {
            guard case .notUndone(let left, _)? = error as? FileOpsError else { return XCTFail("\(error)") }
            XCTAssertEqual(left.inBackups.map(\.lastPathComponent), ["x.jpg"])
            XCTAssertEqual(error.localizedDescription, "It changed after it was copied, so it was left in place. The old “x.jpg” could not be put back. A copy is in Shrike's backups.")
        }
        XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "edited")
    }

    // MARK: The check file

    /// A folder where files may be made but not deleted: no check file stays there, and nothing is deleted.
    func testNoCheckFileStaysInAFolderWithoutTheRightToDelete() async throws {
        let group = try fresh(), src = self.src
        let acl = Process()
        acl.executableURL = URL(fileURLWithPath: "/bin/chmod")
        acl.arguments = ["+a", "everyone deny delete_child,file_inherit,delete", src.path]
        try acl.run(); acl.waitUntilExit()
        defer {
            let undo = Process()
            undo.executableURL = URL(fileURLWithPath: "/bin/chmod"); undo.arguments = ["-R", "-N", src.path]
            try? undo.run(); undo.waitUntilExit()
        }
        XCTAssertEqual(acl.terminationStatus, 0)
        let o = ops { at, url in
            if at == .removeSource || at == .place { try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(3600)], ofItemAtPath: src.appendingPathComponent("x.jpg").path) }
        }
        _ = try await run(.move, o, group)
        XCTAssertEqual(names(src), ["x.ORF", "x.jpg"], "the photo, and no hidden file")
        XCTAssertTrue(TemporaryFileSweeper.isOwn(TemporaryFileSweeper.hiddenTempName(for: "check", marker: "shriketransfer")), "the cleaner knows the name")
    }

    /// "Not there" counts only when the system says that there is no such file.
    func testAFolderThatCannotBeLookedIntoProvesNothing() throws {
        let a = try tmp.file("a.jpg", "photo", in: "one"), b = try tmp.file("a.jpg", "photo", in: "two")
        let two = b.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: two.path)
        XCTAssertFalse(FileContent.areInDifferentFolders(a, b))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: two.path)
        XCTAssertTrue(FileContent.areInDifferentFolders(a, b))
    }

    // MARK: Two paths to one folder

    /// The same content is no reason to delete when the other file is this very file, seen through a second path.
    func testAFileIsNeverASpareCopyOfItself() throws {
        let a = try tmp.file("a.jpg", "photo", in: "one"), b = try tmp.file("a.jpg", "photo", in: "two")
        XCTAssertTrue(FileContent.isSpare(a, copyOf: b))
        let second = tmp.url.appendingPathComponent("second")
        try FileManager.default.createSymbolicLink(at: second, withDestinationURL: a.deletingLastPathComponent())
        XCTAssertFalse(FileContent.isSpare(a, copyOf: second.appendingPathComponent("a.jpg")))
        // Two files that look different and still share the folder (what two mounts look like from here).
        let twin = try tmp.file("b.jpg", "photo", in: "one")
        XCTAssertFalse(FileContent.isSpare(a, copyOf: second.appendingPathComponent(twin.lastPathComponent)), "one folder")
        // The check itself can't be made: not proven, so no.
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: a.deletingLastPathComponent().path)
        XCTAssertFalse(FileContent.isSpare(a, copyOf: b))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: a.deletingLastPathComponent().path)
        XCTAssertEqual(names(a.deletingLastPathComponent()), ["a.jpg", "b.jpg"], "no hidden file is left")
    }

    /// One folder through two paths, found out only when the old photo is gone, on a server that also changes
    /// dates and numbers: the photo is there afterwards.
    func testTwoPathsToOneFolderWithATouchyServer() async throws {
        for drift in Drift.allCases {
            for kind in [FileOpReceipt.Kind.copy, .move] {
                _ = try fresh()
                try FileManager.default.removeItem(at: src)
                let photo = try tmp.file("p.jpg", "ONLY PHOTO", in: "dest"), src = try tmp.dir("src"), dest = self.dest!
                let source = src.appendingPathComponent("p.jpg")
                try FileManager.default.linkItem(at: photo, to: source)
                let once = OSAllocatedUnfairLock(initialState: true)
                let o = ops { at, url in
                    if at == .removeOld, once.withLock({ let a = $0; $0 = false; return a }) {
                        try? FileManager.default.removeItem(at: src)
                        try? FileManager.default.createSymbolicLink(at: src, withDestinationURL: dest)
                    }
                    Self.apply(drift, to: url, changed: false)
                }
                _ = try await run(kind, o, ImageGroup(primary: source))
                XCTAssertEqual(readString(dest.appendingPathComponent("p.jpg")), "ONLY PHOTO", "\(kind) \(drift)")
            }
        }
    }
}

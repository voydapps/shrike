//
//  UndoAfterReplaceTests.swift
//  ShrikeIOTests
//
//  Copy or Move with Replace, then something happens to the new photo, then
//  Undo: the old photo comes back when its name is free, or it is held and
//  told. What sits at the name now is never overwritten.
//

import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class UndoAfterReplaceTests: XCTestCase {
    private var tmp: IOTempDir!
    private let fm = FileManager.default
    override func setUp() { super.setUp(); tmp = IOTempDir("UndoReplace") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func at(_ path: String) -> URL { tmp.url.appendingPathComponent(path) }
    private func files(_ folder: String) -> [String] {
        ((try? fm.contentsOfDirectory(atPath: at(folder).path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
            .map { "\($0)=" + ((try? String(contentsOf: at(folder + "/" + $0), encoding: .utf8)) ?? "?") }
    }

    private struct Setup { let ops: FileOps, store: BackupStore, receipt: FileOpReceipt }

    /// `names` in "from" and, with other bytes, in "to"; then a Copy or Move with Replace.
    private func replace(_ kind: FileOpReceipt.Kind, _ photos: [[String]], old: [String]? = nil, never: String? = nil, network: Bool = false, trash: Bool = false,
                         metadata: MetadataStore? = nil, afterRemove: @escaping @Sendable () -> Void = {}, checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) async throws -> Setup {
        for folder in ["from", "to", "bin", "store"] {
            try? fm.removeItem(at: at(folder))
            try fm.createDirectory(at: at(folder), withIntermediateDirectories: true)
        }
        let all = photos.flatMap { $0 }
        for name in all { try Data("new".utf8).write(to: at("from/" + name)) }
        for name in old ?? all { try Data("old".utf8).write(to: at("to/" + name)) }
        let store = BackupStore(root: at("store"), retentionDays: { 30 }, maxBytes: { 0 }), bin = at("bin")
        let ops = FileOps(metadata: metadata, backups: store, watchers: nil, trashItem: { url in
            guard trash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
            let to = bin.appendingPathComponent(UUID().uuidString + "-" + url.lastPathComponent)
            try FileManager.default.moveItem(at: url, to: to)
            afterRemove()
            return to
        }, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) }, sameVolume: { _, _ in false }, removeFile: { try FileManager.default.removeItem(at: $0); afterRemove() },
                          checkpoint: checkpoint, isOnNetwork: { _ in network }, arrivalDelay: .milliseconds(10))
        let groups = try photos.map { try XCTUnwrap(ImageGrouping.group($0.map { at("from/" + $0) }, options: .default).first) }
        if let never { try fm.removeItem(at: at("from/" + never)) }
        var last: FileOpProgress?
        for try await progress in kind == .copy ? ops.copy(groups, to: at("to"), conflicts: .always(.replace)) : ops.move(groups, to: at("to"), conflicts: .always(.replace)) { last = progress }
        let receipt = try XCTUnwrap(last).receipt
        XCTAssertEqual(receipt.items.count, photos.count)
        XCTAssertEqual(files("to").filter { $0.hasSuffix("=old") }, [])
        return Setup(ops: ops, store: store, receipt: receipt)
    }

    /// The thrown error, and what was published with it.
    private func undo(_ setup: Setup) async -> (error: FileOpsError?, change: FileOpsChange?) {
        let heard = OSAllocatedUnfairLock<FileOpsChange?>(initialState: nil)
        let token = NotificationCenter.default.addObserver(forName: FileOps.didChangeNotification, object: setup.ops, queue: nil) { note in
            heard.withLock { $0 = note.userInfo?[FileOps.changeKey] as? FileOpsChange }
        }
        defer { NotificationCenter.default.removeObserver(token) }
        do { _ = try await setup.ops.undo(setup.receipt); return (nil, heard.withLock { $0 }) } catch { return (error as? FileOpsError, heard.withLock { $0 }) }
    }

    // MARK: The new photo is gone

    func testTheOldPhotoComesBackWhenTheNewOneIsGone() async throws {
        for kind in [FileOpReceipt.Kind.move, .copy] { for trash in [false, true] { for pair in [false, true] {
            let what = "\(kind) trash \(trash) pair \(pair)", names = pair ? ["a.ORF", "a.jpg"] : ["a.jpg"]
            let setup = try await replace(kind, [names.reversed()], trash: trash)
            for name in names { try fm.removeItem(at: at("to/" + name)) }
            let (error, _) = await undo(setup)
            XCTAssertEqual(files("to"), names.map { $0 + "=old" }, what)
            XCTAssertEqual(files("from"), kind == .copy ? names.map { $0 + "=new" } : [], what)
            if kind == .move { XCTAssertEqual(error, .notFound(at("to/a.jpg")), what) } else { XCTAssertNil(error, what) }
            let held = await setup.store.heldPhotos().count
            XCTAssertEqual(held, 0, what)
        } } }
    }

    /// The disk is pulled out when the first of two photos is done.
    func testADiskThatLeavesBetweenTwoPhotos() async throws {
        FileOps.volumes = tmp.url.standardizedFileURL.path + "/"     // "to" is a disk
        defer { FileOps.volumes = "/Volumes/" }
        let disk = at("to"), away = at("away")
        for (kind, old) in [(FileOpReceipt.Kind.copy, ["a.jpg"]), (.copy, []), (.move, ["a.jpg"])] {
            let isPulled = OSAllocatedUnfairLock(initialState: true)
            // Only a.jpg can replace a photo. Undo begins with the last one, b.jpg.
            let setup = try await replace(kind, [["a.jpg"], ["b.jpg"]], old: old, trash: kind == .copy, afterRemove: {
                guard isPulled.withLock({ let first = !$0; $0 = true; return first }) else { return }
                try? FileManager.default.moveItem(at: disk, to: away)
            })
            isPulled.withLock { $0 = false }
            let (error, change) = await undo(setup)
            XCTAssertEqual(error, .io(at("to/a.jpg"), reason: "The disk “to” is no longer connected."), "\(kind)")
            XCTAssertEqual(change?.errors.count, 1, "\(kind)")
            XCTAssertEqual(kind == .copy ? change?.removed : change?.moved.map(\.from), [at("to/b.jpg")], "\(kind)")
            let held = await setup.store.heldPhotos().count
            XCTAssertEqual(held, 0, "\(kind): the old photo waits as after every Replace")
            try fm.moveItem(at: away, to: disk)
            XCTAssertEqual(files("to"), ["a.jpg=new"], "\(kind)")
        }
    }

    /// Replace took a RAW along that had the same name; a file of somebody else sits there now.
    func testWhatIsAtTheNameNowIsNeverOverwritten() async throws {
        let setup = try await replace(.move, [["a.jpg"]], old: ["a.jpg", "a.ORF"])
        try fm.removeItem(at: at("to/a.jpg"))
        try Data("mine".utf8).write(to: at("to/a.ORF"))
        let (error, _) = await undo(setup)
        XCTAssertEqual(files("to"), ["a.ORF=mine", "a.jpg=old"])
        guard case .notUndone(let left, _)? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(left.inBackups, [at("to/a.ORF")])
        let held = await setup.store.heldPhotos().map(\.name)
        XCTAssertEqual(held, ["a.ORF"])
    }

    func testAnOldPhotoThatCannotComeBackIsHeldAndTold() async throws {
        for kind in [FileOpReceipt.Kind.move, .copy] {
            let setup = try await replace(kind, [["a.jpg"]], checkpoint: { step, url in if step == .putBack { throw FileOpsError.diskFull(url) } })
            try fm.removeItem(at: at("to/a.jpg"))
            let (error, _) = await undo(setup)
            guard case .notUndone(let left, _)? = error else { return XCTFail("\(kind) \(String(describing: error))") }
            XCTAssertEqual(left.inBackups, [at("to/a.jpg")], "\(kind)")
            let held = await setup.store.heldPhotos().map(\.name)
            XCTAssertEqual(held, ["a.jpg"], "\(kind)")
        }
    }

    /// Of a RAW+JPEG pair only one file is gone: the other one goes back, both old ones come, and the gone one is named.
    func testOnlyOneFileOfAPairIsGone() async throws {
        for gone in ["a.jpg", "a.ORF"] {
            let setup = try await replace(.move, [["a.jpg", "a.ORF"]]), stays = gone == "a.jpg" ? "a.ORF" : "a.jpg"
            try fm.removeItem(at: at("to/" + gone))
            let (error, _) = await undo(setup)
            XCTAssertEqual(files("to"), ["a.ORF=old", "a.jpg=old"], gone)
            XCTAssertEqual(files("from"), [stays + "=new"], gone)
            XCTAssertEqual(error, .notFound(at("to/" + gone)), gone)
        }
    }

    /// One file of the copy can't be removed. The other one is gone, so its old one comes back.
    func testACopyThatCannotGoCompletely() async throws {
        let setup = try await replace(.copy, [["a.jpg", "a.ORF"]])
        try Data("edited".utf8).write(to: at("to/a.ORF"))       // so it stays
        let (error, _) = await undo(setup)
        XCTAssertEqual(files("to"), ["a.ORF=edited", "a.jpg=old"])
        guard case .notUndone(let left, _)? = error else { return XCTFail("\(String(describing: error))") }
        XCTAssertEqual(left.inBackups, [at("to/a.ORF")])
    }

    /// The moved photo can't go back, because its folder is gone. It is safe where it is, so nothing is touched.
    func testTheMoveStandsWhenItsFolderIsGone() async throws {
        let setup = try await replace(.move, [["a.jpg"]])
        try fm.removeItem(at: at("from"))
        let (error, _) = await undo(setup)
        XCTAssertEqual(files("to"), ["a.jpg=new"])
        XCTAssertEqual(error?.url.lastPathComponent, "from")
        let held = await setup.store.heldPhotos().count
        XCTAssertEqual(held, 0)
    }

    /// The photo's list named a sidecar that was not there. It was never moved, so nobody misses it.
    func testAFileThatWasNeverThereIsNotMissed() async throws {
        let setup = try await replace(.move, [["a.jpg", "a.xmp"]], old: [], never: "a.xmp")
        let (error, change) = await undo(setup)
        XCTAssertNil(error)
        XCTAssertEqual(change?.errors, [])
        XCTAssertEqual(files("from"), ["a.jpg=new"])
    }

    // MARK: Nothing goes unmentioned

    func testEveryErrorIsHandedOver() async throws {
        let setup = try await replace(.move, [["a.jpg"], ["b.jpg"], ["c.jpg"]], checkpoint: { step, url in
            if step == .putBack, url.lastPathComponent == "b.jpg" { throw FileOpsError.diskFull(url) }
        })
        for name in ["a.jpg", "b.jpg", "c.jpg"] { try fm.removeItem(at: at("to/" + name)) }
        let (error, change) = await undo(setup)
        XCTAssertEqual(files("to"), ["a.jpg=old", "c.jpg=old"])
        let all = change?.errors ?? []
        XCTAssertEqual(all.first, error)
        XCTAssertEqual(all.count, 3, "\(all)")
        XCTAssertTrue(all.contains(.notFound(at("to/a.jpg"))) && all.contains(.notFound(at("to/c.jpg"))), "\(all)")
        XCTAssertEqual(all.compactMap { if case .notUndone(let left, _) = $0 { left.inBackups } else { nil } }, [[at("to/b.jpg")]])
    }

    /// Also when nothing on the disk changed.
    func testErrorsAreHandedOverWhenNothingMoved() async throws {
        let setup = try await replace(.move, [["a.jpg"], ["b.jpg"]], old: [])
        for name in ["a.jpg", "b.jpg"] { try fm.removeItem(at: at("to/" + name)) }
        let (error, change) = await undo(setup)
        XCTAssertEqual(error, .notFound(at("to/b.jpg")))
        XCTAssertEqual(change?.errors, [.notFound(at("to/b.jpg")), .notFound(at("to/a.jpg"))])
    }

    // MARK: Stars

    /// The version that has to stay has the stars, too, and the one that is back keeps its history.
    func testTheVersionThatStaysKeepsItsStars() async throws {
        let metadata = try MetadataStore(databaseURL: at("m.sqlite"), writeFileAttributes: { false }), back = OSAllocatedUnfairLock(initialState: false)
        let setup = try await replace(.move, [["k.jpg"]], old: [], metadata: metadata, checkpoint: { step, url in
            if step == .removeSource, back.withLock({ $0 }) { try Data("saved later".utf8).write(to: url) }
        })
        let there = at("to/k.jpg"), home = at("from/k.jpg")
        try await metadata.setRating(4, for: there)
        try await setup.store.backup(there, reason: .save)
        back.withLock { $0 = true }
        let (error, _) = await undo(setup)
        XCTAssertEqual(error, .changedDuringMove([there]))
        XCTAssertEqual(files("from") + files("to"), ["k.jpg=new", "k.jpg=saved later"])
        let records = await metadata.records(for: [there, home])
        XCTAssertEqual(records[home]?.rating, 4)
        XCTAssertEqual(records[there]?.rating, 4)
        let history = await setup.store.records(for: home).count
        XCTAssertEqual(history, 1)
    }
}

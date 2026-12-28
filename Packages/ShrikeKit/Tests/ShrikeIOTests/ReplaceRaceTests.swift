//
//  ReplaceRaceTests.swift
//  ShrikeIOTests
//
//  Copy and Move while something else touches the same files: a second window, another app, a folder
//  reached through two paths. Whatever the message says, no content may disappear.
//

import XCTest
import os
import ShrikeCore
@testable import ShrikeIO

final class ReplaceRaceTests: XCTestCase {

    private var tmp: IOTempDir!
    private var dest: URL!
    private var src: URL { tmp.url.appendingPathComponent("src") }
    private var root: URL { tmp.url.appendingPathComponent("Backups") }
    private let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    private let hook = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    override func setUpWithError() throws { tmp = IOTempDir("ReplaceRace"); dest = try tmp.dir("dest") }
    override func tearDown() { setFolders(root, writable: true); tmp.cleanup(); super.tearDown() }

    // MARK: Fixture

    /// `hook` runs every time the store asks for the date (inside its own steps).
    private func store(copier: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) -> BackupStore {
        let clock = self.clock, hook = self.hook
        return BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 },
                           now: { hook.withLock { $0 }?(); return clock.withLock { $0 } }, copier: copier)
    }
    private func ops(_ s: BackupStore, copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) }) -> FileOps {
        stepOps(s, copy: copy) { _, _ in }
    }
    private func stepOps(_ s: BackupStore, trash: (@Sendable (URL) throws -> URL)? = nil,
                         copy: @escaping @Sendable (URL, URL) throws -> Void = { try FileManager.default.copyItem(at: $0, to: $1) },
                         sameVolume: @escaping @Sendable (URL, URL) -> Bool = { _, _ in false },
                         _ checkpoint: @escaping @Sendable (FileOps.TransferStep, URL) throws -> Void) -> FileOps {
        FileOps(metadata: nil, backups: s, watchers: nil, trashItem: trash ?? noTrash, copyFile: copy, sameVolume: sameVolume,
                removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint)
    }
    private func contents(_ name: String) -> [String: String] {
        let folder = tmp.url.appendingPathComponent(name)
        var out: [String: String] = [:]
        for n in (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? [] {
            out[n] = readString(folder.appendingPathComponent(n)) ?? "?"
        }
        return out
    }
    private func inBackups() -> [String] {
        (FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? [])
            .filter { ["jpg", "MOV"].contains($0.pathExtension) }.compactMap(readString).sorted()
    }
    private func one() throws -> ImageGroup {
        let url = try tmp.file("x.jpg", "new", in: "src")
        try tmp.file("x.jpg", "old", in: "dest")
        return ImageGroup(primary: url)
    }

    // MARK: Two windows

    /// Two windows move a photo of the same name into one folder with Replace while a backup is slow.
    func testTwoMovesIntoOneFolderLoseNoPhoto() async throws {
        let s = store(copier: { usleep(60_000); try FileManager.default.copyItem(at: $0, to: $1) })
        _ = await s.totalBytes()
        for (round, delay) in [15_000, 50_000, 90_000, 150_000].enumerated() {
            let a = try tmp.file("x.jpg", "A\(round)", in: "a"), b = try tmp.file("x.jpg", "B\(round)", in: "b")
            try tmp.file("x.jpg", "V\(round)", in: "dest")
            let first = ops(s), second = ops(s, copy: { usleep(UInt32(delay)); try FileManager.default.copyItem(at: $0, to: $1) })
            let dest = self.dest!
            async let r1 = drain(first.move([ImageGroup(primary: a)], to: dest, conflicts: .always(.replace)))
            async let r2 = drain(second.move([ImageGroup(primary: b)], to: dest, conflicts: .always(.replace)))
            _ = try await (r1, r2)
            let all = Set(contents("dest").values).union(contents("a").values).union(contents("b").values).union(inBackups())
            for photo in ["A\(round)", "B\(round)", "V\(round)"] { XCTAssertTrue(all.contains(photo), "\(delay): \(photo) is gone") }
        }
    }

    /// The first window puts its photo at the name while the second one is still copying: the second one
    /// was allowed to replace the old photo, not this one.
    func testASecondReplaceStopsAtAPhotoNobodyChose() async throws {
        let s = store()
        let a = try tmp.file("x.jpg", "A", in: "a"), b = try tmp.file("x.jpg", "B", in: "b")
        try tmp.file("x.jpg", "V", in: "dest")
        let copying = expectation(description: "the second window is copying"), go = DispatchSemaphore(value: 0)
        let second = ops(s, copy: { copying.fulfill(); go.wait(); try FileManager.default.copyItem(at: $0, to: $1) })
        let dest = self.dest!
        async let r2 = drain(second.move([ImageGroup(primary: b)], to: dest, conflicts: .always(.replace)))
        await fulfillment(of: [copying], timeout: TestWait.limit)
        let first = try await drain(ops(s).move([ImageGroup(primary: a)], to: dest, conflicts: .always(.replace)))
        go.signal()
        let last = try await r2
        XCTAssertTrue(first.failures.isEmpty)
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(contents("dest"), ["x.jpg": "A"])
        XCTAssertEqual(contents("b"), ["x.jpg": "B"])
    }

    /// While the question is open another window puts its photo at the name. The user was asked about the
    /// old photo, so this one is not replaced.
    func testAPhotoThatArrivesWhileTheQuestionIsOpenIsNotReplaced() async throws {
        let s = store()
        let a = try tmp.file("x.jpg", "A", in: "a"), b = try tmp.file("x.jpg", "B", in: "b")
        try tmp.file("x.jpg", "V", in: "dest")
        let dest = self.dest!, other = ops(s)
        let last = try await drain(ops(s).move([ImageGroup(primary: b)], to: dest, conflicts: .ask { _ in
            _ = try? await drain(other.move([ImageGroup(primary: a)], to: dest, conflicts: .always(.replace)))
            return .replace
        }))
        XCTAssertEqual(last.failures.count, 1)
        XCTAssertEqual(contents("dest"), ["x.jpg": "A"])
        XCTAssertEqual(contents("b"), ["x.jpg": "B"])
    }

    /// The steps themselves never overlap: while one operation is placing its file, another one, with
    /// other photos, does not remove anything.
    func testOnlyOneOperationAtATimeRemovesAndPlaces() async throws {
        let s = store()
        let a = try tmp.file("x.jpg", "A", in: "a"), b = try tmp.file("y.jpg", "B", in: "b")
        try tmp.file("x.jpg", "V", in: "dest"); try tmp.file("y.jpg", "W", in: "dest")
        let placing = expectation(description: "the first one is placing"), release = DispatchSemaphore(value: 0)
        let tooEarly = expectation(description: "the second one removes an old file meanwhile"), isHeld = OSAllocatedUnfairLock(initialState: true)
        tooEarly.isInverted = true
        tooEarly.assertForOverFulfill = false
        let first = stepOps(s) { at, _ in if at == .place { placing.fulfill(); release.wait() } }
        let second = stepOps(s) { at, _ in if at == .removeOld, isHeld.withLock({ $0 }) { tooEarly.fulfill() } }
        let dest = self.dest!
        async let r1 = drain(first.move([ImageGroup(primary: a)], to: dest, conflicts: .always(.replace)))
        await fulfillment(of: [placing], timeout: TestWait.limit)
        async let r2 = drain(second.move([ImageGroup(primary: b)], to: dest, conflicts: .always(.replace)))
        // Bounded on purpose: this is about something that does NOT happen.
        await fulfillment(of: [tooEarly], timeout: 0.5)
        isHeld.withLock { $0 = false }
        release.signal()
        let (x, y) = try await (r1, r2)
        XCTAssertTrue(x.failures.isEmpty && y.failures.isEmpty)
        XCTAssertEqual(contents("dest"), ["x.jpg": "A", "y.jpg": "B"])
    }

    /// The movie, last in the group, changes after landing: the photo before it is not removed either.
    func testALateChangeOfTheLastFileKeepsTheWholeGroup() async throws {
        let (group, jpeg) = try pair()
        let movie = jpeg.deletingPathExtension().appendingPathExtension("MOV")
        let o = stepOps(store()) { at, url in if at == .place, url.pathExtension == "MOV" { try Data("MOVIE v2".utf8).write(to: movie) } }
        let last = try await drain(o.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(contents("src"), ["x.jpg": "JPEG v1", "x.MOV": "MOVIE v2"])
        XCTAssertEqual(contents("dest"), ["x.jpg": "JPEG v1", "x.MOV": "MOVIE"])
        XCTAssertEqual(last.receipt.items.first?.keptSources.count, 2)
    }

    /// A question that stays open does not hold up the other windows.
    func testAnOpenQuestionDoesNotBlockAnotherOperation() async throws {
        let s = store()
        let a = try tmp.file("x.jpg", "A", in: "a"), b = try tmp.file("y.jpg", "B", in: "b")
        try tmp.file("x.jpg", "V", in: "dest")
        let asked = expectation(description: "the question is open")
        let (answers, answer) = AsyncStream<ConflictAnswer>.makeStream()
        let dest = self.dest!, asking = ops(s)
        async let waiting = drain(asking.move([ImageGroup(primary: a)], to: dest, conflicts: .ask { _ in
            asked.fulfill()
            for await a in answers { return a }
            return .skip
        }))
        await fulfillment(of: [asked], timeout: TestWait.limit)
        let other = try await drain(ops(s).move([ImageGroup(primary: b)], to: dest, conflicts: .always(.replace)))
        XCTAssertTrue(other.failures.isEmpty, "finished while the question is open")
        answer.yield(.replace)
        let last = try await waiting
        XCTAssertTrue(last.failures.isEmpty)
        XCTAssertEqual(contents("dest"), ["x.jpg": "A", "y.jpg": "B"])
    }

    // MARK: Another app

    /// Another app saves the old photo while Shrike puts its history aside: that version is in no backup.
    func testAnOldPhotoSavedWhileItsHistoryIsPutAsideIsKept() async throws {
        let group = try one()
        let old = dest.appendingPathComponent("x.jpg")
        let armed = OSAllocatedUnfairLock(initialState: false)
        let s = store()
        let o = stepOps(s) { at, _ in if at == .removeOld { armed.withLock { $0 = true } } }
        hook.withLock { $0 = { if armed.withLock({ let a = $0; $0 = false; return a }) { try? Data("old, edited".utf8).write(to: old) } } }
        let last = try await drain(o.copy([group], to: dest, conflicts: .always(.replace)))
        hook.withLock { $0 = nil }
        XCTAssertEqual(contents("dest"), ["x.jpg": "old, edited"])
        XCTAssertEqual(last.failures.count, 1)
        let chain = await s.records(for: old)
        XCTAssertFalse(chain.isEmpty, "its history is back at its path")
        XCTAssertTrue(chain.allSatisfy { $0.detachedAt == nil })
    }

    private func pair() throws -> (ImageGroup, URL) {
        let jpeg = try tmp.file("x.jpg", "JPEG v1", in: "src"), movie = try tmp.file("x.MOV", "MOVIE", in: "src")
        return (try XCTUnwrap(ImageGrouping.group([jpeg, movie], options: .default).first), jpeg)
    }

    /// The photo is saved after its copy, while the movie is still being copied: nothing is moved.
    func testASourceSavedDuringTheCopyIsNotMoved() async throws {
        let (group, jpeg) = try pair()
        let o = ops(store(), copy: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            if from.pathExtension == "MOV" { try Data("JPEG v2 SAVED".utf8).write(to: jpeg) }
        })
        let last = try await drain(o.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(contents("src"), ["x.jpg": "JPEG v2 SAVED", "x.MOV": "MOVIE"])
        XCTAssertEqual(contents("dest"), [:])
        XCTAssertEqual(last.failures.count, 1)
    }

    /// The photo is saved in the last moment, when the copies are in place: both versions stay.
    func testASourceSavedAfterLandingIsKeptInBothFolders() async throws {
        let (group, jpeg) = try pair()
        let o = stepOps(store()) { at, _ in if at == .removeSource { try Data("JPEG v2 SAVED".utf8).write(to: jpeg) } }
        let last = try await drain(o.move([group], to: dest, conflicts: .always(.keepBoth)))
        XCTAssertEqual(contents("src"), ["x.jpg": "JPEG v2 SAVED", "x.MOV": "MOVIE"], "nothing is deleted")
        XCTAssertEqual(contents("dest"), ["x.jpg": "JPEG v1", "x.MOV": "MOVIE"])
        guard case .changedDuringMove(let kept)? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        XCTAssertEqual(Set(kept.map(\.lastPathComponent)), ["x.jpg", "x.MOV"])
        XCTAssertEqual(last.completed, 1, "one photo, although it is in the receipt and in the failures")
        // Undo puts nothing over the version that stayed.
        _ = try await o.undo(last.receipt)
        XCTAssertEqual(Set(contents("src").values), ["JPEG v2 SAVED", "JPEG v1", "MOVIE"])
    }

    /// The same while the old photo of a Replace is being backed up.
    func testASourceSavedDuringTheBackupOfTheOldPhotoIsNotMoved() async throws {
        let group = try one(), source = group.primary
        let s = store(copier: { from, to in
            try FileManager.default.copyItem(at: from, to: to)
            try Data("new, saved".utf8).write(to: source)
        })
        let last = try await drain(ops(s).move([group], to: dest, conflicts: .always(.replace)))
        XCTAssertEqual(contents("src"), ["x.jpg": "new, saved"])
        XCTAssertEqual(contents("dest"), ["x.jpg": "old"])
        XCTAssertEqual(last.failures.count, 1)
    }

    // MARK: One folder, two paths

    /// `src` becomes a second path to `dest` after the "already in this folder" check, like one NAS folder
    /// reached through two shares. `when`: at the first copy, or only when the old photo is removed.
    private func aliasMove(_ kind: FileOpReceipt.Kind, atRemoval: Bool, trash: (@Sendable (URL) throws -> URL)? = nil) async throws -> FileOpProgress {
        let photo = try tmp.file("p.jpg", "ONLY PHOTO", in: "dest")
        let src = try tmp.dir("src"), dest = self.dest!
        let source = src.appendingPathComponent("p.jpg")
        try FileManager.default.linkItem(at: photo, to: source)
        let once = OSAllocatedUnfairLock(initialState: true)
        let alias: @Sendable () -> Void = {
            guard once.withLock({ let a = $0; $0 = false; return a }) else { return }
            try? FileManager.default.removeItem(at: src)
            try? FileManager.default.createSymbolicLink(at: src, withDestinationURL: dest)
        }
        let o = stepOps(store(), trash: trash, copy: { from, to in
            if !atRemoval { alias() }
            try FileManager.default.copyItem(at: from, to: to)
        }) { at, _ in
            if atRemoval, at == .removeOld { alias() }
        }
        let group = ImageGroup(primary: source)
        let stream = kind == .copy ? o.copy([group], to: dest, conflicts: .always(.replace)) : o.move([group], to: dest, conflicts: .always(.replace))
        return try await drain(stream)
    }

    func testAFolderReachedThroughTwoPathsKeepsItsPhoto() async throws {
        for kind in [FileOpReceipt.Kind.copy, .move] {
            let last = try await aliasMove(kind, atRemoval: false)
            XCTAssertEqual(contents("dest"), ["p.jpg": "ONLY PHOTO"], "\(kind)")
            XCTAssertEqual(last.skipped.map(\.reason), [.alreadyInFolder], "\(kind): \(last.failures)")
            try FileManager.default.removeItem(at: src)
        }
    }

    /// The second path can't be seen before the old photo is gone (a network disk that answers late).
    func testAFolderThatTurnsOutToBeTheSameKeepsItsPhoto() async throws {
        let bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash"))
        for trash in [nil, { @Sendable (url: URL) throws -> URL in try bin.trash(url) }] {
            for kind in [FileOpReceipt.Kind.copy, .move] {
                let last = try await aliasMove(kind, atRemoval: true, trash: trash)
                XCTAssertEqual(contents("dest"), ["p.jpg": "ONLY PHOTO"], "\(kind)")
                XCTAssertEqual(last.failures.count, kind == .move ? 1 : 0)   // a copy of itself is no loss
                try FileManager.default.removeItem(at: src)
            }
        }
    }

    // MARK: Rollback

    /// Another app writes its own file over a landed one before the rollback: that file is not ours to remove.
    func testARollbackRemovesOnlyTheFilesItPlaced() async throws {
        let (group, _) = try pair()
        let landed = dest.appendingPathComponent("x.jpg")
        let o = stepOps(store()) { at, url in
            if at == .place, url.pathExtension == "MOV" {
                try Data("someone else".utf8).write(to: landed, options: .atomic)
                throw POSIXError(.EIO)
            }
        }
        for kind in [FileOpReceipt.Kind.copy, .move] {
            _ = try await drain(kind == .copy ? o.copy([group], to: dest, conflicts: .always(.keepBoth)) : o.move([group], to: dest, conflicts: .always(.keepBoth)))
            XCTAssertEqual(contents("dest"), ["x.jpg": "someone else"], "\(kind)")
            XCTAssertEqual(contents("src"), ["x.jpg": "JPEG v1", "x.MOV": "MOVIE"], "\(kind)")
            try FileManager.default.removeItem(at: landed)
        }
    }

    /// With a Trash: landing fails, the old photo comes out of the Trash with its history.
    func testWithATrashAFailedLandingBringsPhotoAndHistoryBack() async throws {
        let group = try one(), old = dest.appendingPathComponent("x.jpg")
        let bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash"))
        let s = store()
        try await s.backup(old, reason: .save)
        await s.noteWritten(old)
        for kind in [FileOpReceipt.Kind.copy, .move] {
            let o = stepOps(s, trash: { try bin.trash($0) }) { at, _ in if at == .place { throw POSIXError(.EIO) } }
            let last = try await drain(kind == .copy ? o.copy([group], to: dest, conflicts: .always(.replace)) : o.move([group], to: dest, conflicts: .always(.replace)))
            XCTAssertEqual(last.failures.count, 1)
            XCTAssertTrue(last.receipt.isEmpty)
            XCTAssertEqual(contents("dest"), ["x.jpg": "old"])
            XCTAssertEqual(contents("_trash"), [:])
            let reasons = await s.records(for: old).map(\.reason)
            XCTAssertEqual(reasons.last, .save, "its own history")
            let canRevert = await s.availability(for: old).canRevert
            XCTAssertTrue(canRevert)
        }
    }

    // MARK: The hold

    /// The hold can't be written (full startup disk): the old photo is not deleted.
    func testAHoldThatCannotBeWrittenStopsTheReplace() async throws {
        let group = try one(), root = self.root, old = dest.appendingPathComponent("x.jpg")
        let s = store()
        let o = stepOps(s) { at, _ in if at == .removeOld { setFolders(root, writable: false) } }
        let last = try await drain(o.copy([group], to: dest, conflicts: .always(.replace)))
        setFolders(root, writable: true)
        XCTAssertEqual(contents("dest"), ["x.jpg": "old"])
        guard case .backupFailed? = last.failures.first?.error else { return XCTFail("\(last.failures)") }
        let relaunched = store()
        for each in [s, relaunched] {
            let chain = await each.records(for: old)
            XCTAssertEqual(chain.count, 1, "filed under the photo's own path")
            XCTAssertTrue(chain.allSatisfy { $0.detachedAt == nil })
        }
    }
}

private func drain(_ stream: AsyncThrowingStream<FileOpProgress, any Error>) async throws -> FileOpProgress {
    var last: FileOpProgress?
    for try await p in stream { last = p }
    return try XCTUnwrap(last)
}

private let noTrash: @Sendable (URL) throws -> URL = { _ in
    throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError)
}

/// Every folder below `root`: files in it can or can't be written.
private func setFolders(_ root: URL, writable: Bool) {
    guard let all = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) else { return }
    for case let url as URL in all {
        var isFolder: ObjCBool = false
        if FileManager.default.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue {
            try? FileManager.default.setAttributes([.posixPermissions: writable ? 0o755 : 0o555], ofItemAtPath: url.path)
        }
    }
}

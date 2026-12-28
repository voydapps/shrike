//
//  SafetyCopyLifeTests.swift
//  ShrikeIOTests
//
//  The safety copy of a Move between two network disks lives for a day. Then it goes when the photo is at its new
//  place, and becomes a held photo when it is not. It never counts against the limit for backups.
//

import ImageIO
import UniformTypeIdentifiers
import XCTest
import os
@testable import ShrikeCore
@testable import ShrikeIO

final class SafetyCopyLifeTests: XCTestCase {

    /// A Move between two network disks starts no clean-up of older backups; the first save of a session does.
    func testASafetyCopyDoesNotCleanUpButTheFirstSaveDoes() async throws {
        let day = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000)), root = tmp.url.appendingPathComponent("CleanUp")
        func session() -> BackupStore { BackupStore(root: root, retentionDays: { 30 }, maxBytes: { 0 }, now: { day.withLock { $0 } }) }
        let photo = try tmp.file("edited.jpg", "the original", in: "cam"), other = try tmp.file("other.jpg", "another", in: "cam")
        let first = session()
        for version in 1...3 {
            try await first.backup(photo, reason: .save)
            try Data("version \(version)".utf8).write(to: photo)
            await first.noteWritten(photo)
        }
        day.withLock { $0 += 40 * 86_400 }
        let later = session()
        let ready = try await later.prepareBackup(other, isSafetyCopy: true)
        var left = await later.records(for: photo).count
        XCTAssertEqual(left, 3, "nothing is cleaned up for a Move")
        later.discard(ready)
        try await later.backup(other, reason: .save)
        left = await later.records(for: photo).count
        XCTAssertEqual(left, 1, "the first save of a session looks, as before")
    }


    private var tmp: IOTempDir!
    private let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 1_800_000_000))
    /// Paths under these folders are on a network disk that is connected.
    private let connected = OSAllocatedUnfairLock(initialState: true)
    private var src: URL { tmp.url.appendingPathComponent("src") }
    private var dest: URL { tmp.url.appendingPathComponent("dest") }
    private var mac: URL { tmp.url.appendingPathComponent("mac") }
    private var root: URL { tmp.url.appendingPathComponent("Backups") }

    override func setUp() { super.setUp(); tmp = IOTempDir("SafetyLife") }
    override func tearDown() { tmp.cleanup(); super.tearDown() }

    private func store(days: Int = 30, maxBytes: Int64 = 0) -> BackupStore {
        let clock = self.clock
        return BackupStore(root: root, retentionDays: { days }, maxBytes: { maxBytes }, now: { clock.withLock { $0 } },
                           copier: { try FileManager.default.copyItem(at: $0, to: $1) })
    }
    private func advance(hours: Double) { clock.withLock { $0 = $0.addingTimeInterval(hours * 3600) } }
    private func metadata() throws -> MetadataStore {
        try MetadataStore(databaseURL: tmp.url.appendingPathComponent("db/\(UUID().uuidString).sqlite"), writeFileAttributes: { false })
    }
    private func ops(_ s: BackupStore, _ metadata: MetadataStore? = nil, trash: Bool = false,
                     _ checkpoint: (@Sendable (FileOps.TransferStep, URL) throws -> Void)? = nil) throws -> FileOps {
        let connected = self.connected, mac = self.mac.path, bin = FakeTrash(folder: tmp.url.appendingPathComponent("_trash"))
        return FileOps(metadata: metadata, backups: s, watchers: nil,
                       trashItem: { url in
            guard trash else { throw NSError(domain: NSCocoaErrorDomain, code: NSFeatureUnsupportedError) }
            return try bin.trash(url)
        }, copyFile: { try FileManager.default.copyItem(at: $0, to: $1) },
                       sameVolume: { a, b in a.deletingLastPathComponent().path == b.path },
                       removeFile: { try FileManager.default.removeItem(at: $0) }, checkpoint: checkpoint,
                       isOnNetwork: { url in connected.withLock { $0 } && !url.path.hasPrefix(mac) }, arrivalDelay: .milliseconds(5))
    }
    /// A new photo (RAW, JPEG, sidecar) in `src`; everything else empty.
    private func fresh(jpeg: Data? = nil) throws -> ImageGroup {
        for url in [src, dest, mac, root, tmp.url.appendingPathComponent("_trash")] { try? FileManager.default.removeItem(at: url) }
        connected.withLock { $0 = true }
        _ = try tmp.dir("dest"); _ = try tmp.dir("mac")
        let urls = try ["x.jpg", "x.ORF", "x.xmp"].map { try tmp.file($0, "photo \($0)", in: "src") }
        if let jpeg { try jpeg.write(to: urls[0]) }
        return try XCTUnwrap(ImageGrouping.group(urls, options: .default).first)
    }
    @discardableResult
    private func move(_ group: ImageGroup, _ ops: FileOps, to folder: URL? = nil) async throws -> FileOpProgress {
        var last: FileOpProgress?
        for try await p in ops.move([group], to: folder ?? dest, conflicts: .always(.replace)) { last = p }
        let end = try XCTUnwrap(last)
        XCTAssertTrue(end.failures.isEmpty, "\(end.failures)")
        return end
    }
    private func copies(_ s: BackupStore) async -> Int { await s.allRecords().count }
    private func names(_ folder: URL) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }
    private func held(_ s: BackupStore) async -> [String] { await s.heldPhotos().map(\.name).sorted() }
    /// A JPEG with a camera date, `side` pixels wide.
    private func jpeg(_ side: Int, taken: String) throws -> Data {
        let context = try XCTUnwrap(CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData(), out = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(out, try XCTUnwrap(context.makeImage()),
                                   [kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken]] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(out))
        return data as Data
    }

    // MARK: After a day

    /// The right size is not the photo: another file of that size at the place, or a broken one. The copy is the only
    /// good one then, so it stays and the user is asked.
    func testTheCopyGoesOnlyWhenEveryByteIsThere() async throws {
        let group = try fresh(), s = store(), o = try ops(s), jpeg = dest.appendingPathComponent("x.jpg")
        try await move(group, o)
        var data = try Data(contentsOf: jpeg)
        data[data.count / 2] ^= 1
        try data.write(to: jpeg)
        advance(hours: 25)
        await o.settleSafetyCopies()
        let left = await copies(s), asked = await held(s)
        XCTAssertEqual(left, 1, "the other two are there")
        XCTAssertEqual(asked, ["x.jpg"])
    }

    /// A picture that broke on its way keeps its size and its camera date. That is no edited version of the photo.
    func testABrokenPictureIsNotTakenForAnEditedOne() async throws {
        let group = try fresh(jpeg: jpeg(64, taken: "2024:05:01 10:00:00")), s = store(), o = try ops(s), place = dest.appendingPathComponent("x.jpg")
        try await move(group, o)
        var data = try Data(contentsOf: place)
        data[data.count - 20] ^= 1
        try data.write(to: place)
        advance(hours: 25)
        await o.settleSafetyCopies()
        let asked = await held(s)
        XCTAssertEqual(asked, ["x.jpg"])
    }

    /// Cut off later, or longer by zeros, its header and camera date still there: no edited version. An edited one is.
    func testAPhotoThatWasCutOffIsNotTakenForAnEditedOne() async throws {
        let date = "2024:05:01 10:00:00"
        for (what, keeps) in [("cut", true), ("empty", true), ("longer", true), ("edited", false)] {
            let whole = try jpeg(64, taken: date), group = try fresh(jpeg: whole), s = store(), o = try ops(s), place = dest.appendingPathComponent("x.jpg")
            try await move(group, o)
            switch what {
            case "cut": try whole.prefix(whole.count - 40).write(to: place)
            case "empty": try Data().write(to: place)
            case "longer": try (whole + Data(count: 500)).write(to: place)
            default: try jpeg(32, taken: date).write(to: place)
            }
            advance(hours: 25)
            await o.settleSafetyCopies()
            let asked = await held(s), left = await copies(s)
            XCTAssertEqual(asked, keeps ? ["x.jpg"] : [], what)
            XCTAssertEqual(left, keeps ? 1 : 0, what)
        }
    }

    /// The photo broke in the middle, and was then saved in Shrike: the backup of that save is broken, too. The good copy
    /// stays. (Only the first and the last MiB are in the quick checksum.)
    func testABackupOfABrokenPhotoIsNoProof() async throws {
        let middle = 1_500_000, head = try jpeg(64, taken: "2024:05:01 10:00:00")
        for isBroken in [true, false] {
            let group = try fresh(jpeg: head + Data(count: 3_000_000)), s = store(), o = try ops(s), place = dest.appendingPathComponent("x.jpg")
            try await move(group, o)
            advance(hours: 1)
            if isBroken {
                var data = try Data(contentsOf: place)
                data[middle] ^= 1
                try data.write(to: place)
            }
            try await s.backup(place, reason: .save)
            try (head + Data("saved in Shrike".utf8)).write(to: place)
            await s.noteWritten(place)
            advance(hours: 25)
            await o.settleSafetyCopies()
            let asked = await held(s)
            XCTAssertEqual(asked, isBroken ? ["x.jpg"] : [], "broken \(isBroken)")
        }
    }

    /// The photo changes, or goes, after it was compared and before its copy would go: nothing is decided now.
    func testTheCopyStaysWhenThePhotoChangesAfterTheComparison() async throws {
        for what in ["changed", "gone", "can't be read"] {
            let group = try fresh(), s = store(), o = try ops(s), place = dest.appendingPathComponent("x.jpg")
            try await move(group, o)
            advance(hours: 25)
            // Its turn comes after another operation, which holds the gate until the photo was compared.
            await FileWorkGate.shared.enter(.copy)
            let round = Task { await o.settleSafetyCopies() }
            while FileWorkGate.shared.waitingCount == 0 { await Task.yield() }
            for name in names(dest) {
                let url = dest.appendingPathComponent(name)
                switch what {
                case "changed": try Data("other \(name)".utf8).write(to: url)
                case "gone": try FileManager.default.removeItem(at: url)
                default: chmod(url.path, 0)
                }
            }
            FileWorkGate.shared.leave()
            await round.value
            let first = await copies(s)
            XCTAssertGreaterThanOrEqual(first, 1, what)
            if what != "changed" { XCTAssertEqual(first, 3, what) }
            for name in names(dest) { chmod(dest.appendingPathComponent(name).path, 0o644) }
            _ = place
        }
    }

    /// Reading a big photo from a slow disk takes its time: neither the file work of the other windows nor this `FileOps`
    /// waits for it, and a comparison that is stopped decides nothing, also when the month is over.
    func testTheComparisonHoldsUpNobodyAndCanBeStopped() async throws {
        let group = try fresh(), s = store(), o = try ops(s), other = try tmp.file("other.jpg", "other", in: "mac")
        try await move(group, o)
        advance(hours: 24 * 32)
        let isFree = OSAllocatedUnfairLock(initialState: false), asked = OSAllocatedUnfairLock(initialState: 0)
        await o.settleSafetyCopies(comparing: {
            // Asked before the first file, and while it is read. Stopped then.
            let turn = asked.withLock { $0 += 1; return $0 }
            guard turn == 2 else { return turn == 1 }
            let done = DispatchSemaphore(value: 0)
            Task.detached { _ = try? await o.rename(ImageGroup(primary: other), toStem: "renamed"); done.signal() }
            isFree.withLock { $0 = done.wait(timeout: .now() + TestWait.limit) == .success }
            return false
        })
        XCTAssertTrue(isFree.withLock { $0 }, "a rename in the middle of it")
        var left = await copies(s), waiting = await held(s)
        XCTAssertEqual(left, 3)
        XCTAssertEqual(waiting, [])
        await o.settleSafetyCopies()
        (left, waiting) = (await copies(s), await held(s))
        XCTAssertEqual(left, 0)
        XCTAssertEqual(waiting, [])
    }

    /// The next Move and the notice at launch don't wait until yesterday's photos are read again. The daily round does it.
    func testAMoveAndTheLaunchDoNotCompare() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        try await move(group, o)
        advance(hours: 25)
        let next = try tmp.file("y.jpg", "next", in: "src")
        try await move(ImageGroup(primary: next), o)
        var left = await copies(s)
        XCTAssertEqual(left, 4)
        _ = await o.recoverRenames()
        left = await copies(s)
        XCTAssertEqual(left, 4)
        await o.settleSafetyCopies()
        left = await copies(s)
        XCTAssertEqual(left, 1, "the one of today")
    }

    /// The names are listed and `stat` gives the right sizes, and nobody can read the files: that is no proof that they
    /// are there. The copies stay, and after a month the user is asked.
    func testTheCopiesStayWhenThePhotoCannotBeRead() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        try await move(group, o)
        for name in names(dest) { chmod(dest.appendingPathComponent(name).path, 0) }
        advance(hours: 25)
        await o.settleSafetyCopies()
        var left = await copies(s), asked = await held(s)
        XCTAssertEqual(left, 3)
        XCTAssertEqual(asked, [])
        advance(hours: 24 * 32)
        await o.settleSafetyCopies()
        (left, asked) = (await copies(s), await held(s))
        XCTAssertEqual(left, 3)
        XCTAssertEqual(asked, ["x.ORF", "x.jpg", "x.xmp"])
        for name in names(dest) { chmod(dest.appendingPathComponent(name).path, 0o644) }
        await o.settleSafetyCopies()
        left = await copies(s)
        XCTAssertEqual(left, 0, "they can be read again")
    }

    /// The photo is at its new place: the copy goes after a day, not before, whatever is set for backups.
    func testTheCopyGoesAfterADayWhenThePhotoIsThere() async throws {
        for days in [30, 0, -1] {
            let group = try fresh(), s = store(days: days), o = try ops(s)
            try await move(group, o)
            advance(hours: 23); await s.reap(); await o.settleSafetyCopies()
            var count = await copies(s)
            XCTAssertEqual(count, 3, "backups kept for \(days) days: before the day is over")
            advance(hours: 2); await try ops(store(days: days)).settleSafetyCopies()          // a later launch
            count = await copies(store(days: days))
            XCTAssertEqual(count, 0, "backups kept for \(days) days")
            let kept = await held(store(days: days))
            XCTAssertEqual(kept, [])
            XCTAssertEqual(names(root), [], "no empty folder either")
        }
    }

    /// The photo is not there and Shrike did not take it away: it becomes a held photo, all files of it as one, with
    /// its stars, also when backups are kept for no time at all.
    func testAPhotoThatIsNotThereIsHeld() async throws {
        for days in [30, 0, -1] {
            let group = try fresh(), s = store(days: days), m = try metadata(), o = try ops(s, m)
            try await m.setRating(4, for: group.primary)
            try await move(group, o)
            for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
            advance(hours: 25)
            let later = store(days: days)
            await later.reap()                                              // before anybody has looked
            await try ops(later, m).settleSafetyCopies()
            let photos = await later.heldPhotos()
            XCTAssertEqual(photos.map(\.name).sorted(), ["x.ORF", "x.jpg", "x.xmp"], "\(days)")
            XCTAssertEqual(Set(photos.map(\.photo)).count, 1)
            XCTAssertTrue(photos.allSatisfy { $0.wasMoved && $0.state == .missing && $0.folder.path == dest.path })
            _ = try await later.restoreHeld(photos.map(\.id), ratings: m)
            XCTAssertEqual(names(dest), ["x.ORF", "x.jpg", "x.xmp"])
            let stars = await m.records(for: [dest.appendingPathComponent("x.jpg")]).values.first?.rating
            XCTAssertEqual(stars, 4)
            // Put back by the user: it waits another day, and it is no history of the photo.
            let back = dest.appendingPathComponent("x.jpg"), canRevert = await later.availability(for: back).canRevert
            XCTAssertFalse(canRevert)
            var count = await copies(later)
            XCTAssertEqual(count, 3)
            advance(hours: 25); await try ops(later, m).settleSafetyCopies()
            count = await copies(later)
            XCTAssertEqual(count, 0)
        }
    }

    /// A held photo is let go only for a file with every byte of it, not for one that is damaged in the middle.
    func testAHeldPhotoIsNotLetGoForADamagedFile() async throws {
        var group = try fresh(), s = store(), o = try ops(s)
        var bytes = Data(repeating: 1, count: 5 << 20)
        try bytes.write(to: group.primary)
        group = ImageGroup(primary: group.primary)
        try await move(group, o)
        let there = dest.appendingPathComponent("x.jpg")
        try FileManager.default.removeItem(at: there)
        advance(hours: 25); await o.settleSafetyCopies()
        bytes[bytes.count / 2] = 9
        try bytes.write(to: there)
        s = store(); o = try ops(s)
        await o.settleSafetyCopies()
        var kept = await held(s)
        XCTAssertEqual(kept, ["x.jpg"])
        bytes[bytes.count / 2] = 1
        try bytes.write(to: there)
        await o.settleSafetyCopies()
        kept = await held(s)
        let count = await copies(s)
        XCTAssertEqual(kept, []); XCTAssertEqual(count, 0)
    }

    /// Shrike 0.2.36 and older ignore the mark; a record without it is read as before.
    func testTheMarkIsOnTheDisk() async throws {
        let group = try fresh(), s = store()
        try await move(group, try ops(s))
        let records = await store().allRecords()
        XCTAssertEqual(records.count, 3)
        XCTAssertTrue(records.allSatisfy { $0.safety?.hasLanded == true && $0.detachedAt != nil })
        XCTAssertEqual(Set(records.compactMap { $0.detachedFrom.map { URL(fileURLWithPath: $0).deletingLastPathComponent().lastPathComponent } }), ["dest"])
    }

    /// The folder of the photo is gone: the photo can go back to where it came from.
    func testWithoutItsNewFolderItCanGoBackToTheOldOne() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        try await move(group, o)
        try FileManager.default.removeItem(at: dest)
        advance(hours: 25); await o.settleSafetyCopies()
        let photos = await s.heldPhotos()
        XCTAssertEqual(Set(photos.map(\.folder.path)), [src.path])
        _ = try await s.restoreHeld(photos.map(\.id), ratings: nil)
        XCTAssertEqual(names(src), ["x.ORF", "x.jpg", "x.xmp"])
    }

    /// Another photo has the name: that is not it.
    func testAnotherPhotoWithTheNameIsNotTakenForIt() async throws {
        let group = try fresh(jpeg: jpeg(40, taken: "2024:01:01 10:00:00")), s = store(), o = try ops(s)
        try await move(group, o)
        try jpeg(90, taken: "2025:05:05 12:00:00").write(to: dest.appendingPathComponent("x.jpg"))
        advance(hours: 25); await o.settleSafetyCopies()
        let photos = await s.heldPhotos()
        XCTAssertEqual(photos.map(\.name), ["x.jpg"])
        XCTAssertEqual(photos.first?.state, .nameTaken)
    }

    /// Changed since, so it has another size: the same photo all the same. No question.
    func testAPhotoThatWasEditedIsThere() async throws {
        // In Shrike: its own history has the photo as it was.
        var group = try fresh(), s = store(), o = try ops(s)
        try await move(group, o)
        let raw = dest.appendingPathComponent("x.ORF")
        advance(hours: 1)
        try await s.backup(raw, reason: .save)
        try Data("edited, and longer than before".utf8).write(to: raw)
        await s.noteWritten(raw)
        advance(hours: 25); await o.settleSafetyCopies()
        var kept = await held(s)
        XCTAssertEqual(kept, [], "edited in Shrike")
        var count = await copies(s)
        XCTAssertEqual(count, 1, "its history stays")
        // Elsewhere: the camera's date is still the same. A sidecar changes whenever a RAW is developed.
        group = try fresh(jpeg: jpeg(40, taken: "2024:01:01 10:00:00")); s = store(); o = try ops(s)
        try await move(group, o)
        try jpeg(90, taken: "2024:01:01 10:00:00").write(to: dest.appendingPathComponent("x.jpg"))
        try Data("a longer sidecar than before".utf8).write(to: dest.appendingPathComponent("x.xmp"))
        advance(hours: 25); await o.settleSafetyCopies()
        kept = await held(s)
        XCTAssertEqual(kept, [], "edited elsewhere")
        count = await copies(s)
        XCTAssertEqual(count, 0)
    }

    /// A backup from BEFORE the move has the very same bytes. It says nothing about the new place.
    func testAnOlderBackupDoesNotProveThatThePhotoIsThere() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        for url in group.allURLs { try await s.backup(url, reason: .save); await s.noteWritten(url) }      // saved, and as before
        advance(hours: 1)
        try await move(group, o)
        for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
        advance(hours: 25); await o.settleSafetyCopies()
        let kept = await held(s)
        XCTAssertEqual(kept, ["x.ORF", "x.jpg", "x.xmp"])
    }

    /// Another photo of the same size has the name at the OLD place now. That is not the photo.
    func testAnotherPhotoAtTheOldPlaceIsNotIt() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        try await move(group, o)
        for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
        _ = try tmp.file("x.jpg", "PHOTO X.JPG", in: "src")
        advance(hours: 25); await o.settleSafetyCopies()
        let kept = await held(s)
        XCTAssertEqual(kept, ["x.ORF", "x.jpg", "x.xmp"])
    }

    // MARK: Shrike took it away

    /// Renamed, moved to another disk, trashed, deleted, replaced, or moved back by Shrike: the photo was there.
    func testWhatShrikeDoesWithThePhotoEndsTheCopy() async throws {
        for what in ["rename", "to the mac", "trash", "delete", "replace", "replace with a trash", "undo"] {
            let group = try fresh(), s = store(), trash = what.contains("trash"), o = try ops(s, trash: trash)
            let last = try await move(group, o)
            let there = try XCTUnwrap(last.receipt.items.first?.result)
            switch what {
            case "rename": _ = try await o.rename(there, toStem: "y")
            case "to the mac": try await move(there, o, to: mac)
            case "trash": _ = try await o.trash([there])
            case "delete": try await o.deleteImmediately(there, asSeen: PhotoStamp(of: there))
            case "undo": _ = try await o.undo(last.receipt)
            default:
                let other = try ["x.jpg", "x.ORF", "x.xmp"].map { try tmp.file($0, "quite another \($0)", in: "mac") }
                try await move(try XCTUnwrap(ImageGrouping.group(other, options: .default).first), o)
            }
            // Then the user takes everything away in the Finder.
            for folder in [src, dest, mac, tmp.url.appendingPathComponent("_trash")] {
                if what == "undo", folder == src { continue }               // there it is again, with its new copy
                for name in names(folder) { try FileManager.default.removeItem(at: folder.appendingPathComponent(name)) }
            }
            advance(hours: 25); await o.settleSafetyCopies()
            let kept = await s.heldPhotos().filter(\.wasMoved).map(\.name)
            XCTAssertEqual(kept, [], what)
            let bytes = await s.usage().safetyCopyBytes
            XCTAssertEqual(bytes, 0, what)
        }
    }

    /// A Replace on the way: the copy is of the moved photo and does not go with the replaced one.
    func testAMoveWithReplaceKeepsTheCopyOfTheRightPhoto() async throws {
        for trash in [true, false] {
            let group = try fresh(), s = store(), o = try ops(s, trash: trash)
            for name in ["x.jpg", "x.ORF", "x.xmp"] { _ = try tmp.file(name, "PHOTO \(name)", in: "dest") }        // the same sizes
            try await move(group, o)
            for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
            advance(hours: 25); await o.settleSafetyCopies()
            let photos = await s.heldPhotos()
            XCTAssertEqual(photos.map(\.name).sorted(), ["x.ORF", "x.jpg", "x.xmp"], "trash \(trash)")
            _ = try await s.restoreHeld(photos.map(\.id), ratings: nil)
            XCTAssertEqual(readString(dest.appendingPathComponent("x.jpg")), "photo x.jpg")
        }
    }

    /// Shrike ended right after the delete: the copy finds the photo at the place it was going to.
    func testACrashAfterTheDeleteAsksNothing() async throws {
        let group = try fresh(), s = store()
        for url in group.allURLs {
            let ready = try await s.prepareBackup(url), to = dest.appendingPathComponent(url.lastPathComponent)
            let record = try await s.keepAside(ready, photo: UUID(), stays: to, guarding: url)
            XCTAssertNotNil(record)
            try FileManager.default.moveItem(at: url, to: to)
        }
        advance(hours: 25)
        let later = store()
        await try ops(later).settleSafetyCopies()
        let kept = await held(later), count = await copies(later)
        XCTAssertEqual(kept, [])
        XCTAssertEqual(count, 0)
    }

    // MARK: The disk is away

    /// Not connected: nothing is decided. Connected again: the photo is there, the copy goes.
    func testTheCopyWaitsForTheDisk() async throws {
        let group = try fresh(), s = store(days: 0), o = try ops(s), away = tmp.url.appendingPathComponent("away")
        try await move(group, o)
        try FileManager.default.moveItem(at: dest, to: away); connected.withLock { $0 = false }
        for _ in 0..<3 {
            advance(hours: 48); await s.reap(); await o.settleSafetyCopies()
            let count = await copies(s), kept = await held(s)
            XCTAssertEqual(count, 3); XCTAssertEqual(kept, [])
        }
        try FileManager.default.moveItem(at: away, to: dest); connected.withLock { $0 = true }
        await o.settleSafetyCopies()
        let count = await copies(s), kept = await held(s)
        XCTAssertEqual(count, 0); XCTAssertEqual(kept, [])
    }

    /// Away for a month: the user is asked, once. When the disk comes back after all, the copy goes by itself.
    func testAfterAMonthWithoutTheDiskTheUserIsAsked() async throws {
        let group = try fresh(), s = store(days: -1), o = try ops(s), away = tmp.url.appendingPathComponent("away")
        try await move(group, o)
        try FileManager.default.moveItem(at: dest, to: away); connected.withLock { $0 = false }
        advance(hours: 31 * 24); await o.settleSafetyCopies()
        let photos = await s.heldPhotos()
        XCTAssertEqual(photos.count, 3)
        XCTAssertTrue(photos.allSatisfy { $0.wasMoved && $0.state == .folderUnavailable })
        try FileManager.default.moveItem(at: away, to: dest); connected.withLock { $0 = true }
        _ = await o.recoverRenames(journal: RenameJournal(directory: tmp.url.appendingPathComponent("journal")), startedBefore: Date())
        await o.settleSafetyCopies()
        let count = await copies(s), kept = await held(s)
        XCTAssertEqual(kept, []); XCTAssertEqual(count, 0, "and it is no history of the photo")
    }

    /// The user does not want it back: it goes after a day and is not asked about again, also with "keep forever".
    func testAReleasedCopyGoesAfterADay() async throws {
        let group = try fresh(), s = store(days: -1), o = try ops(s)
        try await move(group, o)
        for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
        advance(hours: 25); await o.settleSafetyCopies()
        await s.releaseHeld(await s.heldPhotos().map(\.id))
        advance(hours: 23); await o.settleSafetyCopies()
        var count = await copies(s)
        XCTAssertEqual(count, 3)
        advance(hours: 2); await o.settleSafetyCopies()
        count = await copies(s)
        let kept = await held(s)
        XCTAssertEqual(count, 0); XCTAssertEqual(kept, [])
    }

    // MARK: Room and numbers

    /// The copies push out nobody's older versions and never make the store "over the limit". What is said about the
    /// size is true, and Delete All takes them too.
    func testTheyDoNotCountAgainstTheLimit() async throws {
        let group = try fresh(), s = store(maxBytes: 60), o = try ops(s)
        let mine = try tmp.file("mine.jpg", "first version", in: "mac")
        for text in ["second version", "third version"] {
            try await s.backup(mine, reason: .save); try Data(text.utf8).write(to: mine); await s.noteWritten(mine)
        }
        let before = await s.usage()
        try await s.backup(group.primary, reason: .save)                                // a real one of the moved photo
        try await move(group, o)
        advance(hours: 23)
        await s.reap()
        let history = await s.records(for: mine).count
        XCTAssertEqual(history, 2)
        let usage = await s.usage(), size = Int64("photo x.jpgphoto x.ORFphoto x.xmp".utf8.count)
        XCTAssertEqual(usage.safetyCopyBytes, size)
        XCTAssertEqual(usage.usedBytes, before.usedBytes + size + 11)
        XCTAssertFalse(usage.isOverCap)
        let all = await s.deleteAll()
        XCTAssertEqual(all.removed, 6); XCTAssertEqual(all.freedBytes, usage.usedBytes)
        let left = await s.usage()
        XCTAssertEqual(left.usedBytes, 0); XCTAssertEqual(left.safetyCopyBytes, 0)
    }

    /// The next Move between two shares makes room first, when there is not enough: no launch is needed for that. Stop
    /// ends it like the Move. (The photo is only so big by name, and its Move is skipped.)
    func testTheNextMoveClearsTheOldCopiesWhenThereIsNoRoom() async throws {
        for isStopped in [true, false] {
            let group = try fresh(), s = store(), o = try ops(s), stop = TransferStop()
            try await move(group, o)
            advance(hours: 25)
            let big = try tmp.file("big.jpg", "big", in: "src")
            XCTAssertEqual(truncate(big.path, 1 << 50), 0)
            XCTAssertFalse(s.hasRoom(for: 1 << 50))
            try tmp.file("big.jpg", "there", in: "dest")
            if isStopped { stop.stop() }
            for try await _ in o.move([ImageGroup(primary: big)], to: dest, conflicts: .always(.skip), stop: stop) {}
            let left = await copies(s)
            XCTAssertEqual(left, isStopped ? 3 : 0)
        }
    }

    /// Shrike ended in the middle of such a copy. What is left is worth nothing: it goes after a day or two, and does
    /// not take room from other photos until then.
    func testAHalfCopyDoesNotStay() async throws {
        let group = try fresh(), s = store(days: -1)
        let half = try await s.prepareBackup(group.primary, isSafetyCopy: true)
        let later = store(days: -1, maxBytes: 5)
        await try ops(later).settleSafetyCopies()
        XCTAssertTrue(FileManager.default.fileExists(atPath: half.copy.path), "another Shrike could be making it")
        let usage = await later.usage()
        XCTAssertFalse(usage.isOverCap)
        advance(hours: 72); await try ops(store(days: -1)).settleSafetyCopies()
        XCTAssertFalse(FileManager.default.fileExists(atPath: half.copy.path))
    }

    /// Undo after the copy has gone, of a photo that is at neither place: the message does not promise a copy.
    func testUndoWithoutTheCopySaysTheTruth() async throws {
        let group = try fresh(), s = store(), o = try ops(s)
        let last = try await move(group, o)
        advance(hours: 25); await o.settleSafetyCopies()
        for name in names(dest) { try FileManager.default.removeItem(at: dest.appendingPathComponent(name)) }
        do { _ = try await o.undo(last.receipt); XCTFail("says so") } catch {
            guard case .notFound? = error as? FileOpsError else { return XCTFail("\(error)") }
        }
    }
}

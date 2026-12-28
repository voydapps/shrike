import XCTest
import GRDB
import ImageIO
import UniformTypeIdentifiers
import os
@testable import ShrikeCore

/// A stored rating belongs to a photo, not to its path. It is set aside only
/// with proof that another photo sits there now, and never deleted on a guess.
final class MetadataSameFileTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("samefile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func url(_ name: String) -> URL { dir.appendingPathComponent(name) }

    /// A test that needs several stores gives each its own `database`: a store still writes what it learned about
    /// the photos after the last call returned, and another connection to its file is then refused as "locked".
    private func makeStore(attributes: Bool = false, database: String = "m") throws -> MetadataStore {
        try MetadataStore(databaseURL: url(database + ".sqlite"), writeFileAttributes: { attributes })
    }

    /// A new file at `target` (new inode). `taken` is the EXIF capture time;
    /// `padding` changes the size; `day` sets creation and modification dates.
    /// Without `day` the file has the capture time as its date, as on a card.
    private func shoot(_ target: URL, taken: String?, padding: Int = 0, exposure: Double? = 0.01,
                       day: Double? = nil) throws {
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
        var props: [CFString: Any] = [:]
        var exif: [CFString: Any] = [:]
        if let taken { exif[kCGImagePropertyExifDateTimeOriginal] = taken }
        if let exposure { exif[kCGImagePropertyExifExposureTime] = exposure }
        props[kCGImagePropertyExifDictionary] = exif
        CGImageDestinationAddImage(dest, try XCTUnwrap(ctx.makeImage()), props as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        data.append(Data(count: padding))
        try? FileManager.default.removeItem(at: target)
        try (data as Data).write(to: target)
        let camera = DateFormatter()
        camera.locale = Locale(identifier: "en_US_POSIX")
        camera.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let date = try day.map { Date(timeIntervalSince1970: 1_600_000_000 + $0 * 86_400) }
            ?? XCTUnwrap(camera.date(from: try XCTUnwrap(taken)))
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date],
                                              ofItemAtPath: target.path)
    }

    private let first = "2020:05:01 10:00:00"
    private let second = "2024:08:09 17:30:12"

    private func record(_ store: MetadataStore, _ target: URL) async -> FileRecord {
        await store.records(for: [target])[target]!
    }

    /// Through the store's own connection.
    private func rowCount(_ store: MetadataStore) async throws -> Int {
        try await store.readOnlyAccess {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM file_metadata")!
        }
    }

    private func rate(_ store: MetadataStore, _ target: URL) async throws {
        try await store.setRating(5, for: target)
        try await store.setFlag(true, for: target)
        await store.waitForProof()
    }

    private let rated = FileRecord(rating: 5, flagged: true)
    private let unrated = FileRecord()

    // MARK: - Another photo at the same path

    func testNewPhotoAtAnOldPathShowsNoRating() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        let now = await record(store, photo)
        XCTAssertEqual(now, unrated)
        let stars = try await store.rating(for: photo)
        let flag = try await store.isFlagged(photo)
        XCTAssertEqual(stars, 0)
        XCTAssertFalse(flag)
        // The old photo comes back (card swapped again): its rating is still there.
        try shoot(photo, taken: first, day: 1)
        let back = await record(store, photo)
        XCTAssertEqual(back, rated)
    }

    func testRatingTheNewPhotoDoesNotPickUpTheOldFlag() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        let result = try await store.setRatings([photo: 2])
        XCTAssertEqual(result.previous[photo], unrated)
        XCTAssertEqual(result.new[photo], FileRecord(rating: 2, flagged: false))
    }

    func testMovingOrCopyingTheNewPhotoDoesNotCarryTheOldRating() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        let copy = url("copy.jpg")
        try FileManager.default.copyItem(at: photo, to: copy)
        try await store.transfer(from: photo, to: copy, mode: .copy)
        let copied = await record(store, copy)
        XCTAssertEqual(copied, unrated)
        let moved = url("moved.jpg")
        try FileManager.default.moveItem(at: photo, to: moved)
        try await store.transfer(from: photo, to: moved, mode: .move)
        let after = await record(store, moved)
        XCTAssertEqual(after, unrated)
    }

    func testSavingTheNewPhotoDoesNotBindTheOldRatingToIt() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        try await store.rekey(from: photo, to: photo)          // Shrike's own save
        let now = await record(store, photo)
        XCTAssertEqual(now, unrated)
    }

    // MARK: - The same photo must keep its stars

    func testEditInAnotherAppThatReplacesTheFileKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: first, padding: 500, day: 30)  // new inode, size and dates
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    func testEditThatRemovesTheCaptureDateKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: nil, padding: 500, day: 30)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    func testPhotoWithoutCaptureDateKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("screen.jpg")
        try shoot(photo, taken: nil, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 500, day: 30)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    func testChangedCaptureDateAloneKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        // A clock correction that keeps the creation date (safe save).
        try shoot(photo, taken: second, padding: 500, day: 30)
        let created = Date(timeIntervalSince1970: 1_600_000_000 + 86_400)
        try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: photo.path)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    func testShrikesOwnSaveKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(photo, taken: first, padding: 900, day: 40)
        try await store.rekey(from: photo, to: photo)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    func testMoveToAnotherDiskAndRestoreFromBackupKeepTheRating() async throws {
        let store = try makeStore()
        let photo = url("a.jpg"), moved = url("elsewhere.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try shoot(moved, taken: first, day: 1)                 // copy and delete, as across disks
        try FileManager.default.removeItem(at: photo)
        try await store.rekey(from: photo, to: moved)
        let there = await record(store, moved)
        XCTAssertEqual(there, rated)
        try shoot(moved, taken: first, day: 500)               // restored: new dates, same bytes
        let restored = await record(store, moved)
        XCTAssertEqual(restored, rated)
    }

    // MARK: - Stale rows at a destination

    func testUnratedSourceClearsAStaleTargetRow() async throws {
        for mode in [TransferMode.copy, .move] {
            let store = try makeStore(attributes: true, database: "\(mode)")
            let old = url("old-\(mode).jpg"), source = url("new-\(mode).jpg")
            try shoot(old, taken: first, day: 1)
            try await rate(store, old)
            try FileManager.default.removeItem(at: old)        // deleted outside Shrike
            try shoot(source, taken: second, padding: 100, exposure: 0.002)
            if mode == .copy {
                try FileManager.default.copyItem(at: source, to: old)
            } else {
                try FileManager.default.moveItem(at: source, to: old)
            }
            try await store.transfer(from: source, to: old, mode: mode)
            let now = await record(store, old)
            XCTAssertEqual(now, unrated, "\(mode)")
            // Not deleted: it waits for its photo.
            try shoot(old, taken: first, day: 1)
            let back = await record(store, old)
            XCTAssertEqual(back, rated, "\(mode)")
        }
    }

    func testCopyOverAStaleTargetAlsoDropsItsFileAttributes() async throws {
        let store = try makeStore(attributes: true)
        let target = url("t.jpg"), source = url("s.jpg")
        try shoot(target, taken: first, day: 1)
        try await rate(store, target)
        try shoot(source, taken: second, padding: 100, exposure: 0.002)
        // A save that keeps the replaced file's attributes.
        try shoot(target, taken: second, padding: 200, day: 901)
        FileAttributes.setRating(5, at: target)
        try await store.copyMetadata(from: source, to: target)
        let now = await record(store, target)
        XCTAssertEqual(now, unrated)
    }

    /// The grid can read the stars after the Replace began and before the new file is there.
    func testAReadDuringAReplaceDoesNotGiveTheStarsToTheNewPhoto() async throws {
        for mode in [TransferMode.copy, .move] {
            let store = try makeStore(database: "\(mode)")
            let victim = url("v-\(mode).jpg"), source = url("s-\(mode).jpg"), backup = url("b-\(mode).jpg")
            try shoot(victim, taken: nil, exposure: nil, day: 1)
            try await rate(store, victim)
            try shoot(source, taken: nil, padding: 100, exposure: nil, day: 2)
            try FileManager.default.copyItem(at: victim, to: backup)
            try await store.willReplace(victim)
            let during = await record(store, victim)
            XCTAssertEqual(during, rated)
            try FileManager.default.removeItem(at: victim)
            try FileManager.default.copyItem(at: source, to: victim)
            if mode == .move { try FileManager.default.removeItem(at: source) }
            try await store.transfer(from: source, to: victim, mode: mode)
            let after = await record(store, victim)
            XCTAssertEqual(after, unrated, "\(mode)")
            try FileManager.default.removeItem(at: victim)
            try FileManager.default.copyItem(at: backup, to: victim)
            let undone = await record(store, victim)
            XCTAssertEqual(undone, rated, "\(mode)")
        }
    }

    /// The new photo is another version of the same shot, so it has the old one's capture time. A read
    /// between its landing and its report must not take the set-aside stars for it: the row would get its size and
    /// date, and after an Undo nothing would be left for the old photo.
    func testAReadBeforeTheNewPhotoIsReportedChangesNothing() async throws {
        for attributes in [false, true] {
            for mode in [TransferMode.copy, .move] {
                let store = try MetadataStore(databaseURL: url("r-\(attributes)-\(mode).sqlite"), writeFileAttributes: { attributes })
                let victim = url("v.jpg"), source = url("s.jpg"), backup = url("b.jpg")
                try shoot(victim, taken: first)
                try await rate(store, victim)
                try shoot(source, taken: first, padding: 100, day: 700)
                try? FileManager.default.removeItem(at: backup)
                try FileManager.default.copyItem(at: victim, to: backup)
                try await store.willReplace(victim)
                try FileManager.default.removeItem(at: victim)
                try FileManager.default.copyItem(at: source, to: victim)
                for _ in 0..<3 { _ = await store.records(for: [victim, source]) }          // the grid
                if mode == .move { try FileManager.default.removeItem(at: source) }
                try await store.transfer(from: source, to: victim, mode: mode)
                await store.waitForProof()
                let after = await record(store, victim)
                XCTAssertEqual(after, unrated, "\(mode) \(attributes): the new photo")
                XCTAssertNotEqual(FileAttributes.rating(at: victim), 5, "\(mode) \(attributes): on the new file")
                try FileManager.default.removeItem(at: victim)
                try FileManager.default.copyItem(at: backup, to: victim)
                let undone = await record(store, victim)
                XCTAssertEqual(undone, rated, "\(mode) \(attributes): the old photo after Undo")
            }
        }
    }

    /// The stars that a read brings back are written on the file it looked at, never on the photo that has
    /// taken the path since.
    func testStarsAreWrittenOnlyOnTheFileThatWasLookedAt() throws {
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        let looked = try XCTUnwrap(FileNow(photo))
        FileAttributes.set(rated, on: looked)
        XCTAssertEqual(FileAttributes.record(at: photo), rated)
        try FileManager.default.removeItem(at: photo)
        try shoot(photo, taken: second, padding: 100, day: 2)
        FileAttributes.set(rated, on: looked)
        XCTAssertNil(FileAttributes.rating(at: photo), "another photo is at the path")
        XCTAssertNil(FileAttributes.flag(at: photo))
        // Another photo with the same size and date is not the one either.
        let twin = try XCTUnwrap(FileNow(photo))
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_400_000_000)], ofItemAtPath: photo.path)
        FileAttributes.set(rated, on: twin)
        XCTAssertNil(FileAttributes.rating(at: photo), "its twin")
        // A photo that is only in iCloud is not opened for it.
        let remote = try XCTUnwrap(FileNow(photo, flags: UInt32(SF_DATALESS)))
        FileAttributes.set(rated, on: remote)
        XCTAssertEqual(FileAttributes.record(at: photo), rated)
        FileAttributes.set(unrated, on: try XCTUnwrap(FileNow(photo, flags: UInt32(SF_DATALESS))))
        try FileManager.default.removeItem(at: photo)
        try shoot(photo, taken: second, padding: 300, day: 3)
        FileAttributes.set(rated, on: remote)
        XCTAssertNil(FileAttributes.rating(at: photo))
    }

    /// A rename cut off by a crash: the file sits under a temporary name that
    /// never had a row, while the row is still under the old name.
    func testRenameRecoveryKeepsTheRowAlreadyAtTheOldName() async throws {
        let store = try makeStore()
        let photo = url("a.jpg"), temp = url(".tmp-a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try await store.rekey(from: temp, to: photo)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
        let rows = try await rowCount(store)
        XCTAssertEqual(rows, 1)
    }

    func testTargetRowStaysWhileNothingIsAtThatPath() async throws {
        let store = try makeStore()
        let photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        try await rate(store, photo)
        try FileManager.default.removeItem(at: photo)
        try await store.rekey(from: url("gone.jpg"), to: photo)
        let rows = try await rowCount(store)
        XCTAssertEqual(rows, 1)
    }

    // MARK: - Twins: one path, one size, one date

    /// Uncompressed photos of a burst can agree in all three. Each gets its own stars back, and the ones of the
    /// others are not overwritten.
    func testTwinsKeepTheirOwnStars() async throws {
        for attributes in [false, true] {
            let store = try MetadataStore(databaseURL: url("twins-\(attributes).sqlite"), writeFileAttributes: { attributes })
            let place = url("t.jpg"), twins = (0..<20).map { url("twin\($0).jpg") }
            func put(_ i: Int) throws {
                try? FileManager.default.removeItem(at: place)
                try FileManager.default.copyItem(at: twins[i], to: place)
            }
            for (i, twin) in twins.enumerated() {
                try shoot(twin, taken: first, day: 1)
                try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_500_000_000 + Double(i) * 60)], ofItemAtPath: twin.path)
            }
            XCTAssertEqual(Set(twins.compactMap { FileNow($0)?.size }).count, 1)
            for i in twins.indices {
                if i > 0 { try await store.willReplace(place) }
                try put(i)
                if i > 0 { try await store.copyMetadata(from: twins[i], to: place) }
                let fresh = await record(store, place)
                XCTAssertEqual(fresh, unrated, "twin \(i) is new")
                try await store.setRating(1 + i % 5, for: place)
                await store.waitForProof()
            }
            for i in twins.indices.reversed() + [7, 3, 11] {
                try put(i)
                for _ in 0..<2 {
                    let now = await record(store, place)
                    XCTAssertEqual(now.rating, 1 + i % 5, "twin \(i), attributes \(attributes)")
                }
            }
        }
    }

    /// The same photo set aside again with other stars: one row, the newest stars.
    func testAPhotoThatIsSetAsideTwiceKeepsOneRow() async throws {
        let store = try makeStore(), photo = url("a.jpg")
        try shoot(photo, taken: first, day: 1)
        for stars in 1...5 {
            try await store.setRating(stars, for: photo)
            await store.waitForProof()
            try await store.willReplace(photo)
            await store.replaceEnded(photo)
            let now = await record(store, photo)
            XCTAssertEqual(now.rating, stars)
        }
        try await store.willReplace(photo)
        let rows = try await store.readOnlyAccess { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM set_aside") }
        XCTAssertEqual(rows, 1)
    }

    // MARK: - Notes for a photo that is about to arrive

    /// Shrike ended before the photo arrived. Another one with the same name, size and date comes later.
    func testANoteOfACrashIsOnlyForItsOwnPhoto() async throws {
        let source = url("s.jpg"), hidden = url(".hidden"), place = url("sub/p.jpg")
        try FileManager.default.createDirectory(at: url("sub"), withIntermediateDirectories: true)
        let store = try makeStore()
        try shoot(source, taken: first, day: 1)
        try await rate(store, source)
        try FileManager.default.copyItem(at: source, to: hidden)
        try await store.willArrive(hidden, withStarsOf: source, at: place)
        await store.waitForProof()                  // the second store opens the same database
        let relaunched = try makeStore()
        try shoot(place, taken: first, day: 1)
        try FileManager.default.setAttributes([.creationDate: Date(timeIntervalSince1970: 1_500_000_000)], ofItemAtPath: place.path)
        XCTAssertEqual(FileNow(place)?.size, FileNow(hidden)?.size)
        XCTAssertEqual(FileNow(place)?.mtime, FileNow(hidden)?.mtime)
        let twin = await record(relaunched, place)
        XCTAssertEqual(twin, unrated, "another photo")
        // Its own photo gets them.
        try FileManager.default.removeItem(at: place)
        try FileManager.default.moveItem(at: hidden, to: place)
        let own = await record(relaunched, place)
        XCTAssertEqual(own, rated)
    }

    // MARK: - Weak evidence never hides a rating

    /// A tool that corrects the camera clock writes a new file.
    func testATimeShiftToolKeepsTheRating() async throws {
        for attributes in [false, true] {
            let store = try makeStore(attributes: attributes, database: "\(attributes)")
            let photo = url("shift-\(attributes).jpg"), renamed = url("shifted-\(attributes).jpg")
            try shoot(photo, taken: first)
            try await rate(store, photo)
            try shoot(photo, taken: second, padding: 90, day: 900)
            let shifted = await record(store, photo)
            XCTAssertEqual(shifted, rated)
            // Also when the tool sets the file date to the new capture time.
            try shoot(photo, taken: "2024:08:09 18:30:12", padding: 190)
            let dated = await record(store, photo)
            XCTAssertEqual(dated, rated)
            try FileManager.default.moveItem(at: photo, to: renamed)
            try await store.rekey(from: photo, to: renamed)
            let after = await record(store, renamed)
            XCTAssertEqual(after, rated)
        }
    }

    /// Someone types date and exposure of the film into a scan.
    func testFillingInTheDataOfAScanKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("scan.jpg")
        try shoot(photo, taken: second)
        try await rate(store, photo)
        try shoot(photo, taken: "1975:06:01 12:00:00", padding: 90, exposure: 0.004, day: 900)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    /// Same settings on both photos: no proof, so the rating stays.
    func testAReusedNameWithTheSameExposureKeepsTheRating() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first)
        try await rate(store, photo)
        try shoot(photo, taken: second, padding: 100)
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }

    /// Uncompressed files all have one size.
    func testANewPhotoOfTheSameSizeShowsNoRating() async throws {
        let store = try makeStore()
        let photo = url("IMG_0001.jpg")
        try shoot(photo, taken: first, padding: 100)
        let size = try XCTUnwrap(FileNow(photo)).size
        try await rate(store, photo)
        try shoot(photo, taken: second, exposure: 0.002)
        let missing = size - (try XCTUnwrap(FileNow(photo)).size)
        try shoot(photo, taken: second, padding: Int(missing), exposure: 0.002)
        XCTAssertEqual(FileNow(photo)?.size, size)
        let now = await record(store, photo)
        XCTAssertEqual(now, unrated)
    }

    /// The temporary name has no row, and the row at the old name was not
    /// refreshed when the file changed.
    func testARenameNeverDropsTheRowOfAChangedPhoto() async throws {
        for attributes in [false, true] {
            let store = try makeStore(attributes: attributes, database: "\(attributes)")
            let photo = url("p-\(attributes).jpg"), away = url("away-\(attributes).jpg")
            // Edited elsewhere, or a date moved one hour as on a card after a clock change.
            for (name, padding, day) in [("edited", 300, 30.0), ("one hour", 0, 1 + 1.0 / 24)] {
                try shoot(photo, taken: first, day: 1)
                try await rate(store, photo)
                try shoot(photo, taken: first, padding: padding, day: day)
                try await store.rekey(from: url(".tmp.jpg"), to: photo)
                let now = await record(store, photo)
                XCTAssertEqual(now, rated, "\(name), attributes \(attributes)")
            }
            // Renamed and edited outside, renamed back in Shrike.
            try shoot(away, taken: first, padding: 700, day: 50)
            try FileManager.default.removeItem(at: photo)
            try FileManager.default.moveItem(at: away, to: photo)
            try await store.rekey(from: away, to: photo)
            let back = await record(store, photo)
            XCTAssertEqual(back, rated, "attributes \(attributes)")
        }
    }

    // MARK: - Opening files

    func testAFileThatChangedIsOpenedOnceAndNotAtEveryFolderOpen() async throws {
        let store = try makeStore()
        let photos = (0..<40).map { url("e\($0).jpg") }
        for photo in photos { try shoot(photo, taken: first, day: 1) }
        let opened = OSAllocatedUnfairLock(initialState: 0)
        let folder = dir.lastPathComponent
        FileNow.onHeaderRead = { url in if url.path.contains(folder) { opened.withLock { $0 += 1 } } }
        defer { FileNow.onHeaderRead = nil }
        func count(_ step: String, _ expected: Int, line: UInt = #line) {
            XCTAssertEqual(opened.withLock { let n = $0; $0 = 0; return n }, expected, step, line: line)
        }
        try await store.setRating(4, for: photos)
        await store.waitForProof()
        count("rated: each file once, afterwards", 40)
        try await store.setRating(3, for: photos)
        await store.waitForProof()
        count("rated again", 0)
        _ = await store.records(for: photos)
        count("unchanged folder", 0)
        for photo in photos { try shoot(photo, taken: first, padding: 50, day: 9) }
        let changed = await store.records(for: photos)
        count("edited elsewhere", 40)
        XCTAssertTrue(changed.values.allSatisfy { $0.rating == 3 })
        _ = await store.records(for: photos)
        _ = await store.records(for: photos)
        count("opened again", 0)
    }

    func testAFileThatIsOnlyInICloudIsNeverOpened() throws {
        let photo = url("a.jpg")
        try shoot(photo, taken: first)
        XCTAssertEqual(FileNow(photo)?.readCamera()?.captured, "20200501100000")
        XCTAssertNil(try XCTUnwrap(FileNow(photo, flags: UInt32(SF_DATALESS))).readCamera())
    }

    // MARK: - Databases from before

    /// 0.2.36 on this database: it updates size and date and knows no proof.
    func testARatingFromAnOlderShrikeIsNotHiddenByAnOldProof() async throws {
        let photo = url("a.jpg")
        do {
            let store = try makeStore()
            try shoot(photo, taken: first)
            try await rate(store, photo)
        }
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        let file = try XCTUnwrap(FileNow(photo))
        try await DatabaseQueue(path: url("m.sqlite").path).write { db in
            try db.execute(sql: "UPDATE file_metadata SET size = ?, mtime = ?, rating = 2",
                           arguments: [file.size, file.mtime])
        }
        try shoot(photo, taken: second, padding: 400, exposure: 0.002, day: 950)
        let store = try makeStore()
        let now = await record(store, photo)
        XCTAssertEqual(now, FileRecord(rating: 2, flagged: true))
    }

    func testReconnectingKeepsRatingsThatAreSetAside() async throws {
        let primary = url("primary.sqlite"), photo = url("v.jpg")
        let store = try MetadataStore(databaseURL: url("m.sqlite"), isPersistent: false, openError: "x",
                                      writeFileAttributes: { false }, recoveryPrimaryURL: primary)
        try shoot(photo, taken: first)
        try await rate(store, photo)
        try await store.willReplace(photo)
        _ = try await store.retryPersistentStore()
        await store.waitForProof()                  // the second store opens the same database
        let now = await record(try MetadataStore(databaseURL: primary, writeFileAttributes: { false }), photo)
        XCTAssertEqual(now, rated)
    }

    func testRowsFromAnOlderDatabaseKeepTheirRating() async throws {
        let photo = url("a.jpg")
        try shoot(photo, taken: second, padding: 100, exposure: 0.002)
        do {
            let q = try DatabaseQueue(path: url("m.sqlite").path)
            try await q.write { db in
                try db.execute(sql: "CREATE TABLE grdb_migrations (identifier TEXT NOT NULL PRIMARY KEY)")
                for id in ["v1", "v2-path-key", "v3-drop-file-tags", "v4-case-insensitive-keys", "v5-header-cache"] {
                    try db.execute(sql: "INSERT INTO grdb_migrations VALUES (?)", arguments: [id])
                }
                try db.execute(sql: """
                    CREATE TABLE file_metadata (path TEXT PRIMARY KEY NOT NULL,
                      size INTEGER NOT NULL DEFAULT 0, mtime REAL NOT NULL DEFAULT 0,
                      rating INTEGER NOT NULL DEFAULT 0, flagged INTEGER NOT NULL DEFAULT 0,
                      updated_at REAL NOT NULL)
                    """)
                try db.execute(sql: "CREATE TABLE recent_folders (path TEXT PRIMARY KEY, last_opened REAL NOT NULL)")
                try db.execute(sql: """
                    CREATE TABLE header_cache (path TEXT PRIMARY KEY NOT NULL, mtime REAL NOT NULL,
                      captured REAL, width INTEGER, height INTEGER)
                    """)
                try db.execute(sql: "INSERT INTO file_metadata VALUES (?, 1, 1, 5, 1, 100)",
                               arguments: [CanonicalPath.key(photo)])
            }
        }
        let store = try makeStore()
        let now = await record(store, photo)
        XCTAssertEqual(now, rated)
    }
}

/// A table that grew in small steps is still trimmed, once per launch.
final class HeaderCacheLaunchTrimTests: XCTestCase {
    func testFirstSmallStoreOfALaunchTrimsTheTable() async throws {
        let db = FileManager.default.temporaryDirectory.appendingPathComponent("trim-\(UUID().uuidString).sqlite")
        let previous = MetadataStore.maxHeaderRows
        defer { MetadataStore.maxHeaderRows = previous; try? FileManager.default.removeItem(at: db) }
        func header(_ i: Int) -> [URL: (modified: Date, info: ImageHeaderInfo)] {
            [URL(fileURLWithPath: "/trim/\(i).jpg"): (Date(timeIntervalSince1970: 1), ImageHeaderInfo())]
        }
        let earlier = try MetadataStore(databaseURL: db, writeFileAttributes: { false })
        for i in 0..<10 { await earlier.storeHeaders(header(i)) }
        MetadataStore.maxHeaderRows = 5

        let launch = try MetadataStore(databaseURL: db, writeFileAttributes: { false })
        await launch.storeHeaders(header(10))
        let first = try await launch.tableCountsForTesting().headers
        XCTAssertEqual(first, 5)
        await launch.storeHeaders(header(11))
        let second = try await launch.tableCountsForTesting().headers
        XCTAssertEqual(second, 6, "only once per launch")
    }
}
